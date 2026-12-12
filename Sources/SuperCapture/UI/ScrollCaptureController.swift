import AppKit

private final class ScrollPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Selection frame with live feedback. A green wash flashes each time a new
/// frame is stitched in, so the user can see the capture is keeping up; when
/// the page moved but no overlap matched (scrolled too fast, or a jump), the
/// frame turns orange for a moment to warn that a slice may be missing.
private final class BorderView: NSView {
    private var flashAlpha: CGFloat = 0
    private var warningUntil: Date?
    private var feedbackTimer: Timer?

    func flashCaptured() {
        flashAlpha = 0.16
        needsDisplay = true
        runFeedbackTimer()
    }

    func showWarning() {
        warningUntil = Date().addingTimeInterval(1.2)
        needsDisplay = true
        runFeedbackTimer()
    }

    private func runFeedbackTimer() {
        guard feedbackTimer == nil else { return }
        feedbackTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flashAlpha = max(0, self.flashAlpha - 0.02)
                let warningActive = self.warningUntil.map { Date() < $0 } ?? false
                if !warningActive { self.warningUntil = nil }
                self.needsDisplay = true
                if self.flashAlpha == 0, !warningActive {
                    self.feedbackTimer?.invalidate()
                    self.feedbackTimer = nil
                }
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if flashAlpha > 0 {
            NSColor.systemGreen.withAlphaComponent(flashAlpha).setFill()
            bounds.fill()
        }
        let outer = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        NSColor.black.withAlphaComponent(0.55).setStroke()
        outer.lineWidth = 3
        outer.stroke()
        let inner = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        let warning = warningUntil.map { Date() < $0 } ?? false
        (warning ? NSColor.systemOrange : NSColor.white).setStroke()
        inner.lineWidth = 1.5
        inner.stroke()
    }
}

/// Manual scroll-capture session for one fixed region.
///
/// Flow: the overlay hands over a confirmed selection, this controller hides
/// the full-screen dim panels (so the user can scroll the real window with
/// the wheel — the border panel ignores mouse events entirely), photographs
/// the region ten times a second, detects each scroll delta with
/// `ScrollStitcher`, and composites the color frames into one tall image.
/// No new permission is involved: frames come from the same ScreenCaptureKit
/// path as a normal capture, and finishing routes the image through the
/// existing clipboard/OCR pipeline via `onFinish`.
@MainActor
final class ScrollCaptureController {
    var onFinish: ((CGImage) -> Void)?
    var onCancel: (() -> Void)?

    private let selection: CGRect
    private let displayFrame: CGRect
    private let grabber = ScreenGrabber()

    private var borderPanel: ScrollPanel?
    private var borderView: BorderView?
    private var controlPanel: ScrollPanel?
    private var controlSurface: GlassSurfaceView?
    private var statusLabel: NSTextField?
    private var previewView: NSImageView?
    private var previewHeightConstraint: NSLayoutConstraint?
    private var previewWidth: CGFloat = 200
    private var panelBelowSelection = true
    private var keyMonitor: Any?
    private var timer: Timer?
    private var tickInFlight = false
    private var consecutiveFailures = 0
    private var closed = false

    // Compositing state, all in top-left-origin pixel coordinates of the region.
    // It is only ever replaced on the main actor, with a value the background
    // stitch step derived from the previous one (`tickInFlight` keeps those
    // steps strictly sequential).
    private var state = StitchState()
    private var canvasImage: CGImage? { state.canvasImage }

    private nonisolated static let maxPixelCount = 64_000_000   // same budget as AnnotationRenderer
    private nonisolated static let maxHeight = 24_000

    init(selection: CGRect, displayFrame: CGRect) {
        self.selection = selection
        self.displayFrame = displayFrame
    }

    func start() {
        Diagnostics.log("scroll: start selection=\(selection) display=\(displayFrame)")
        buildPanels()
        // Ten photographs a second: the less the page moves between two of
        // them, the more overlap there is to match, so a brisk scroll still
        // stitches. `tickInFlight` drops ticks while a stitch is running.
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // No immediate tick: the overlay's dim panels were ordered out just
        // before this and can still be on screen for the first photograph.
    }

