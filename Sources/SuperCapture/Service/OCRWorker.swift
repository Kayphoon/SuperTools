import Foundation
import Vision
import CoreGraphics

// MARK: - Wire format

/// Metadata of one frame between the app and its OCR helper process.
///
/// A frame on the pipe is `UInt32 headerLength`, `UInt64 payloadLength` (both
/// little-endian), the JSON header, then the raw payload: RGBA pixels for a
/// request, UTF-8 text for a result.
struct OCRWorkerHeader: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case recognize, cancel, result }
    enum Status: String, Codable, Sendable { case ok, failed, cancelled }

    var kind: Kind
    var id: UInt64
    var mode: OCRComputeMode?
    var width: Int?
    var height: Int?
    var bytesPerRow: Int?
    var status: Status?
    var errorDomain: String?
    var errorCode: Int?
    var errorDescription: String?
}

enum OCRWorkerFraming {
    /// Generous upper bounds so a corrupt length cannot make either side
    /// allocate gigabytes: 16,384 × 16,384 RGBA is 1 GiB, well beyond the
    /// 64,000,000-pixel image cap.
    static let maxHeaderLength = 64 * 1024
    static let maxPayloadLength: UInt64 = 1 << 30

    static func encode(_ header: OCRWorkerHeader, payload: Data = Data()) throws -> Data {
        let json = try JSONEncoder().encode(header)
        var frame = Data(capacity: 12 + json.count + payload.count)
        withUnsafeBytes(of: UInt32(json.count).littleEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(payload.count).littleEndian) { frame.append(contentsOf: $0) }
        frame.append(json)
        frame.append(payload)
        return frame
    }

    /// Reads one frame; `nil` means a clean end of stream.
    static func read(from fd: Int32) throws -> (OCRWorkerHeader, Data)? {
        guard let prefix = try readExactly(12, from: fd) else { return nil }
        let headerLength = prefix.prefix(4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        let payloadLength = prefix.suffix(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard headerLength <= maxHeaderLength, payloadLength <= maxPayloadLength else {
            throw POSIXError(.EBADMSG)
        }
        guard let json = try readExactly(Int(headerLength), from: fd) else { throw POSIXError(.EPIPE) }
        let header = try JSONDecoder().decode(OCRWorkerHeader.self, from: json)
        guard let payload = try readExactly(Int(payloadLength), from: fd) else { throw POSIXError(.EPIPE) }
        return (header, payload)
    }

    /// `nil` only when the stream ends before the first byte.
    static func readExactly(_ count: Int, from fd: Int32) throws -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let n = data.withUnsafeMutableBytes { buffer in
                Darwin.read(fd, buffer.baseAddress! + offset, count - offset)
            }
            if n > 0 { offset += n; continue }
            if n == 0 {
                if offset == 0 { return nil }
                throw POSIXError(.EPIPE)
            }
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return data
    }

    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard var base = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let n = Darwin.write(fd, base, remaining)
                if n > 0 { base += n; remaining -= n; continue }
                if n < 0 && errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}

/// Fixed pixel layout used on the pipe: 8-bit sRGB RGBA, premultiplied.
enum OCRPixels {
    static func encode(_ image: CGImage) -> (data: Data, bytesPerRow: Int)? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bytesPerRow = width * 4
        var data = Data(count: bytesPerRow * height)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (data, bytesPerRow) : nil
    }

