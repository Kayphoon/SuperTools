import Foundation
import CoreGraphics

public enum OCRFailure: LocalizedError, Equatable {
    case empty
    case imageTooTall
    case recognizerFailed(code: Int)
    /// Recognition failed several times in a row; background indexing pauses
    /// for a while instead of hammering a broken recogniser.
    case coolingDown

    public var errorDescription: String? {
        switch self {
        case .empty: return "选区中未识别到文字，剪贴板未改变。"
        case .imageTooTall: return "图片高度超过 16,384 px，已跳过文字识别。"
        case .recognizerFailed(let code): return "文字识别失败（错误码 \(code)），已自动重试并尝试 CPU 识别，请稍后再试。"
        case .coolingDown: return "文字识别连续失败，正在等待自动恢复。"
        }
    }
}

/// Who asked for the text. A user's explicit request always gets every
/// recovery attempt; background history indexing backs off while OCR is broken.
public enum OCRPurpose: Sendable {
    case interactive
    case background
}

/// How `OCRService` reacts to failures. Tunable so tests can run instantly.
public struct OCRRecoveryPolicy: Sendable {
    /// After this many requests in a row fail every attempt, background requests
    /// are skipped for `cooldown`.
    public var failureThreshold = 3
    public var cooldown: TimeInterval = 60
    /// Each further failed request past the threshold doubles the cooldown, up to this.
    public var maxCooldown: TimeInterval = 600
    /// While running on the CPU fallback, hardware acceleration is tried again after this.
    public var acceleratedProbeInterval: TimeInterval = 300

    public init() {}
}

