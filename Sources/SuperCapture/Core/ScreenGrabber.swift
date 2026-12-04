import AppKit
import ScreenCaptureKit

public enum CaptureError: LocalizedError {
    case permissionRequired, displayUnavailable, invalidSelection, allocationFailed, scrollNeedsSingleDisplay

    public var errorDescription: String? {
        switch self {
        case .permissionRequired: return "请在系统设置 → 隐私与安全性 → 屏幕与系统录音中允许 SuperTools，然后重试。"
        case .displayUnavailable: return "显示器已改变，请重新截图。"
        case .invalidSelection: return "选区为空或过大，请缩小选区。"
        case .allocationFailed: return "无法创建截图图像。"
        case .scrollNeedsSingleDisplay: return "滚动长截图的选区需完整位于一台显示器内，请调整选区后重试。"
        }
    }
}

public struct DisplayFrame {
    public let frame: CGRect
    public let image: CGImage
}

@MainActor
public final class ScreenGrabber {
    public init() {}

    public func capture() async throws -> [DisplayFrame] {
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw CaptureError.permissionRequired
        }
        let screens = NSScreen.screens
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        // Exclude only this app's capture-session panels, never the whole
        // application. The panels sit at the screen-saver level and a scroll
        // session grabs frames while its border and control panels are on
        // screen, so they must stay out of the pixels; the app's ordinary
        // windows (settings, history, update prompt — normal/floating
        // level) are legitimate screenshot content like any other app's,
        // and excluding the whole application made the settings window
        // impossible to screenshot with SuperTools itself.
        let ownSessionWindows = content.windows.filter {
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
                && $0.windowLayer >= NSWindow.Level.screenSaver.rawValue
        }
        Diagnostics.log("grabber: excluding \(ownSessionWindows.count) own session window(s)")
        // One ScreenCaptureKit request per display, all in flight at once: a serial
        // loop made the second screen wait for the first even though the captures
        // are independent. The results are keyed by screen index so the frame order
        // still matches `NSScreen.screens`.
        let frames = try await withThrowingTaskGroup(of: (Int, DisplayFrame).self) { group in
            for (index, screen) in screens.enumerated() {
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                      let display = content.displays.first(where: { $0.displayID == number.uint32Value }) else {
                    throw CaptureError.displayUnavailable
                }
                let filter = SCContentFilter(display: display, excludingWindows: ownSessionWindows)
                let configuration = SCStreamConfiguration()
                // A Retina display reports its *point* size through CGDisplayPixelsWide.
                // Asking ScreenCaptureKit for that count halves the resolution on every
                // 2x screen, so the overlay preview and the cropped result are both
                // upscaled and look blurry. Capture at real backing pixels instead.
                let scale = max(screen.backingScaleFactor, 1)
                configuration.width = Int((CGFloat(display.width) * scale).rounded())
                configuration.height = Int((CGFloat(display.height) * scale).rounded())
                configuration.showsCursor = false
                configuration.capturesAudio = false
                let frame = screen.frame
                group.addTask {
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter,
                                                                          configuration: configuration)
                    Diagnostics.log("grabber: display=\(display.displayID) points=\(display.width)x\(display.height) scale=\(scale) captured=\(image.width)x\(image.height)")
                    return (index, DisplayFrame(frame: frame, image: image))
                }
            }
            var captured: [(Int, DisplayFrame)] = []
            for try await result in group { captured.append(result) }
            return captured.sorted { $0.0 < $1.0 }.map(\.1)
        }
        try Task.checkCancellation()
        guard screens.map(\.frame) == NSScreen.screens.map(\.frame) else {
            throw CaptureError.displayUnavailable
        }
        return frames
    }

    /// Cached for a scroll session: the shareable-content query is an IPC round
    /// trip to the window server, and the session windows to exclude do not
    /// change once both of them are on screen.
    private var regionFilter: (display: CGDirectDisplayID, filter: SCContentFilter, excluded: Int)?

    /// Captures only `selection` (global AppKit points) on the display whose
    /// frame is `displayFrame`, at that display's backing resolution.
    ///
    /// Scroll capture polls five times a second; grabbing every attached
    /// display in full and cropping afterwards moved tens of megabytes per
    /// frame for a region that is usually a fraction of one screen. The pixel
    /// rect is snapped to whole backing pixels so every frame of a session has
    /// the same size and sampling grid.
    public func captureRegion(_ selection: CGRect, displayFrame: CGRect,
                              minimumExcludedWindows: Int) async throws -> CGImage {
        guard CGPreflightScreenCaptureAccess() else { throw CaptureError.permissionRequired }
        guard let screen = NSScreen.screens.first(where: { $0.frame == displayFrame }),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            throw CaptureError.displayUnavailable
        }
        let displayID = number.uint32Value
        let filter: SCContentFilter
        if let cached = regionFilter, cached.display == displayID, cached.excluded >= minimumExcludedWindows {
            filter = cached.filter
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw CaptureError.displayUnavailable
            }
            let own = content.windows.filter {
                $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
                    && $0.windowLayer >= NSWindow.Level.screenSaver.rawValue
            }
            Diagnostics.log("grabber: region filter excluding \(own.count) own session window(s)")
            filter = SCContentFilter(display: display, excludingWindows: own)
            regionFilter = (displayID, filter, own.count)
        }
        let scale = max(screen.backingScaleFactor, 1)
        let local = selection.intersection(displayFrame)
        guard !local.isNull, local.width >= 1, local.height >= 1 else { throw CaptureError.invalidSelection }
        // Display-local, top-left origin, snapped to the backing pixel grid.
        let pixels = CGRect(x: (local.minX - displayFrame.minX) * scale,
                            y: (displayFrame.maxY - local.maxY) * scale,
                            width: local.width * scale, height: local.height * scale).integral
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = CGRect(x: pixels.minX / scale, y: pixels.minY / scale,
                                          width: pixels.width / scale, height: pixels.height / scale)
        configuration.width = Int(pixels.width)
        configuration.height = Int(pixels.height)
        configuration.showsCursor = false
        configuration.capturesAudio = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        return image
    }
}
