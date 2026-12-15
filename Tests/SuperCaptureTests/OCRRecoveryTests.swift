import Foundation
import CoreGraphics
import Testing
@testable import SuperCapture

/// Scripted engine: each attempt pops the next outcome and records how it was called.
private final class ScriptedEngine: OCREngine, @unchecked Sendable {
    enum Outcome { case text(String), fail }
    private let lock = NSLock()
    private var script: [Outcome]
    private(set) var calls: [OCRComputeMode] = []
    private(set) var resets = 0

    init(_ script: [Outcome]) { self.script = script }

    func push(_ outcomes: [Outcome]) { lock.lock(); script += outcomes; lock.unlock() }
    var callLog: [OCRComputeMode] { lock.lock(); defer { lock.unlock() }; return calls }
    var resetCount: Int { lock.lock(); defer { lock.unlock() }; return resets }

    func recognize(_ image: CGImage, mode: OCRComputeMode) async throws -> String {
        lock.lock()
        calls.append(mode)
        let next: Outcome = script.isEmpty ? .fail : script.removeFirst()
        lock.unlock()
        switch next {
        case .text(let value): return value
        case .fail: throw OCREngineError.recognizer(domain: "com.apple.TextRecognition", code: 1, description: "CRImageReaderError")
        }
    }

    func reset() async { lock.lock(); resets += 1; lock.unlock() }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(_ seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
}

private func image() throws -> CGImage {
    let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    return try #require(context.makeImage())
}

struct OCRRecoveryTests {
    @Test func acceleratedSuccessNeedsOneAttempt() async throws {
        let engine = ScriptedEngine([.text("hello")])
        let service = OCRService(engine: engine)
        #expect(try await service.recognize(try image()) == "hello")
        #expect(engine.callLog == [.accelerated])
        #expect(engine.resetCount == 0)
        #expect(await service.isPrepared)
    }

    @Test func failureRestartsEngineAndRetriesSameImageWithAcceleration() async throws {
        let engine = ScriptedEngine([.fail, .text("again")])
        let service = OCRService(engine: engine)
        #expect(try await service.recognize(try image()) == "again")
        #expect(engine.callLog == [.accelerated, .accelerated])
        #expect(engine.resetCount == 1)
        #expect(await service.isUsingCPUFallback == false)
    }

    @Test func persistentAcceleratedFailureFallsBackToCPUAndStaysThere() async throws {
        let clock = Clock()
        var policy = OCRRecoveryPolicy()
        policy.acceleratedProbeInterval = 300
        let engine = ScriptedEngine([.fail, .fail, .text("cpu"), .text("cpu 2")])
        let service = OCRService(engine: engine, policy: policy, now: { clock.now })
        #expect(try await service.recognize(try image()) == "cpu")
        #expect(engine.callLog == [.accelerated, .accelerated, .cpuOnly])
        #expect(await service.isUsingCPUFallback)

        // Before the probe interval, requests go straight to the CPU.
        #expect(try await service.recognize(try image()) == "cpu 2")
        #expect(engine.callLog.suffix(1) == [.cpuOnly])

        // After it, hardware acceleration is probed on a fresh engine and recovers.
        clock.advance(301)
        engine.push([.text("fast again")])
        #expect(try await service.recognize(try image()) == "fast again")
        #expect(engine.callLog.suffix(1) == [.accelerated])
        #expect(await service.isUsingCPUFallback == false)
    }

    @Test func repeatedFailuresPauseBackgroundIndexingButNotUserRequests() async throws {
        let clock = Clock()
        var policy = OCRRecoveryPolicy()
        policy.failureThreshold = 2
        policy.cooldown = 60
        let engine = ScriptedEngine([])
        let service = OCRService(engine: engine, policy: policy, now: { clock.now })

        for _ in 0..<2 {
            await #expect(throws: OCRFailure.recognizerFailed(code: 1)) {
                try await service.recognize(try image(), purpose: .background)
            }
        }
        #expect(await service.failureStreak == 2)
        let attemptsSoFar = engine.callLog.count

        await #expect(throws: OCRFailure.coolingDown) {
            try await service.recognize(try image(), purpose: .background)
        }
        #expect(engine.callLog.count == attemptsSoFar)

        // A user's explicit request still tries, and its success ends the cooldown.
        engine.push([.text("back")])
        #expect(try await service.recognize(try image(), purpose: .interactive) == "back")
        #expect(await service.failureStreak == 0)
        engine.push([.text("indexed")])
        #expect(try await service.recognize(try image(), purpose: .background) == "indexed")
    }

    @Test func cooldownExpires() async throws {
        let clock = Clock()
        var policy = OCRRecoveryPolicy()
        policy.failureThreshold = 1
        policy.cooldown = 30
        let engine = ScriptedEngine([])
        let service = OCRService(engine: engine, policy: policy, now: { clock.now })
        await #expect(throws: OCRFailure.recognizerFailed(code: 1)) {
            try await service.recognize(try image(), purpose: .background)
        }
        await #expect(throws: OCRFailure.coolingDown) {
            try await service.recognize(try image(), purpose: .background)
        }
        clock.advance(31)
        engine.push([.text("ok")])
        #expect(try await service.recognize(try image(), purpose: .background) == "ok")
    }

    @Test func workerFramesRoundTrip() throws {
        var header = OCRWorkerHeader(kind: .recognize, id: 42)
        header.mode = .cpuOnly
        header.width = 3
        header.height = 2
        header.bytesPerRow = 12
        let payload = Data((0..<24).map { UInt8($0) })
        let frame = try OCRWorkerFraming.encode(header, payload: payload)

        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        defer { close(fds[0]) }
        try OCRWorkerFraming.writeAll(frame, to: fds[1])
        close(fds[1])
        let decoded = try #require(try OCRWorkerFraming.read(from: fds[0]))
        #expect(decoded.0 == header)
        #expect(decoded.1 == payload)
        #expect(try OCRWorkerFraming.read(from: fds[0]) == nil)
    }

    @Test func pixelsSurviveTheTrip() throws {
        let source = try image()
        let pixels = try #require(OCRPixels.encode(source))
        let rebuilt = try #require(OCRPixels.decode(pixels.data, width: source.width, height: source.height,
                                                    bytesPerRow: pixels.bytesPerRow))
        #expect(rebuilt.width == 8 && rebuilt.height == 8)
    }

    @Test func deadHelperIsReportedAsWorkerExit() async throws {
        // `/usr/bin/true` exits at once without answering, like a crashed helper.
        let engine = OCRWorkerEngine(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], timeout: 10)
        await #expect(throws: OCREngineError.self) {
            try await engine.recognize(try image(), mode: .accelerated)
        }
        // A second request starts a new helper instead of reusing the dead one.
        await #expect(throws: OCREngineError.self) {
            try await engine.recognize(try image(), mode: .accelerated)
        }
    }
}
