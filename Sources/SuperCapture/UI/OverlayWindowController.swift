import AppKit

private final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class OverlayWindowController {
    enum Tool { case selection, rectangle, mosaic }
    private enum Gesture {
        case create(CGPoint), move(CGPoint, CGRect), resize(ResizeHandle, CGRect), annotate(CGPoint)
    }

    private var panels: [CapturePanel] = []
    private var frames: [DisplayFrame] = []
    private var captureTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var gesture: Gesture?
    private var annotations: [CaptureAnnotation] = []
    private var pendingAnnotation: CaptureAnnotation?
    private var scrollCapture: ScrollCaptureController?
    /// True while any capture UI is on screen — the selection overlay or a
    /// scroll session. The updater consults this before replacing the app,
    /// so an automatic install never kills an in-progress capture.
    public var isCaptureActive: Bool { isPresented || scrollCapture != nil }
    private let sessionKeys = SessionHotKeys()
    private var generation = 0
    private var isPresented = false
    private let grabber = ScreenGrabber()
    static let colors: [NSColor] = [.systemRed, .systemYellow, .systemBlue]
    static let colorNames = ["红", "黄", "蓝"]
    static let widths: [CGFloat] = [2, 4, 6]
    private var colors: [NSColor] { Self.colors }
    private var widths: [CGFloat] { Self.widths }
    var selection = CGRect.null
    /// Ordinary windows on screen when the frames were grabbed, front to back
    /// (global AppKit points). A click without a drag selects one of them whole.
    private var windowTargets: [CGRect] = []
    /// The window a click would select right now: the one under the pointer
    /// while nothing is selected. `.null` when there is none.
    private(set) var hoverWindow = CGRect.null
    var tool: Tool = .selection
    /// The rectangle colour and line width carry over between captures and
    /// launches: re-picking them on every screenshot was the main complaint.
    var colorIndex = OverlayWindowController.storedIndex(OverlayWindowController.colorKey) {
        didSet { UserDefaults.standard.set(colorIndex, forKey: Self.colorKey) }
    }
    var widthIndex = OverlayWindowController.storedIndex(OverlayWindowController.widthKey) {
        didSet { UserDefaults.standard.set(widthIndex, forKey: Self.widthKey) }
    }
    private static let colorKey = "capture.rectangleColorIndex"
    private static let widthKey = "capture.rectangleWidthIndex"

    private static func storedIndex(_ key: String) -> Int {
        min(max(UserDefaults.standard.integer(forKey: key), 0), 2)
    }
    /// Confirmation keys, configured by the host and read only while the overlay
    /// owns the keyboard. Defaults: Return copies the image, Space copies OCR text.
    public var imageKey = ActionKey.imageDefault
    public var textKey = ActionKey.textDefault
    var isDragging: Bool { gesture != nil }
    var visibleAnnotations: [CaptureAnnotation] { annotations + (pendingAnnotation.map { [$0] } ?? []) }
    var statusText: String {
        if isPresented && frames.isEmpty { return "正在读取屏幕 · Esc 取消" }
        let toolName: String
        switch tool {
        case .selection: toolName = "选区"
        case .rectangle: toolName = "矩形"
        case .mosaic: toolName = "马赛克"
        }
        // Colour and width only style rectangles; listing them under the
        // selection or mosaic tool suggested they applied there too.
        let style = tool == .rectangle
            ? " · \(Self.colorNames[colorIndex]) · \(Int(widths[widthIndex])) pt" : ""
        if selection.isNull {
            return hoverWindow.isNull ? "拖动框选 · Esc 取消" : "单击选取窗口 · 拖动框选 · Esc 取消"
        }
        return "\(Int(selection.width)) × \(Int(selection.height)) · \(toolName)\(style) · \(imageKey.displayString) 复制 · \(textKey.displayString) 取字 · L 长截图 · Esc 取消"
    }

    public var onCapture: ((CGImage, Bool) -> Void)?
    public var onError: ((Error) -> Void)?

    public init() {
        preparePanels()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                // This notification fires for changes that do not alter the capture
                // geometry (the Dock appearing when the activation policy changes is one
                // of them). Rebuilding the panels then would tear down a live overlay.
                let current = NSScreen.screens.map(\.frame)
                let prepared = self.panels.map(\.frame)
                Diagnostics.log("overlay: screen parameters changed, prepared=\(prepared.count) current=\(current.count) same=\(prepared == current)")
                guard prepared != current else { return }
                self.cancel()
                self.preparePanels()
            }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.isPresented else { return false }
                let isOurPanel = event.window.map { window in self.panels.contains { $0 === window } } ?? false
                Diagnostics.log("overlay: keyDown \(event.keyCode) window=OURS:\(isOurPanel) active=\(NSApp.isActive)")
                guard event.keyCode != 48, isOurPanel,
                      let canvas = event.window?.contentView as? CanvasView else { return false }
                canvas.keyDown(with: event)
                return true
            }
            return consumed ? nil : event
        }
    }

    public func present() {
        Diagnostics.log("overlay: present() captureTaskNil=\(captureTask == nil) isPresented=\(isPresented) panels=\(panels.count)")
        guard captureTask == nil, !isPresented else {
            Diagnostics.log("overlay: present() ignored — already presenting")
            return
        }
        guard CGPreflightScreenCaptureAccess() else {
            Diagnostics.log("overlay: no screen recording permission — requesting")
            CGRequestScreenCaptureAccess()
            onError?(CaptureError.permissionRequired)
            return
        }
        Diagnostics.log("overlay: permission OK, capturing \(panels.count) panel(s)")
        generation += 1
        let token = generation
        selection = .null
        hoverWindow = .null
        windowTargets = []
        annotations.removeAll()
        tool = .selection
        isPresented = true
        // Capture before anything is shown or activated. Taking focus first makes the
        // system redraw the menu bar for this process, and grabbing mid-redraw froze
        // a half-drawn menu bar into the screenshot. The overlays are excluded from
        // the filter anyway, so they do not need to be on screen for the grab.
        captureTask = Task { [weak self] in
            guard let self else { return }
            do {
                // Read the window list alongside the grab so click targets match
                // the frozen frames. Our own panels are ordered out here, and
                // sit above layer 0 anyway, so they never become targets.
                let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                            kCGNullWindowID) as? [[String: Any]] ?? []
                let images = try await grabber.capture()
                try Task.checkCancellation()
                guard token == generation else {
                    Diagnostics.log("overlay: capture superseded (token \(token) != \(self.generation))")
                    return
                }
                frames = images
                windowTargets = WindowTargets.targets(fromWindowList: windowList,
                                                      primaryHeight: NSScreen.screens.first?.frame.height ?? 0,
                                                      desktop: desktop)
                hoverWindow = WindowTargets.window(at: NSEvent.mouseLocation, in: windowTargets) ?? .null
                Diagnostics.log("overlay: captured \(images.count) frame(s), \(windowTargets.count) window target(s)")
                for (panel, display) in zip(panels, images) {
                    guard let canvas = panel.contentView as? CanvasView else { continue }
                    canvas.displayFrame = display.frame
                    canvas.image = display.image
                    panel.setFrame(display.frame, display: false)
                    canvas.refresh()
                }
                present(images.count)
            } catch is CancellationError {
                Diagnostics.log("overlay: capture cancelled")
            } catch {
                Diagnostics.log("overlay: capture failed — \(error.localizedDescription)")
                if token == generation {
                    cancel()
                    onError?(error)
                }
            }
            if token == generation { captureTask = nil }
        }
    }

    /// Put the already-grabbed frames on screen and take the keyboard.
    ///
    /// The app is deliberately NOT activated. Activation is what made
    /// Stage Manager animate a full app switch on every capture — the
    /// whole-screen shake — and it swapped the menu bar under the frozen
    /// frames besides. The panels are non-activating, so they can be key
    /// and receive keystrokes while the front app keeps its activation;
    /// Escape and the confirm keys are additionally registered as Carbon
    /// session hotkeys (see `SessionHotKeys`) so they never depend on
    /// panel key routing alone.
    private func present(_ frameCount: Int) {
        for panel in panels {
            (panel.contentView as? CanvasView)?.refresh()
            // Re-assert the level: a window that was ordered out and back can come
            // back at the default floating level, hidden behind full-screen apps.
            panel.level = .screenSaver
            panel.orderFrontRegardless()
        }
        let mouse = NSEvent.mouseLocation
        let activePanel = panels.first(where: { $0.frame.contains(mouse) }) ?? panels.first
        activePanel?.makeKey()
        activePanel?.makeFirstResponder(activePanel?.contentView)
        settleKeyWindow(activePanel)
        registerSessionKeys()
        Diagnostics.log("overlay: shown frames=\(frameCount) active=\(NSApp.isActive) key=\(activePanel?.isKeyWindow == true) policy=\(NSApp.activationPolicy().rawValue)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            Diagnostics.log("overlay: +400ms active=\(NSApp.isActive) key=\(activePanel?.isKeyWindow == true)")
        }
    }

    /// Re-assert key-window status until the panel holds it. The panel is
    /// non-activating, so this never activates the app; it only repeats
    /// `makeKey` briefly in case the first call raced the window server,
    /// and stops as soon as the panel is key.
    private func settleKeyWindow(_ panel: CapturePanel?, attempt: Int = 0) {
        guard isPresented, let panel else { return }
        if panel.isKeyWindow { return }
        panel.makeKey()
        panel.makeFirstResponder(panel.contentView)
        guard attempt < 10 else {
            Diagnostics.log("overlay: settleKey end key=\(panel.isKeyWindow)")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.settleKeyWindow(panel, attempt: attempt + 1)
        }
    }

    /// Carbon backstop for the keys that must work in every session:
    /// Escape cancels, the confirm keys finish — during a scroll session
    /// they drive the session instead. Registered for the session only
    /// and dropped in `cancel()`, which every exit path runs.
    private func registerSessionKeys() {
        var keys: [(action: SessionHotKeys.Action, keyCode: Int, modifiers: Int)] = [
            (.escape, 53, 0),
            (.confirmText, 36, 512) // Shift+Return, the always-available text confirm
        ]
        keys.append((.confirmText, textKey.keyCode, textKey.modifiers))
        keys.append((.confirmImage, imageKey.keyCode, imageKey.modifiers))
        // Return and keypad Enter are interchangeable confirm keys.
        if textKey.keyCode == 36 { keys.append((.confirmText, 76, textKey.modifiers)) }
        if textKey.keyCode == 76 { keys.append((.confirmText, 36, textKey.modifiers)) }
        if imageKey.keyCode == 36 { keys.append((.confirmImage, 76, imageKey.modifiers)) }
        if imageKey.keyCode == 76 { keys.append((.confirmImage, 36, imageKey.modifiers)) }
        sessionKeys.onAction = { [weak self] action in
            guard let self else { return }
            if let scrollCapture {
                switch action {
                case .escape: scrollCapture.cancel()
                case .confirmImage, .confirmText: scrollCapture.finish()
                }
                return
            }
            switch action {
            case .escape: cancel()
            case .confirmImage: confirm(textOnly: false)
            case .confirmText: confirm(textOnly: true)
            }
        }
        sessionKeys.start(keys: keys)
    }

    private func preparePanels() {
        for panel in panels { panel.close() }
        panels = NSScreen.screens.map { screen in
            // A non-activating panel: `CapturePanel` overrides `canBecomeKey`,
            // so the panel can be the key window and take keystrokes without
            // activating the app — the arrangement the scroll-capture panels
            // in this codebase already use.
            let panel = CapturePanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            // This panel displays a frozen desktop. AppKit's window zoom would
            // momentarily shrink the entire desktop image as the panel appears.
            panel.animationBehavior = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            // Pointer moves drive the window highlight before anything is selected.
            panel.acceptsMouseMovedEvents = true
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            // `isFloatingPanel` forces the window back to .floating, so the level
            // must be assigned after it (and never through the property at all).
            panel.level = .screenSaver
            let view = CanvasView(frame: CGRect(origin: .zero, size: screen.frame.size))
            view.autoresizingMask = [.width, .height]
            view.displayFrame = screen.frame
            view.coordinator = self
            panel.contentView = view
            return panel
        }
    }

    private var desktop: CGRect { frames.reduce(CGRect.null) { $0.union($1.frame) } }

    func refresh() {
        for panel in panels { (panel.contentView as? CanvasView)?.refresh() }
    }

    /// Tracks the window under the pointer while nothing is selected, so the
    /// overlay can show which window a click would capture.
    func hover(at point: CGPoint) {
        let target: CGRect
        if isPresented, !frames.isEmpty, gesture == nil, selection.isNull {
            target = WindowTargets.window(at: point, in: windowTargets) ?? .null
        } else {
            target = .null
        }
        guard target != hoverWindow else { return }
        hoverWindow = target
        refresh()
    }

    func begin(at point: CGPoint) {
        guard isPresented, !frames.isEmpty else { return }
        if tool != .selection, selection.contains(point), annotations.count < 200 {
            gesture = .annotate(point)
        } else if !selection.isNull,
                  let handle = ResizeHandle.allCases.first(where: {
                      let p = $0.point(in: selection)
                      return abs(p.x - point.x) <= 10 && abs(p.y - point.y) <= 10
                  }) {
            gesture = .resize(handle, selection)
        } else if selection.contains(point) {
            gesture = .move(point, selection)
        } else {
            annotations.removeAll()
            selection = .null
            // A press outside an existing selection may become a click on a
            // window; light it up for the duration of the press.
            hoverWindow = WindowTargets.window(at: point, in: windowTargets) ?? .null
            gesture = .create(point)
        }
        refresh()
    }

    func drag(to point: CGPoint) {
        guard let gesture else { return }
        switch gesture {
        case .create(let start):
            // Pointer jitter inside the click tolerance is not a drag yet: keep
            // the window highlight instead of flashing a few-pixel selection.
            if selection.isNull, WindowTargets.isClick(from: start, to: point) { break }
            hoverWindow = .null
            selection = SelectionGeometry.rectangle(from: start, to: point, within: desktop)
        case .move(let start, let original):
            // Marks stay attached to their original desktop pixels when selection changes.
            selection = SelectionGeometry.moved(original, by: CGSize(width: point.x - start.x, height: point.y - start.y),
                                                within: desktop)
        case .resize(let handle, let original):
            selection = handle.resized(original, to: point, within: desktop)
        case .annotate(let start):
            let rect = SelectionGeometry.rectangle(from: start, to: point, within: selection)
            pendingAnnotation = CaptureAnnotation(kind: tool == .mosaic ? .mosaic : .rectangle, rect: rect,
                                                  color: colors[colorIndex], lineWidth: widths[widthIndex])
        }
        refresh()
    }

    func end(at point: CGPoint) {
        var clickStart: CGPoint?
        if case .create(let start) = gesture { clickStart = start }
        drag(to: point)
        if let pendingAnnotation, pendingAnnotation.rect.width >= 1, pendingAnnotation.rect.height >= 1 {
            annotations.append(pendingAnnotation)
        }
        pendingAnnotation = nil
        gesture = nil
        // A press and release with no drag selects the whole window under it,
        // like the system's window capture. The selection then behaves exactly
        // like a dragged one: annotate, copy, OCR or scroll capture.
        if let clickStart, selection.isNull,
           let window = WindowTargets.window(at: clickStart, in: windowTargets) {
            selection = window
            Diagnostics.log("overlay: click selected window \(window)")
        }
        if selection.width < 1 || selection.height < 1 { selection = .null }
        hoverWindow = .null
        refresh()
        if selection.isNull { hover(at: point) }
    }

    func nudge(dx: CGFloat, dy: CGFloat, fast: Bool) {
        guard !selection.isNull else { return }
        let step: CGFloat = fast ? 10 : 1
        selection = SelectionGeometry.moved(selection, by: CGSize(width: dx * step, height: dy * step), within: desktop)
        refresh()
    }

    func undo() {
        if !annotations.isEmpty { annotations.removeLast() }
        refresh()
    }

    /// Hands the current selection to a manual scroll-capture session.
    ///
    /// The dim panels order out so wheel events reach the window underneath;
    /// the session shows only a mouse-transparent frame plus a small control
    /// bar. Finishing delivers the stitched image through the normal
    /// `onCapture` path (image only — annotations do not apply to a region
    /// whose content moves).
    func beginScrollCapture() {
        guard isPresented, !frames.isEmpty, gesture == nil, scrollCapture == nil,
              !selection.isNull, selection.width >= 40, selection.height >= 40 else { return }
        guard let display = frames.first(where: { $0.frame.contains(selection) }) else {
            onError?(CaptureError.scrollNeedsSingleDisplay)
            return
        }
        let session = ScrollCaptureController(selection: selection, displayFrame: display.frame)
        session.onFinish = { [weak self] image in
            guard let self else { return }
            scrollCapture = nil
            cancel()
            onCapture?(image, false)
        }
        session.onCancel = { [weak self] in
            guard let self else { return }
            scrollCapture = nil
            cancel()
        }
        scrollCapture = session
        // The session grabs its own frames; the frozen full-display frames are
        // tens of megabytes per Retina screen and nothing reads them again.
        for panel in panels {
            panel.orderOut(nil)
            (panel.contentView as? CanvasView)?.image = nil
        }
        frames.removeAll()
        session.start()
    }

    func confirm(textOnly: Bool) {
        guard isPresented, !frames.isEmpty, gesture == nil else { return }
        do {
            let image = try AnnotationRenderer.render(frames: frames, selection: selection, annotations: annotations)
            cancel()
            onCapture?(image, textOnly)
        } catch {
            onError?(error)
        }
    }

    public func cancel() {
        sessionKeys.stop()
        if let scrollCapture {
            self.scrollCapture = nil
            scrollCapture.invalidate()
        }
        generation += 1
        captureTask?.cancel()
        captureTask = nil
        isPresented = false
        for panel in panels {
            panel.orderOut(nil)
            (panel.contentView as? CanvasView)?.image = nil
            panel.contentView?.layer?.contents = nil
            panel.contentView?.needsDisplay = true
        }
        frames.removeAll()
        annotations.removeAll()
        pendingAnnotation = nil
        gesture = nil
        selection = .null
        hoverWindow = .null
        windowTargets = []
        // Back to a menu bar app once the capture finishes so no Dock icon or
        // app-switcher entry lingers after the overlay closes.
        if NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    public func stop() {
        cancel()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        for panel in panels { panel.close() }
        panels.removeAll()
    }
}