    /// Tears down UI and timers without invoking either callback.
    func invalidate() {
        closed = true
        timer?.invalidate()
        timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        borderPanel?.orderOut(nil)
        controlPanel?.orderOut(nil)
        borderPanel = nil
        controlPanel = nil
        borderView = nil
        controlSurface = nil
        previewView = nil
        statusLabel = nil
    }

    func finish() {
        guard !closed else { return }
        let image = canvasImage
        Diagnostics.log("scroll: finish canvasHeight=\(image?.height ?? -1)")
        invalidate()
        if let image { onFinish?(image) } else { onCancel?() }
    }

    func cancel() {
        guard !closed else { return }
        Diagnostics.log("scroll: cancel canvasHeight=\(canvasImage?.height ?? -1)")
        invalidate()
        onCancel?()
    }

    // MARK: - Panels

    private func buildPanels() {
        let border = ScrollPanel(contentRect: selection.insetBy(dx: -2, dy: -2),
                                 styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        border.isOpaque = false
        border.backgroundColor = .clear
        border.hasShadow = false
        border.hidesOnDeactivate = false
        // `isFloatingPanel` resets the level to .floating, so the level must be
        // assigned after it: below .screenSaver the grabber does not exclude this
        // panel, and its border and green flash were photographed into the frames.
        border.isFloatingPanel = true
        border.level = .screenSaver
        border.isReleasedWhenClosed = false
        border.ignoresMouseEvents = true
        border.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let frame = BorderView(frame: CGRect(origin: .zero, size: selection.insetBy(dx: -2, dy: -2).size))
        border.contentView = frame
        borderView = frame
        border.orderFrontRegardless()
        borderPanel = border

        let surface = GlassSurfaceView(variant: .regular, cornerRadius: 14,
                                       isInteractive: true, withinWindowBlending: true)
        controlSurface = surface
        // Live preview of the stitched canvas: the only place the user can
        // actually see which parts of the page are already captured.
        previewWidth = min(max(selection.width, 140), 300)
        let preview = NSImageView()
        preview.imageScaling = .scaleProportionallyUpOrDown
        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.12).cgColor
        preview.layer?.cornerRadius = 8
        preview.translatesAutoresizingMaskIntoConstraints = false
        let height = preview.heightAnchor.constraint(equalToConstant: 36)
        previewHeightConstraint = height
        previewView = preview

        let label = NSTextField(labelWithString: "滚动长截图 · 滚动页面，往回滚可撤销多截部分，点完成结束")
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .labelColor
        statusLabel = label
        let finishButton = NSButton(title: "完成", target: self, action: #selector(finishAction))
        finishButton.applyLiquidGlassStyle(active: true)
        let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancelAction))
        cancelButton.applyLiquidGlassStyle()
        let controls = NSStackView(views: [label, finishButton, cancelButton])
        controls.orientation = .horizontal
        controls.spacing = 8
        let stack = NSStackView(views: [preview, controls])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        surface.contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: surface.contentContainer.topAnchor),
            stack.leadingAnchor.constraint(equalTo: surface.contentContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: surface.contentContainer.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: surface.contentContainer.bottomAnchor),
            preview.widthAnchor.constraint(equalToConstant: previewWidth),
            height
        ])
        surface.layoutSubtreeIfNeeded()
        let size = surface.fittingSize
        panelBelowSelection = selection.minY - size.height - 10 >= displayFrame.minY + 8
        var origin = CGPoint(x: selection.midX - size.width / 2,
                             y: panelBelowSelection ? selection.minY - size.height - 10
                                                    : selection.maxY + 10)
        origin.x = min(max(origin.x, displayFrame.minX + 8), displayFrame.maxX - size.width - 8)
        origin.y = min(origin.y, displayFrame.maxY - size.height - 8)
        let control = ScrollPanel(contentRect: CGRect(origin: origin, size: size),
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        control.isOpaque = false
        control.backgroundColor = .clear
        control.hasShadow = false
        control.hidesOnDeactivate = false
        // `isFloatingPanel` resets the level to .floating, so the level must be
        // assigned after it: below .screenSaver the grabber does not exclude this
        // panel, and its border and green flash were photographed into the frames.
        control.isFloatingPanel = true
        control.level = .screenSaver
        control.isReleasedWhenClosed = false
        control.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        control.contentView = surface
        control.orderFrontRegardless()
        control.makeKey()
        controlPanel = control

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, !self.closed, event.window === self.controlPanel else { return false }
                switch event.keyCode {
                case 53: self.cancel()
                case 36, 76: self.finish()
                default: return false
                }
                return true
            }
            return consumed ? nil : event
        }
    }

    @objc private func finishAction() { finish() }
    @objc private func cancelAction() { cancel() }

    /// Re-fits the control panel after the preview's height changes, keeping
    /// the edge nearest the selection where it was.
    private func layoutControlPanel() {
        guard let controlPanel, let controlSurface else { return }
        controlSurface.layoutSubtreeIfNeeded()
        let size = controlSurface.fittingSize
        var origin = controlPanel.frame.origin
        origin.x = selection.midX - size.width / 2
        origin.y = panelBelowSelection ? selection.minY - size.height - 10
                                       : selection.maxY + 10
        origin.x = min(max(origin.x, displayFrame.minX + 8), displayFrame.maxX - size.width - 8)
        origin.y = min(max(origin.y, displayFrame.minY + 8), displayFrame.maxY - size.height - 8)
        controlPanel.setFrame(CGRect(origin: origin, size: size), display: true)
    }

    // MARK: - Capture loop

    private func tick() {
        guard !closed, !tickInFlight else { return }
        tickInFlight = true
        Task { [weak self] in
            guard let self else { return }
            defer { tickInFlight = false }
            do {
                // Both session panels (border and controls) must be excluded
                // before the grabber may reuse its content filter.
                let frame = try await grabber.captureRegion(selection, displayFrame: displayFrame,
                                                           minimumExcludedWindows: 2)
                guard !closed else { return }
                consecutiveFailures = 0
                guard frame.width >= 8, frame.height >= 8 else { return }
                // Grayscale conversion, the offset search and re-compositing a
                // canvas that can reach tens of megapixels used to run right here
                // on the main thread, five times a second, stalling the control
                // bar and every other window. They run in the background now.
                let previous = state
                let outcome = await Task.detached(priority: .userInitiated) {
                    Self.stitch(previous, frame: frame)
                }.value
                guard !closed else { return }
                apply(outcome)
            } catch {
                consecutiveFailures += 1
                if consecutiveFailures > 24 {   // about 2.4 s at ten ticks a second
                    Diagnostics.log("scroll: capture failed \(consecutiveFailures) times in a row, cancelling")
                    cancel()
                }
            }
        }
    }

    private func apply(_ outcome: StitchOutcome) {
        switch outcome {
        case .unchanged:
            break
        case .noMatch(let message):
            // The page moved but no overlap matched — a slice may be missing.
            Diagnostics.log(message)
            borderView?.showWarning()
            // Matching continues from the last stitched frame, so the way to
            // recover is to bring that part of the page back into view.
            statusLabel?.stringValue = "没接上 · 往回滚一点就能接着拼，点完成结束"
        case .updated(let next, let thumbnail, let message):
            state = next
            Diagnostics.log(message)
            updateFeedback(thumbnail: thumbnail)
        case .full(let next):
            state = next
            finish()
        }
    }

    struct StitchState: @unchecked Sendable {
        var canvasImage: CGImage?
        var canvasTop = 0        // placement-space top of the current canvas
        var lastFrameTop = 0     // placement-space top of the last matched frame
        var lastGray: GrayFrame?
        var frameWidth = 0
        var frameHeight = 0
        var direction = 0         // +1 capturing downward, -1 upward, 0 unknown
        var stitchedFrames = 0    // frames matched onto the first one
    }

    enum StitchOutcome: @unchecked Sendable {
        case unchanged
        case noMatch(String)
        case updated(StitchState, thumbnail: CGImage?, log: String)
        /// The canvas hit its size budget; finish with what is there.
        case full(StitchState)
    }

    /// Pure step: previous state plus one region frame in, next state out.
    /// Touches nothing but its arguments, so it runs off the main actor.
    nonisolated static func stitch(_ previous: StitchState, frame: CGImage) -> StitchOutcome {
        guard let gray = grayFrame(from: frame) else { return .unchanged }
        var state = previous
        guard let lastGray = state.lastGray else {
            state.canvasImage = frame
            state.frameWidth = frame.width
            state.frameHeight = frame.height
            state.canvasTop = 0
            state.lastFrameTop = 0
            state.lastGray = gray
            return .updated(state, thumbnail: thumbnail(from: frame),
                            log: "scroll: first frame \(frame.width)x\(frame.height)")
        }
        let frameWidth = state.frameWidth, frameHeight = state.frameHeight
        guard frame.width == frameWidth, frame.height == frameHeight else { return .unchanged }
        let stillness = ScrollStitcher.meanAbsoluteDifference(lastGray, gray)
        if stillness < 1.2 { return .unchanged }
        let match = ScrollStitcher.match(previous: lastGray, current: gray)
        guard let dy = match.dy else {
            if state.stitchedFrames == 0 {
                // Nothing is stitched yet, so the first photograph is the odd
                // one out (taken while the overlay was still fading, or a
                // page still settling). Start over from this frame instead of
                // comparing every later frame against it and never matching.
                state.canvasImage = frame
                state.canvasTop = 0
                state.lastFrameTop = 0
                state.lastGray = gray
                return .updated(state, thumbnail: thumbnail(from: frame),
                                log: "scroll: first frame replaced best=\(fmt(match.bestScore)) second=\(fmt(match.runnerUpScore))")
            }
            return .noMatch("scroll: no match stillness=\(fmt(stillness)) best=\(fmt(match.bestScore)) second=\(fmt(match.runnerUpScore)) fixedTop=\(match.fixedTop) fixedBottom=\(match.fixedBottom) canvasHeight=\(state.canvasImage?.height ?? 0)")
        }
        guard dy != 0 else { return .unchanged }
        guard let canvasImage = state.canvasImage else { return .unchanged }

        let plan = ScrollStitcher.layout(canvasTop: state.canvasTop, canvasHeight: canvasImage.height,
                                         lastFrameTop: state.lastFrameTop, frameHeight: frameHeight,
                                         dy: dy, paintTop: match.paintTop, paintBottom: match.paintBottom,
                                         direction: state.direction)
        guard plan.canvasHeight <= maxHeight, plan.canvasHeight * frameWidth <= maxPixelCount else {
            return .full(state)
        }
        var kept = canvasImage
        if plan.keptCanvasTop > 0 || plan.keptCanvasHeight < canvasImage.height {
            // CGImage cropping uses top-left pixel coordinates.
            guard let trimmed = canvasImage.cropping(to: CGRect(x: 0, y: plan.keptCanvasTop, width: frameWidth,
                                                                height: plan.keptCanvasHeight)) else {
                return .unchanged
            }
            kept = trimmed
        }
        var source = frame
        if plan.frameSourceTop > 0 || plan.frameSourceBottom > 0 {
            let sourceHeight = frameHeight - plan.frameSourceTop - plan.frameSourceBottom
            guard sourceHeight > 0,
                  let cropped = frame.cropping(to: CGRect(x: 0, y: plan.frameSourceTop, width: frameWidth,
                                                          height: sourceHeight)) else {
                return .unchanged
            }
            source = cropped
        }
        guard let context = CGContext(data: nil, width: frameWidth, height: plan.canvasHeight,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return .full(state)
        }
        // CGContext origin is bottom-left; convert top-origin placements.
        let newHeight = plan.canvasHeight
        let keptTop = state.canvasTop + plan.keptCanvasTop - plan.canvasTop
        context.draw(kept, in: CGRect(x: 0, y: newHeight - keptTop - kept.height,
                                      width: frameWidth, height: kept.height))
        let sourceTop = plan.frameTop + plan.frameSourceTop - plan.canvasTop
        context.draw(source, in: CGRect(x: 0, y: newHeight - sourceTop - source.height,
                                        width: frameWidth, height: source.height))
        guard let merged = context.makeImage() else { return .unchanged }
        state.canvasImage = merged
        state.canvasTop = plan.canvasTop
        state.lastFrameTop = plan.frameTop
        state.lastGray = gray
        state.direction = plan.direction
        state.stitchedFrames += 1
        return .updated(state, thumbnail: thumbnail(from: merged),
                        log: "scroll: stitched dy=\(dy) best=\(fmt(match.bestScore)) second=\(fmt(match.runnerUpScore)) fixedTop=\(match.fixedTop) fixedBottom=\(match.fixedBottom) skipTop=\(plan.frameSourceTop) skipBottom=\(plan.frameSourceBottom) direction=\(plan.direction) canvasHeight=\(merged.height)")
    }

    private nonisolated static func fmt(_ value: Double) -> String {
        value.isFinite ? String(format: "%.2f", value) : "inf"
    }

    /// Everything the user can see about capture progress lives here: the
    /// height readout, the live preview of the stitched canvas, and the
    /// border flash confirming the frame landed.
    private func updateFeedback(thumbnail: CGImage?) {
        guard let canvasImage else { return }
        statusLabel?.stringValue = "滚动长截图 · 已捕获 \(canvasImage.height) px · 往回滚可撤销，点完成结束"
        borderView?.flashCaptured()
        guard let previewView, let thumbnail else { return }
        previewView.image = NSImage(cgImage: thumbnail,
                                    size: NSSize(width: thumbnail.width, height: thumbnail.height))
        // The preview is the only place the user can check the stitch, so
        // let it grow well past the old 150 pt cap — up to 480 pt — but
        // never taller than the space on the panel's side of the selection,
        // so the controls stay on screen.
        let aspectHeight = previewWidth * CGFloat(thumbnail.height) / CGFloat(thumbnail.width)
        let chrome = (controlSurface?.fittingSize.height ?? 56) - (previewHeightConstraint?.constant ?? 36)
        let room = panelBelowSelection ? selection.minY - displayFrame.minY
                                       : displayFrame.maxY - selection.maxY
        let cap = max(60, min(480, room - chrome - 26))
        let displayHeight = min(cap, max(30, aspectHeight))
        if let constraint = previewHeightConstraint, abs(constraint.constant - displayHeight) > 2 {
            constraint.constant = displayHeight
            layoutControlPanel()
        }
    }

    /// Bounded downscale of the stitched canvas for the control-bar preview;
    /// proportional, at most 600×1200 px regardless of canvas size, so the
    /// enlarged preview stays crisp on Retina displays.
    private nonisolated static func thumbnail(from image: CGImage) -> CGImage? {
        let scale = min(600 / CGFloat(image.width), 1200 / CGFloat(image.height), 1)
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// Grayscale copy at full height (so detected offsets are exact pixel rows)
    /// with the width capped for matching speed. Row 0 is the top row.
    private nonisolated static func grayFrame(from image: CGImage) -> GrayFrame? {
        let height = image.height
        let width = min(image.width, 480)
        guard width >= 8, height >= 40 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            // Bitmap memory is already top-row first. Flipping here reverses
            // the measured scroll direction relative to the color canvas.
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? GrayFrame(width: width, height: height, pixels: pixels) : nil
    }
}