    static func decode(_ data: Data, width: Int, height: Int, bytesPerRow: Int) -> CGImage? {
        guard width > 0, height > 0, bytesPerRow >= width * 4, data.count >= bytesPerRow * height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: bytesPerRow, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

// MARK: - Helper process

/// Entry point of the OCR helper process (`SuperTools --ocr-worker`).
///
/// Vision's recogniser lives in this process only. When macOS purges the E5RT
/// compiled-model cache under a running recogniser, the recogniser can stay
/// broken for the rest of its process; the app then kills this process and
/// starts a fresh one, which rebuilds the cache, instead of needing a restart.
public enum OCRWorker {
    public static let argument = "--ocr-worker"

    public static func run() -> Never {
        // Frames go to a private copy of stdout; anything a framework prints is
        // sent to stderr instead of corrupting the frame stream.
        let output = dup(STDOUT_FILENO)
        dup2(STDERR_FILENO, STDOUT_FILENO)
        signal(SIGPIPE, SIG_IGN)
        let pid = ProcessInfo.processInfo.processIdentifier
        Diagnostics.log("ocr-worker[\(pid)]: started")

        let state = WorkerState(output: output)
        let queue = DispatchQueue(label: "com.supertools.ocr.worker", qos: .userInitiated)
        while true {
            let frame: (OCRWorkerHeader, Data)?
            do { frame = try OCRWorkerFraming.read(from: STDIN_FILENO) } catch {
                Diagnostics.log("ocr-worker[\(pid)]: bad frame \(error); exiting")
                break
            }
            // The app closed the pipe: it quit, crashed or is replacing this helper.
            guard let (header, payload) = frame else { break }
            switch header.kind {
            case .cancel:
                state.cancel(header.id)
            case .recognize:
                queue.async { state.recognize(header, payload: payload) }
            case .result:
                break
            }
        }
        Diagnostics.log("ocr-worker[\(pid)]: input closed; exiting")
        Diagnostics.flush()
        exit(0)
    }

    private final class WorkerState: @unchecked Sendable {
        private let output: Int32
        private let lock = NSLock()
        private var running: (id: UInt64, request: VNRequest)?
        private var cancelled = Set<UInt64>()

        init(output: Int32) { self.output = output }

        func cancel(_ id: UInt64) {
            lock.lock(); defer { lock.unlock() }
            if let running, running.id == id { running.request.cancel() } else { cancelled.insert(id) }
        }

        func recognize(_ header: OCRWorkerHeader, payload: Data) {
            var reply = OCRWorkerHeader(kind: .result, id: header.id)
            var text = Data()
            let request = VisionTextRecognizer.makeRequest(mode: header.mode ?? .accelerated)
            lock.lock()
            let skip = cancelled.remove(header.id) != nil
            if !skip { running = (header.id, request) }
            lock.unlock()
            if skip {
                reply.status = .cancelled
            } else if let image = OCRPixels.decode(payload, width: header.width ?? 0, height: header.height ?? 0,
                                                   bytesPerRow: header.bytesPerRow ?? 0) {
                do {
                    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                    reply.status = .ok
                    text = Data(VisionTextRecognizer.text(from: request).utf8)
                } catch {
                    let ns = error as NSError
                    reply.status = isCancelledError(ns) ? .cancelled : .failed
                    reply.errorDomain = ns.domain
                    reply.errorCode = ns.code
                    reply.errorDescription = ns.localizedDescription
                }
            } else {
                reply.status = .failed
                reply.errorDomain = "SuperTools.OCRWorker"
                reply.errorCode = -1
                reply.errorDescription = "invalid image"
            }
            lock.lock(); running = nil; lock.unlock()
            do {
                try OCRWorkerFraming.writeAll(try OCRWorkerFraming.encode(reply, payload: text), to: output)
            } catch {
                // The app is gone; the read loop sees end of input and exits.
            }
        }

        private func isCancelledError(_ error: NSError) -> Bool {
            error.domain == VNErrorDomain && error.code == VNErrorCode.requestCancelled.rawValue
        }
    }
}

// MARK: - App side

/// Runs OCR in a helper process started from the app's own executable.
///
/// The helper is started lazily on the first request (so nothing is loaded at
/// launch), serves one request at a time, and is replaced on `reset()`, on a
/// crash, or when it stops answering. The caller still holds the original
/// image, so a replaced helper simply receives the same image again.
public final class OCRWorkerEngine: OCREngine, @unchecked Sendable {
    private let executableURL: URL
    private let arguments: [String]
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var connection: OCRWorkerConnection?
    private var nextID: UInt64 = 1

    /// - Parameter timeout: per attempt. The first request of a helper pays the
    ///   whole model load (13–27 s measured), so this stays well above that.
    public init(executableURL: URL, arguments: [String] = [OCRWorker.argument], timeout: TimeInterval = 120) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.timeout = timeout
    }

    public func recognize(_ image: CGImage, mode: OCRComputeMode) async throws -> String {
        try Task.checkCancellation()
        guard let pixels = OCRPixels.encode(image) else { throw OCREngineError.invalidImage }
        try Task.checkCancellation()
        let (connection, id) = try connect()
        var header = OCRWorkerHeader(kind: .recognize, id: id)
        header.mode = mode
        header.width = image.width
        header.height = image.height
        header.bytesPerRow = pixels.bytesPerRow
        let frame = try OCRWorkerFraming.encode(header, payload: pixels.data)
        return try await connection.send(frame, id: id, timeout: timeout)
    }

    public func reset() async {
        let current = lock.withLock { () -> OCRWorkerConnection? in
            defer { connection = nil }
            return connection
        }
        current?.terminate(reason: "reset")
    }

    private func connect() throws -> (OCRWorkerConnection, UInt64) {
        lock.lock(); defer { lock.unlock() }
        let id = nextID
        nextID += 1
        if let connection, connection.isOpen { return (connection, id) }
        let fresh = try OCRWorkerConnection(executableURL: executableURL, arguments: arguments)
        connection = fresh
        return (fresh, id)
    }
}

/// One running helper process and the requests waiting on it.
final class OCRWorkerConnection: @unchecked Sendable {
    private let process = Process()
    private let input: FileHandle
    private let output: FileHandle
    private let writeQueue = DispatchQueue(label: "com.supertools.ocr.worker.write", qos: .userInitiated)
    private let lock = NSLock()
    private var pending: [UInt64: CheckedContinuation<String, Error>] = [:]
    private var cancelledBeforeStart = Set<UInt64>()
    private var closed = false

    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return !closed }

