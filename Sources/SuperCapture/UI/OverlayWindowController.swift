import AppKit
import UniformTypeIdentifiers

private final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
public final class OverlayWindowController {
    enum Tool { case selection, rectangle, mosaic }
    struct SelectionSnapshot {
        let selection: CGRect
        let annotations: [CaptureAnnotation]
        // Only strokes added after this operation should be undone before it.
        let retainedAnnotationCount: Int
    }
    private enum Gesture {
        case create(CGPoint), move(CGPoint, CGRect), resize(ResizeHandle, CGRect), annotate(CGPoint)
    }

    private var panels: [CapturePanel] = []
    private var frames: [DisplayFrame] = []
    private var captureTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var keyMonitor: Any?
    private var gesture: Gesture?
    private(set) var annotations: [CaptureAnnotation] = []
    private var pendingAnnotation: CaptureAnnotation?
    private var undoSnapshots: [SelectionSnapshot] = []
    private static let maxUndoSnapshots = 20
    private var scrollCapture: ScrollCaptureController?
    /// Testability seam: defaults to starting a real `ScrollCaptureController`.
    var scrollSessionStarter: ((CGRect, CGRect) -> ScrollCaptureController?)?
    /// True while any capture UI is on screen — the selection overlay or a
    /// scroll session. The updater consults this before replacing the app,
    /// so an automatic install never kills an in-progress capture.
    public var isCaptureActive: Bool { isPresented || scrollCapture != nil }
    private let sessionKeys = SessionHotKeys()
    private var generation = 0
    private(set) var isPresented = false
    private let grabber = ScreenGrabber()
    static let colors: [NSColor] = CapturePalette.annotationColors
    static let colorNames = CapturePalette.annotationColorNames
    static let widths: [CGFloat] = [2, 4, 6]
    static let widthNames = ["细", "中", "粗"]
    private var colors: [NSColor] { Self.colors }
    private var widths: [CGFloat] { Self.widths }
    var selection = CGRect.null
    /// Ordinary windows on screen when the frames were grabbed, front to back
    /// (global AppKit points). A click without a drag selects one of them whole.
    private var windowTargets: [CGRect] = []
    /// The window a click would select right now: the one under the pointer
    /// while nothing is selected. `.null` when there is none.
    private(set) var hoverWindow = CGRect.null
    /// Last observed pointer location in global AppKit coordinates.
    private(set) var pointerLocation: CGPoint?
    /// Incremented whenever a click selects a whole window, so the canvas can
    /// play a crisp shutter-confirmation scale pulse.
    private(set) var windowClickPulseID = 0
    /// Armed when the user tries to start scroll capture while annotations exist.
    /// A second press enters scroll capture intentionally; any other action clears it.
    private(set) var scrollCaptureWarningPending = false
    var tool: Tool = .selection {
        didSet {
            if tool != oldValue { scrollCaptureWarningPending = false }
        }
    }
    /// The rectangle colour and line width carry over between captures and
    /// launches: re-picking them on every screenshot was the main complaint.
    var colorIndex = OverlayWindowController.storedIndex(
        OverlayWindowController.colorKey,
        upperBound: OverlayWindowController.colors.count - 1
    ) {
        didSet {
            let clamped = Self.clampedColorIndex(colorIndex)
            if colorIndex != clamped {
                colorIndex = clamped
                return
            }
            scrollCaptureWarningPending = false
            UserDefaults.standard.set(colorIndex, forKey: Self.colorKey)
        }
    }
    var widthIndex = OverlayWindowController.storedIndex(
        OverlayWindowController.widthKey,
        upperBound: OverlayWindowController.widths.count - 1
    ) {
        didSet {
            let clamped = Self.clampedWidthIndex(widthIndex)
            if widthIndex != clamped {
                widthIndex = clamped
                return
            }
            scrollCaptureWarningPending = false
            UserDefaults.standard.set(widthIndex, forKey: Self.widthKey)
        }
    }
    static let colorKey = "capture.rectangleColorIndex"
    static let widthKey = "capture.rectangleWidthIndex"
    static let lastSelectionRectKey = "capture.lastSelectionRect"

