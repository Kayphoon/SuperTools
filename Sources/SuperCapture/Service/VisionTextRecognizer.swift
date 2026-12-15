import Foundation
import Vision
import CoreML
import CoreGraphics

/// Where a recognition attempt runs its neural network stages.
public enum OCRComputeMode: String, Codable, Sendable, Equatable {
    /// Vision's default device choice (Neural Engine / GPU where available).
    case accelerated
    /// Every stage pinned to the CPU. Slower, but it does not go through the
    /// E5RT precompiled-model path that fails once macOS purges its cache.
    case cpuOnly
}

/// Why one recognition attempt failed. `OCRService` decides from this whether
/// to retry, restart the engine or fall back to the CPU.
public enum OCREngineError: Error, Equatable, Sendable {
    /// Vision itself threw (for example `CRImageReaderError` code 1 when the
    /// E5RT precompiled compute operation can no longer be created).
    case recognizer(domain: String, code: Int, description: String)
    /// The OCR helper process exited, crashed or could not be started.
    case workerExited(status: Int32)
    /// The OCR helper process did not answer in time and was killed.
    case workerTimedOut
    /// The image could not be handed to the engine.
    case invalidImage
}

/// Runs text recognition. One call is one attempt: retries and fallbacks
/// belong to `OCRService`, so engines stay small and replaceable in tests.
public protocol OCREngine: AnyObject, Sendable {
    func recognize(_ image: CGImage, mode: OCRComputeMode) async throws -> String
    /// Throws away the current engine so the next call starts from scratch.
    /// For the helper process this kills it; Vision in the new process then
    /// rebuilds whatever compiled model cache macOS purged.
    func reset() async
}

/// The Vision request shared by the in-process engine and the helper process.
enum VisionTextRecognizer {
    static func makeRequest(mode: OCRComputeMode) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        // `.fast` is not an option here: on a full-resolution screenshot it turns
        // Chinese into gibberish (measured 315 nonsense chars against 834 correct
        // ones), so every call needs the accurate recogniser.
        request.recognitionLevel = .accurate
        // Simplified Chinese + English only, which is what this app is used for.
        // Dropping zh-Hant does not change the load time (measured 12.55 s with it and
        // 12.79 s without); it just stops Vision from offering Traditional candidates
        // for Simplified text. Keeping fewer curated languages also avoids the garbled
        // output seen when only en-US was listed.
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        // The languages are already listed, so detection only reshuffles candidates;
        // it also makes the cold-start model load slower (27 s against 14 s).
        request.automaticallyDetectsLanguage = false
        request.usesLanguageCorrection = true
        if mode == .cpuOnly { pinToCPU(request) }
        return request
    }

    /// Hardware acceleration stays the default; this is only the fallback when the
    /// accelerated path keeps failing.
    private static func pinToCPU(_ request: VNRequest) {
        do {
            for (stage, devices) in try request.supportedComputeStageDevices {
                let cpu = devices.first { device in
                    if case .cpu = device { return true }
                    return false
                }
                if let cpu { request.setComputeDevice(cpu, for: stage) }
            }
        } catch {
            Diagnostics.log("ocr: could not pin request to CPU: \(error)")
        }
    }

    static func text(from request: VNRecognizeTextRequest) -> String {
        (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    static func engineError(_ error: Error) -> OCREngineError {
        let ns = error as NSError
        return .recognizer(domain: ns.domain, code: ns.code, description: ns.localizedDescription)
    }
}

/// Runs Vision inside the calling process. Used by tests and as the fallback
/// when the helper executable is unavailable.
public final class InProcessOCREngine: OCREngine, @unchecked Sendable {
    public init() {}

    public func recognize(_ image: CGImage, mode: OCRComputeMode) async throws -> String {
        try Task.checkCancellation()
        let request = VisionTextRecognizer.makeRequest(mode: mode)
        // `perform` is synchronous. Cancelling the Swift task cancels the Vision
        // request too, so a superseded job stops instead of finishing a full
        // screenshot nobody needs.
        let handle = CancellableRequest(request)
        do {
            try await withTaskCancellationHandler {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            } onCancel: {
                handle.cancel()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw VisionTextRecognizer.engineError(error)
        }
        try Task.checkCancellation()
        return VisionTextRecognizer.text(from: request)
    }

    /// Vision keeps its recogniser process-wide, so there is nothing to tear
    /// down here; a retry simply builds a new request.
    public func reset() async {}
}

/// Lets the cancellation handler (which may run on any thread) reach the
/// request; `VNRequest.cancel()` is documented as safe to call concurrently.
final class CancellableRequest: @unchecked Sendable {
    private let request: VNRequest
    init(_ request: VNRequest) { self.request = request }
    func cancel() { request.cancel() }
}