    init(executableURL: URL, arguments: [String]) throws {
        let toWorker = Pipe(), fromWorker = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardInput = toWorker
        process.standardOutput = fromWorker
        process.standardError = FileHandle.standardError
        input = toWorker.fileHandleForWriting
        output = fromWorker.fileHandleForReading
        // A write to a helper that just died must fail with EPIPE, not kill the app.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try process.run() } catch {
            Diagnostics.log("ocr: helper failed to start: \(error)")
            throw OCREngineError.workerExited(status: -1)
        }
        // NSTask closes the child's pipe ends in this process, so a dead helper
        // shows up as end of stream here as well as through this handler.
        process.terminationHandler = { [weak self] process in
            self?.close(OCREngineError.workerExited(status: process.terminationStatus),
                        log: "helper exited status=\(process.terminationStatus) reason=\(process.terminationReason.rawValue)")
        }
        Diagnostics.log("ocr: helper started pid=\(process.processIdentifier)")
        let thread = Thread { [self] in readLoop() }
        thread.name = "com.supertools.ocr.worker.read"
        thread.start()
    }

    func send(_ frame: Data, id: UInt64, timeout: TimeInterval) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                lock.lock()
                if closed {
                    lock.unlock()
                    continuation.resume(throwing: OCREngineError.workerExited(status: -1))
                    return
                }
                if cancelledBeforeStart.remove(id) != nil {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = continuation
                lock.unlock()
                writeQueue.async { [self] in write(frame) }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.timeOut(id)
                }
            }
        } onCancel: {
            cancel(id)
        }
    }

    func terminate(reason: String) {
        close(OCREngineError.workerExited(status: -1), log: "helper stopped (\(reason))")
    }

    private func cancel(_ id: UInt64) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        if continuation == nil { cancelledBeforeStart.insert(id) }
        let open = !closed
        lock.unlock()
        // The helper keeps its model; it just stops the in-flight request so the
        // next capture does not queue behind it.
        if open, let frame = try? OCRWorkerFraming.encode(OCRWorkerHeader(kind: .cancel, id: id)) {
            writeQueue.async { [self] in write(frame) }
        }
        continuation?.resume(throwing: CancellationError())
    }

    private func timeOut(_ id: UInt64) {
        lock.lock()
        let stillPending = pending[id] != nil
        lock.unlock()
        guard stillPending else { return }
        close(OCREngineError.workerTimedOut, log: "helper did not answer request \(id); killing it")
    }

    private func write(_ frame: Data) {
        guard isOpen else { return }
        do { try OCRWorkerFraming.writeAll(frame, to: input.fileDescriptor) } catch {
            close(OCREngineError.workerExited(status: -1), log: "write to helper failed: \(error)")
        }
    }

    private func readLoop() {
        defer { try? output.close() }
        while true {
            let frame: (OCRWorkerHeader, Data)?
            do { frame = try OCRWorkerFraming.read(from: output.fileDescriptor) } catch {
                close(OCREngineError.workerExited(status: -1), log: "read from helper failed: \(error)")
                return
            }
            guard let (header, payload) = frame else {
                close(OCREngineError.workerExited(status: -1), log: "helper closed its output")
                return
            }
            guard header.kind == .result else { continue }
            lock.lock()
            let continuation = pending.removeValue(forKey: header.id)
            lock.unlock()
            guard let continuation else { continue } // cancelled or timed out already
            switch header.status {
            case .ok:
                continuation.resume(returning: String(decoding: payload, as: UTF8.self))
            case .cancelled:
                continuation.resume(throwing: CancellationError())
            case .failed, .none:
                continuation.resume(throwing: OCREngineError.recognizer(
                    domain: header.errorDomain ?? "unknown", code: header.errorCode ?? 0,
                    description: header.errorDescription ?? ""))
            }
        }
    }

    private func close(_ error: OCREngineError, log message: String) {
        lock.lock()
        let wasOpen = !closed
        closed = true
        let waiting = pending
        pending.removeAll()
        lock.unlock()
        guard wasOpen else { return }
        Diagnostics.log("ocr: \(message) pid=\(process.processIdentifier) pending=\(waiting.count)")
        // Closing our end makes the helper's read loop see end of input and exit;
        // terminate covers a helper stuck inside Vision.
        if process.isRunning { process.terminate() }
        writeQueue.async { [input] in try? input.close() }
        for continuation in waiting.values { continuation.resume(throwing: error) }
    }
}