    private let defaults: UserDefaults
    private(set) var lastSelection: CGRect

    static func clampedColorIndex(_ value: Int) -> Int {
        min(max(value, 0), colors.count - 1)
    }

    static func clampedWidthIndex(_ value: Int) -> Int {
        min(max(value, 0), widths.count - 1)
    }

    static func storedIndex(_ key: String, upperBound: Int, defaults: UserDefaults = .standard) -> Int {
        min(max(defaults.integer(forKey: key), 0), max(0, upperBound))
    }

    static func storedLastSelection(defaults: UserDefaults = .standard) -> CGRect {
        guard let values = defaults.array(forKey: lastSelectionRectKey) as? [Double],
              values.count == 4,
              values.allSatisfy(\.isFinite),
              values[2] >= 1, values[3] >= 1 else {
            return .null
        }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    // An asynchronous save can finish after a newer capture was confirmed.
    private var lastCompletedGeneration = -1

    private func saveLastSelection(_ rect: CGRect, from session: Int) {
        guard session > lastCompletedGeneration,
              !rect.isNull, rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite,
              rect.width >= 1, rect.height >= 1 else { return }
        lastCompletedGeneration = session
        lastSelection = rect
        defaults.set([Double(rect.origin.x), Double(rect.origin.y),
                      Double(rect.size.width), Double(rect.size.height)],
                     forKey: Self.lastSelectionRectKey)
    }

    /// Confirmation keys, configured by the host and read only while the overlay
    /// owns the keyboard. Defaults: Space copies the image, Return copies OCR text,
    /// ⇧R restores the previous selection throughout the overlay session.
    public var imageKey = ActionKey.imageDefault
    public var textKey = ActionKey.textDefault
    public var lastSelectionKey = ActionKey.lastSelectionDefault
    var isDragging: Bool { gesture != nil }
    var isCreatingSelection: Bool {
        if case .create = gesture { return true }
        return false
    }
    var isMovingSelection: Bool {
        if case .move = gesture { return true }
        return false
    }
    var activeResizeHandle: ResizeHandle? {
        if case .resize(let handle, _) = gesture { return handle }
        return nil
    }
    /// True while the user is aiming a starting pixel, dragging a new selection,
    /// or resizing a selection handle.
    var showsSelectionLoupe: Bool {
        guard isPresented, !frames.isEmpty else { return false }
        if selection.isNull {
            return gesture == nil || isCreatingSelection
        }
        return isCreatingSelection || activeResizeHandle != nil
    }

    func loupeDisplayFrame(for pointer: CGPoint) -> CGRect? {
        if let exact = frames.first(where: { $0.frame.contains(pointer) }) {
            return exact.frame
        }
        if let boundary = frames.first(where: {
            pointer.x >= $0.frame.minX && pointer.x <= $0.frame.maxX &&
            pointer.y >= $0.frame.minY && pointer.y <= $0.frame.maxY
        }) {
            return boundary.frame
        }
        return nil
    }
    var visibleAnnotations: [CaptureAnnotation] { annotations + (pendingAnnotation.map { [$0] } ?? []) }
    var canUndo: Bool { !annotations.isEmpty || !undoSnapshots.isEmpty }
    var hasRestorableSelection: Bool { selection.isNull && !undoSnapshots.isEmpty }
    private var restoredSelection: CGRect? {
        SelectionGeometry.restored(lastSelection, on: frames.map(\.frame))
    }
    var hasLastSelection: Bool { restoredSelection != nil }
    private var restoreKeyEnabled: Bool {
        isPresented && scrollCapture == nil &&
            lastSelectionKey.canRestoreSelection(imageKey: imageKey, textKey: textKey)
    }
    func matchesRestoreKey(_ event: NSEvent) -> Bool {
        restoreKeyEnabled && lastSelectionKey.matches(event)
    }
    var hasMosaicAnnotation: Bool { annotations.contains { $0.kind == .mosaic } }
    var scrollCaptureWarningText: String? {
        guard scrollCaptureWarningPending else { return nil }
        if hasMosaicAnnotation {
            return "已有马赛克等标注不会带入长截图，再按 L 或点「长截」确认进入"
        }
        return "已有 \(annotations.count) 处标注不会带入长截图，再按 L 或点「长截」确认进入"
    }

    var preSelectionHintText: String {
        if isPresented && frames.isEmpty { return "正在读取屏幕 · Esc 取消" }
        if hasRestorableSelection { return "单击选窗口 · 拖动框选 · ⌘Z 恢复上次选区" }
        if restoreKeyEnabled && hasLastSelection {
            let key = lastSelectionKey.displayString
            return hoverWindow.isNull
                ? "拖动框选 · \(key) 上次位置 · Esc 取消"
                : "单击选取窗口 · 拖动框选 · \(key) 上次位置"
        }
        return hoverWindow.isNull ? "拖动框选 · Esc 取消" : "单击选取窗口 · 拖动框选"
    }

    func selectionScale(for displayFrame: CGRect) -> CGFloat {
        if let frame = frames.first(where: { $0.frame == displayFrame }), frame.frame.width > 0 {
            return CGFloat(frame.image.width) / frame.frame.width
        }
        return NSScreen.screens.first(where: { $0.frame == displayFrame })?.backingScaleFactor ?? 2
    }

    func sizeBadgeText(for displayFrame: CGRect) -> String {
        let width = max(1, Int(round(selection.width)))
        let height = max(1, Int(round(selection.height)))
        let scale = selectionScale(for: displayFrame)
        let rounded = Int(round(scale))
        let scaleLabel = abs(scale - CGFloat(rounded)) < 0.05 ? "\(rounded)×" : String(format: "%.1f×", scale)
        return "\(width) × \(height) · \(scaleLabel)"
    }

    public var onCapture: ((CGImage, Bool) -> Void)?
    /// Called right after display frames are captured (or if capture fails),
    /// immediately before showing the overlay panels or surfacing an error.
    /// Lets the app dismiss its own open status menu once it is frozen into the
    /// captured frames instead of closing it before the grab.
    public var onGrabCompleted: (() -> Void)?
    /// The host invokes the completion on the main actor only after writing the file.
    public var onSaveWithCompletion: ((CGImage, @escaping @MainActor () -> Void) -> Void)?
    /// Legacy delivery-only callback. Without proof of a successful write, the
    /// previous selection stays intact. With neither callback we use NSSavePanel.
    public var onSave: ((CGImage) -> Void)?
    public var onError: ((Error) -> Void)?

    public convenience init() {
        self.init(prepareUI: true, defaults: .standard)
    }

    init(prepareUI: Bool, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.lastSelection = Self.storedLastSelection(defaults: defaults)
        guard prepareUI else { return }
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
                let allowTab = self.matchesRestoreKey(event)
                    || self.imageKey.matches(event)
                    || self.textKey.matches(event)
                guard (event.keyCode != 48 || allowTab), isOurPanel,
                      let canvas = event.window?.contentView as? CanvasView else { return false }
                canvas.keyDown(with: event)
                return true
            }
            return consumed ? nil : event
        }
    }

    /// Seeds frozen display frames and marks the overlay presented without touching
    /// live displays or panels — used by deterministic unit tests and offscreen renders.
    func seedForTesting(frames: [DisplayFrame], windowTargets: [CGRect] = [], selection: CGRect = .null) {
        self.frames = frames
        self.windowTargets = windowTargets
        self.selection = selection
        self.annotations.removeAll()
        self.pendingAnnotation = nil
        self.undoSnapshots.removeAll()
        self.scrollCaptureWarningPending = false
        self.gesture = nil
        self.hoverWindow = .null
        self.pointerLocation = nil
        self.tool = .selection
        self.isPresented = true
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
        pointerLocation = nil
        windowTargets = []
        annotations.removeAll()
        undoSnapshots.removeAll()
        scrollCaptureWarningPending = false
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
                let initialMouse = NSEvent.mouseLocation
                pointerLocation = initialMouse
                hoverWindow = WindowTargets.window(at: initialMouse, in: windowTargets) ?? .null
                Diagnostics.log("overlay: captured \(images.count) frame(s), \(windowTargets.count) window target(s)")
                for (panel, display) in zip(panels, images) {
                    guard let canvas = panel.contentView as? CanvasView else { continue }
                    canvas.displayFrame = display.frame
                    canvas.image = display.image
                    panel.setFrame(display.frame, display: false)
                    canvas.refresh()
                }
                onGrabCompleted?()
                present(images.count)
            } catch is CancellationError {
                Diagnostics.log("overlay: capture cancelled")
            } catch {
                Diagnostics.log("overlay: capture failed — \(error.localizedDescription)")
                if token == generation {
                    onGrabCompleted?()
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
    var sessionKeyBindings: [(action: SessionHotKeys.Action, keyCode: Int, modifiers: Int)] {
        guard isPresented else { return [] }
        var keys: [(action: SessionHotKeys.Action, keyCode: Int, modifiers: Int)] = [
            (.escape, 53, 0),
            (.save, 1, 256), // Command+S takes precedence over custom confirmation keys.
            (.confirmText, 36, 512), (.confirmText, 76, 512) // ⇧Return and ⇧Enter
        ]
        func append(_ action: SessionHotKeys.Action, _ key: ActionKey) {
            keys.append((action, key.keyCode, key.modifiers))
            if key.keyCode == 36 || key.keyCode == 76 {
                keys.append((action, key.keyCode == 36 ? 76 : 36, key.modifiers))
            }
        }
        append(.confirmText, textKey)
        append(.confirmImage, imageKey)
        if restoreKeyEnabled && hasLastSelection { append(.lastSelection, lastSelectionKey) }
        return keys
    }

    private func registerSessionKeys() {
        sessionKeys.onAction = { [weak self] action in
            guard let self else { return }
            if let scrollCapture {
                switch action {
                case .escape: scrollCapture.cancel()
                case .confirmImage, .confirmText: scrollCapture.finish()
                case .save: scrollCapture.save()
                case .lastSelection: break
                }
                return
            }
            switch action {
            case .escape: cancel()
            case .confirmImage: confirm(textOnly: false)
            case .confirmText: confirm(textOnly: true)
            case .save: save()
            case .lastSelection: handleLastSelectionKey()
            }
        }
        sessionKeys.start(keys: sessionKeyBindings)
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

    func refreshLoupe() {
        for panel in panels { (panel.contentView as? CanvasView)?.refreshLoupe() }
    }

    /// Tracks the window under the pointer while nothing is selected, so the
    /// overlay can show which window a click would capture.
    func hover(at point: CGPoint) {
        let pointerChanged = pointerLocation != point
        pointerLocation = point
        let target: CGRect
        if isPresented, !frames.isEmpty, gesture == nil, selection.isNull {
            target = WindowTargets.window(at: point, in: windowTargets) ?? .null
        } else {
            target = .null
        }
        if target != hoverWindow {
            hoverWindow = target
            refresh()
        } else if pointerChanged {
            refreshLoupe()
        }
    }

    func begin(at point: CGPoint) {
        guard isPresented, !frames.isEmpty else { return }
        pointerLocation = point
        scrollCaptureWarningPending = false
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
            if !selection.isNull {
                pushUndoSnapshot()
            }
            annotations.removeAll()
            selection = .null
            // A press outside an existing selection may become a click on a
            // window; light it up for the duration of the press.
            hoverWindow = WindowTargets.window(at: point, in: windowTargets) ?? .null
            gesture = .create(point)
        }
        refresh()
    }

    private func pushUndoSnapshot(retainingAnnotations: Bool = false) {
        undoSnapshots.append(SelectionSnapshot(selection: selection, annotations: annotations,
                                               retainedAnnotationCount: retainingAnnotations ? annotations.count : 0))
        if undoSnapshots.count > Self.maxUndoSnapshots {
            undoSnapshots.removeFirst(undoSnapshots.count - Self.maxUndoSnapshots)
        }
    }

    func drag(to point: CGPoint) {
        guard let gesture else { return }
        pointerLocation = point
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

    private func finishGesture() {
        if let pendingAnnotation, pendingAnnotation.rect.width >= 1, pendingAnnotation.rect.height >= 1 {
            annotations.append(pendingAnnotation)
        }
        pendingAnnotation = nil
        gesture = nil
    }

    func end(at point: CGPoint) {
        guard gesture != nil else { return }
        pointerLocation = point
        var clickStart: CGPoint?
        if case .create(let start) = gesture { clickStart = start }
        drag(to: point)
        finishGesture()
        // A press and release with no drag selects the whole window under it,
        // like the system's window capture. The selection then behaves exactly
        // like a dragged one: annotate, copy, OCR or scroll capture.
        if let clickStart, selection.isNull,
           let window = WindowTargets.window(at: clickStart, in: windowTargets) {
            selection = window
            windowClickPulseID += 1
            Diagnostics.log("overlay: click selected window \(window)")
        }
        if selection.width < 1 || selection.height < 1 { selection = .null }
        hoverWindow = .null
        refresh()
        if selection.isNull { hover(at: point) }
    }

    func nudge(dx: CGFloat, dy: CGFloat, fast: Bool) {
        guard !selection.isNull else { return }
        scrollCaptureWarningPending = false
        let step: CGFloat = fast ? 10 : 1
        selection = SelectionGeometry.moved(selection, by: CGSize(width: dx * step, height: dy * step), within: desktop)
        refresh()
    }

    func undo() {
        scrollCaptureWarningPending = false
        if annotations.count > (undoSnapshots.last?.retainedAnnotationCount ?? 0) {
            annotations.removeLast()
        } else if let snapshot = undoSnapshots.popLast() {
            selection = snapshot.selection
            annotations = snapshot.annotations
            hoverWindow = .null
        }
        refresh()
    }

    @discardableResult
    func handleLastSelectionKey() -> Bool {
        guard restoreKeyEnabled else { return false }
        // Only an explicitly recorded bare R shares the rectangle tool.
        if !selection.isNull, lastSelectionKey == .rectangleKey {
            tool = .rectangle
            refresh()
            return false
        }
        return restoreLastSelection()
    }

    @discardableResult
    func restoreLastSelection() -> Bool {
        guard isPresented, scrollCapture == nil, let restored = restoredSelection else { return false }
        // Finish an in-flight stroke before the snapshot. A subsequent drag or
        // mouse-up must not move the restored frame or discard the redaction.
        finishGesture()
        if !selection.isNull, selection != restored {
            pushUndoSnapshot(retainingAnnotations: true)
        }
        // Marks are in desktop coordinates. Only the crop changes.
        scrollCaptureWarningPending = false
        hoverWindow = .null
        selection = restored
        refresh()
        return true
    }

    /// Hands the current selection to a manual scroll-capture session.
    ///
    /// If the user has already drawn annotations (such as mosaic redactions),
    /// the first press arms an explicit warning instead of silently dropping
    /// them; a second press enters scroll capture intentionally.
    @discardableResult
    func beginScrollCapture() -> Bool {
        guard isPresented, !frames.isEmpty, gesture == nil, scrollCapture == nil,
              !selection.isNull, selection.width >= 40, selection.height >= 40 else { return false }
        guard let display = frames.first(where: { $0.frame.contains(selection) }) else {
            onError?(CaptureError.scrollNeedsSingleDisplay)
            return false
        }
        if !annotations.isEmpty && !scrollCaptureWarningPending {
            scrollCaptureWarningPending = true
            refresh()
            return false
        }
        scrollCaptureWarningPending = false
        let scrollSelection = selection
        let session: ScrollCaptureController?
        if let starter = scrollSessionStarter {
            session = starter(selection, display.frame)
        } else {
            session = ScrollCaptureController(selection: selection, displayFrame: display.frame)
        }
        if let session {
            session.onFinish = { [weak self] image in
                guard let self else { return }
                scrollCapture = nil
                saveLastSelection(scrollSelection, from: generation)
                cancel()
                onCapture?(image, false)
            }
            session.onSave = { [weak self] image in
                guard let self else { return }
                scrollCapture = nil
                deliverSavedImage(image, selection: scrollSelection)
            }
            session.onCancel = { [weak self] in
                guard let self else { return }
                scrollCapture = nil
                cancel()
            }
            scrollCapture = session
            if !panels.isEmpty { registerSessionKeys() }
        }
        // The session grabs its own frames; the frozen full-display frames are
        // tens of megabytes per Retina screen and nothing reads them again.
        for panel in panels {
            panel.orderOut(nil)
            (panel.contentView as? CanvasView)?.image = nil
        }
        frames.removeAll()
        pointerLocation = nil
        // Injected sessions are driven by tests without screen capture or UI.
        if scrollSessionStarter == nil { session?.start() }
        return true
    }

    func confirm(textOnly: Bool) {
        guard isPresented, !frames.isEmpty, gesture == nil else { return }
        // Before the first click, the highlighted window is the only visible target.
        let target = selection.isNull ? hoverWindow : selection
        guard !target.isNull else { return }
        scrollCaptureWarningPending = false
        do {
            let image = try AnnotationRenderer.render(frames: frames, selection: target, annotations: annotations)
            saveLastSelection(target, from: generation)
            cancel()
            onCapture?(image, textOnly)
        } catch {
            onError?(error)
        }
    }

    func save() {
        guard isPresented, !frames.isEmpty, gesture == nil, !selection.isNull else { return }
        scrollCaptureWarningPending = false
        do {
            let image = try AnnotationRenderer.render(frames: frames, selection: selection, annotations: annotations)
            deliverSavedImage(image, selection: selection)
        } catch {
            onError?(error)
        }
    }

    private func deliverSavedImage(_ image: CGImage, selection rect: CGRect) {
        let session = generation
        cancel()
        let didSave: @MainActor () -> Void = { [weak self] in
            self?.saveLastSelection(rect, from: session)
        }
        if let onSaveWithCompletion {
            onSaveWithCompletion(image, didSave)
        } else if let onSave {
            onSave(image)
        } else {
            Self.presentDefaultSavePanel(for: image, onError: onError, didSave: didSave)
        }
    }

    private static func presentDefaultSavePanel(for image: CGImage, onError: ((Error) -> Void)?,
                                               didSave: @escaping @MainActor () -> Void) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "SuperTools-\(formatter.string(from: Date())).png"
        panel.level = .floating
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let rep = NSBitmapImageRep(cgImage: image)
            guard let data = rep.representation(using: .png, properties: [:]) else {
                onError?(CaptureError.allocationFailed)
                return
            }
            do {
                try data.write(to: url, options: .atomic)
                didSave()
            } catch {
                onError?(error)
            }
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
        undoSnapshots.removeAll()
        scrollCaptureWarningPending = false
        pendingAnnotation = nil
        gesture = nil
        selection = .null
        hoverWindow = .null
        pointerLocation = nil
        windowTargets = []
        // Back to a menu bar app once the capture finishes so no Dock icon or
        // app-switcher entry lingers after the overlay closes.
        if let app = NSApp, app.activationPolicy() != .accessory {
            app.setActivationPolicy(.accessory)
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