// An actor serializes expensive Vision work; the host accepts only one image job
// at a time, so full-resolution images cannot accumulate behind this actor.
//
// Recovery: macOS can purge Vision's compiled-model cache
// (`~/Library/Caches/com.supertools.app/com.apple.e5rt.e5bundlecache`) while the
// app runs, after which the loaded recogniser fails every request with
// `CRImageReaderError` code 1 / E5RT code 13. The cache is not assumed to be
// permanent and is never deleted by the app; instead each request walks a
// ladder of attempts on the same image:
//   1. hardware accelerated,
//   2. hardware accelerated on a fresh engine (the helper process is restarted,
//      so Vision rebuilds its model cache),
//   3. CPU only.
// A CPU success keeps later requests on the CPU, with hardware acceleration
// probed again every `acceleratedProbeInterval`.
public actor OCRService {
    /// Vision's whole-image text detector misses normal body text on ultra-tall
    /// scroll captures, so images taller than 16,384 px skip OCR directly.
    public static let maxImageHeight = 16_384

    public static func allows(_ image: CGImage) -> Bool {
        image.height > 0 && image.height <= maxImageHeight
    }

    private struct Attempt: Equatable {
        var mode: OCRComputeMode
        var freshEngine: Bool
    }

    private let engine: OCREngine
    private let policy: OCRRecoveryPolicy
    private let now: @Sendable () -> Date
    private let cacheDirectory: URL?

    /// Vision loads its recogniser and language model on the first request of an
    /// engine and keeps them resident afterwards, so the host can tell a slow
    /// first capture apart from a broken one.
    private var hasLoadedModel = false
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var consecutiveFailures = 0
    private var cooldownUntil: Date?
    private var cpuFallbackSince: Date?
    private var nextAcceleratedProbe: Date?

    public var isPrepared: Bool { hasLoadedModel }
    /// True while hardware acceleration is failing and requests run on the CPU.
    public var isUsingCPUFallback: Bool { cpuFallbackSince != nil }
    public var failureStreak: Int { consecutiveFailures }

    /// - Parameters:
    ///   - engine: where recognition runs; in-process Vision by default.
    ///   - cacheDirectory: the app's cache directory, only read for diagnostics
    ///     (whether macOS purged the Vision model cache when a failure happened).
    public init(engine: OCREngine = InProcessOCREngine(),
                policy: OCRRecoveryPolicy = OCRRecoveryPolicy(),
                cacheDirectory: URL? = nil,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.engine = engine
        self.policy = policy
        self.cacheDirectory = cacheDirectory
        self.now = now
    }

    public func recognize(_ image: CGImage, purpose: OCRPurpose = .interactive) async throws -> String {
        try Task.checkCancellation()
        guard Self.allows(image) else { throw OCRFailure.imageTooTall }
        // The awaits below would let a second request interleave with this one;
        // keep the one-job-at-a-time contract explicitly. The host cancels the
        // previous job first, so at most one request waits here.
        await acquire()
        defer { release() }
        try Task.checkCancellation()

        if purpose == .background, let until = cooldownUntil, now() < until {
            Diagnostics.log("ocr: background request skipped; cooling down for \(Int(until.timeIntervalSince(now())))s after \(consecutiveFailures) failed requests")
            throw OCRFailure.coolingDown
        }

        var lastError: OCREngineError?
        for attempt in plan() {
            if attempt.freshEngine {
                Diagnostics.log("ocr: restarting recogniser before retry")
                hasLoadedModel = false
                await engine.reset()
            }
            try Task.checkCancellation()
            do {
                let started = now()
                let text = try await engine.recognize(image, mode: attempt.mode)
                try Task.checkCancellation()
                succeeded(with: attempt.mode, after: lastError, elapsed: now().timeIntervalSince(started))
                return text
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled { throw CancellationError() }
                let engineError = error as? OCREngineError ?? VisionTextRecognizer.engineError(error)
                lastError = engineError
                Diagnostics.log("ocr: attempt failed mode=\(attempt.mode.rawValue) fresh=\(attempt.freshEngine) \(describe(engineError)) \(cacheState())")
            }
        }
        failed(lastError)
        throw OCRFailure.recognizerFailed(code: lastError.map(code(of:)) ?? 0)
    }

    private func plan() -> [Attempt] {
        if cpuFallbackSince != nil {
            if let probe = nextAcceleratedProbe, now() >= probe {
                return [Attempt(mode: .accelerated, freshEngine: true), Attempt(mode: .cpuOnly, freshEngine: false)]
            }
            return [Attempt(mode: .cpuOnly, freshEngine: false), Attempt(mode: .cpuOnly, freshEngine: true)]
        }
        return [
            Attempt(mode: .accelerated, freshEngine: false),
            Attempt(mode: .accelerated, freshEngine: true),
            Attempt(mode: .cpuOnly, freshEngine: false)
        ]
    }

    private func succeeded(with mode: OCRComputeMode, after error: OCREngineError?, elapsed: TimeInterval) {
        hasLoadedModel = true
        if consecutiveFailures > 0 || error != nil {
            Diagnostics.log("ocr: recovered mode=\(mode.rawValue) after \(consecutiveFailures) failed requests in \(String(format: "%.1f", elapsed))s")
        }
        consecutiveFailures = 0
        cooldownUntil = nil
        switch mode {
        case .accelerated:
            if let since = cpuFallbackSince {
                Diagnostics.log("ocr: hardware acceleration recovered after \(Int(now().timeIntervalSince(since)))s on CPU")
            }
            cpuFallbackSince = nil
            nextAcceleratedProbe = nil
        case .cpuOnly:
            if cpuFallbackSince == nil {
                cpuFallbackSince = now()
                Diagnostics.log("ocr: hardware acceleration failing; switched to CPU recognition")
            }
            if nextAcceleratedProbe == nil || now() >= nextAcceleratedProbe! {
                nextAcceleratedProbe = now().addingTimeInterval(policy.acceleratedProbeInterval)
            }
        }
    }

    private func failed(_ error: OCREngineError?) {
        consecutiveFailures += 1
        if cpuFallbackSince != nil, let probe = nextAcceleratedProbe, now() >= probe {
            nextAcceleratedProbe = now().addingTimeInterval(policy.acceleratedProbeInterval)
        }
        if consecutiveFailures >= policy.failureThreshold {
            let doublings = min(consecutiveFailures - policy.failureThreshold, 16)
            let seconds = min(policy.cooldown * pow(2, Double(doublings)), policy.maxCooldown)
            cooldownUntil = now().addingTimeInterval(seconds)
            Diagnostics.log("ocr: \(consecutiveFailures) requests failed in a row; background OCR paused for \(Int(seconds))s")
        }
        Diagnostics.log("ocr: request failed after all attempts \(error.map(describe) ?? "")")
    }

    private func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    private func code(of error: OCREngineError) -> Int {
        switch error {
        case .recognizer(_, let code, _): return code
        case .workerExited(let status): return Int(status)
        case .workerTimedOut: return -2
        case .invalidImage: return -3
        }
    }

    private func describe(_ error: OCREngineError) -> String {
        switch error {
        case let .recognizer(domain, code, description): return "domain=\(domain) code=\(code) \(description)"
        case .workerExited(let status): return "helper exited status=\(status)"
        case .workerTimedOut: return "helper timed out"
        case .invalidImage: return "invalid image"
        }
    }

    /// Records whether macOS purged the Vision model cache, to confirm or rule out
    /// the cache eviction as the cause of a failure.
    private func cacheState() -> String {
        guard let cacheDirectory else { return "" }
        let url = cacheDirectory.appendingPathComponent("com.apple.e5rt.e5bundlecache", isDirectory: true)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return "e5rtCache=missing"
        }
        let modified = (attributes[.modificationDate] as? Date).map { ISO8601DateFormatter().string(from: $0) } ?? "?"
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: url.path).count) ?? -1
        return "e5rtCache=present entries=\(entries) modified=\(modified)"
    }
}
