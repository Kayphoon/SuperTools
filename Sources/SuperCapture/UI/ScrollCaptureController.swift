import AppKit
import QuartzCore

private final class ScrollPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Pure layout calculator for the scroll-capture side dock panel.
/// Prefers right of selection, falls back to left, then below/above, then inside-right.
enum ScrollPanelLayout {
    enum DockSide: Equatable {
        case right
        case left
        case below
        case above
        case insideRight
    }

    struct Result: Equatable {
        let side: DockSide
        let frame: CGRect
    }

    static func place(selection: CGRect,
                      in displayFrame: CGRect,
                      panelSize: CGSize,
                      margin: CGFloat = 8,
                      gap: CGFloat = 12) -> Result {
        let clampedSideY = clampY(topAlignedTo: selection.maxY, height: panelSize.height,
                                  in: displayFrame, margin: margin)

        if selection.maxX + gap + panelSize.width <= displayFrame.maxX - margin {
            return Result(
                side: .right,
                frame: CGRect(x: selection.maxX + gap, y: clampedSideY,
                              width: panelSize.width, height: panelSize.height)
            )
        }
        if selection.minX - gap - panelSize.width >= displayFrame.minX + margin {
            return Result(
                side: .left,
                frame: CGRect(x: selection.minX - gap - panelSize.width, y: clampedSideY,
                              width: panelSize.width, height: panelSize.height)
            )
        }

        let centeredX = clampX(centeredAt: selection.midX, width: panelSize.width,
                               in: displayFrame, margin: margin)
        if selection.minY - gap - panelSize.height >= displayFrame.minY + margin {
            return Result(
                side: .below,
                frame: CGRect(x: centeredX, y: selection.minY - gap - panelSize.height,
                              width: panelSize.width, height: panelSize.height)
            )
        }
        if selection.maxY + gap + panelSize.height <= displayFrame.maxY - margin {
            return Result(
                side: .above,
                frame: CGRect(x: centeredX, y: selection.maxY + gap,
                              width: panelSize.width, height: panelSize.height)
            )
        }

        let insideX = max(displayFrame.minX + margin, displayFrame.maxX - panelSize.width - margin)
        return Result(
            side: .insideRight,
            frame: CGRect(x: insideX, y: clampedSideY,
                          width: panelSize.width, height: panelSize.height)
        )
    }

    private static func clampX(centeredAt centerX: CGFloat, width: CGFloat,
                               in bounds: CGRect, margin: CGFloat) -> CGFloat {
        let minX = bounds.minX + margin
        let maxX = max(minX, bounds.maxX - width - margin)
        return min(max(centerX - width / 2, minX), maxX)
    }

    private static func clampY(topAlignedTo topY: CGFloat, height: CGFloat,
                               in bounds: CGRect, margin: CGFloat) -> CGFloat {
        let minY = bounds.minY + margin
        let maxY = max(minY, bounds.maxY - height - margin)
        return min(max(topY - height, minY), maxY)
    }
}

/// Selection frame with quiet edge-only feedback:
/// - interior stays 100% clear (no full-region green wash),
/// - each stitched frame sweeps a 2 px emerald glow along the entering edge (220 ms fade),
/// - mismatch or safe-pause holds a steady amber border until resolved.
@MainActor
private final class BorderView: NSView {
    enum EnteringEdge { case bottom, top }

    private var glowAlpha: CGFloat = 0
    private var glowEdge: EnteringEdge = .bottom
    private var glowStartedAt: Date?
    private var isWarning = false
    private var feedbackTimer: Timer?
    private static let glowDuration: TimeInterval = 0.22

    func flashCaptured(edge: EnteringEdge) {
        glowEdge = edge
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            glowAlpha = 0
            needsDisplay = true
            return
        }
        glowAlpha = 1.0
        glowStartedAt = Date()
        needsDisplay = true
        runFeedbackTimer()
    }

    func setWarning(_ active: Bool) {
        guard isWarning != active else { return }
        isWarning = active
        needsDisplay = true
    }

    func stopTimer() {
        feedbackTimer?.invalidate()
        feedbackTimer = nil
    }

    private func runFeedbackTimer() {
        guard feedbackTimer == nil else { return }
        feedbackTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let start = self.glowStartedAt else {
                    self.glowAlpha = 0
                    self.stopTimer()
                    self.needsDisplay = true
                    return
                }
                let elapsed = Date().timeIntervalSince(start)
                let progress = min(1, max(0, elapsed / Self.glowDuration))
                self.glowAlpha = CGFloat(1 - progress)
                self.needsDisplay = true
                if progress >= 1 {
                    self.glowAlpha = 0
                    self.glowStartedAt = nil
                    self.stopTimer()
                }
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let frameRect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let outer = NSBezierPath(rect: frameRect)
        NSColor.black.withAlphaComponent(0.55).setStroke()
        outer.lineWidth = 3
        outer.stroke()

        let strokeColor = isWarning ? CapturePalette.amber : CapturePalette.parchmentBright
        let inner = NSBezierPath(rect: frameRect)
        strokeColor.setStroke()
        inner.lineWidth = 1.5
        inner.stroke()

        // Subtle 10 pt corner viewfinder accents matching the capture overlay language.
        let arm = min(10, min(frameRect.width, frameRect.height) * 0.3)
        let corners = NSBezierPath()
        corners.lineWidth = 2.5
        corners.lineCapStyle = .square
        // Top-left
        corners.move(to: NSPoint(x: frameRect.minX, y: frameRect.maxY - arm))
        corners.line(to: NSPoint(x: frameRect.minX, y: frameRect.maxY))
        corners.line(to: NSPoint(x: frameRect.minX + arm, y: frameRect.maxY))
        // Top-right
        corners.move(to: NSPoint(x: frameRect.maxX - arm, y: frameRect.maxY))
        corners.line(to: NSPoint(x: frameRect.maxX, y: frameRect.maxY))
        corners.line(to: NSPoint(x: frameRect.maxX, y: frameRect.maxY - arm))
        // Bottom-left
        corners.move(to: NSPoint(x: frameRect.minX, y: frameRect.minY + arm))
        corners.line(to: NSPoint(x: frameRect.minX, y: frameRect.minY))
        corners.line(to: NSPoint(x: frameRect.minX + arm, y: frameRect.minY))
        // Bottom-right
        corners.move(to: NSPoint(x: frameRect.maxX - arm, y: frameRect.minY))
        corners.line(to: NSPoint(x: frameRect.maxX, y: frameRect.minY))
        corners.line(to: NSPoint(x: frameRect.maxX, y: frameRect.minY + arm))
        strokeColor.setStroke()
        corners.stroke()

        // 2 px emerald edge glow strictly along the entering edge (never fills interior).
        if glowAlpha > 0.01 {
            let glowHeight: CGFloat = 2
            let glowY = glowEdge == .bottom ? frameRect.minY : frameRect.maxY - glowHeight
            let glowRect = NSRect(x: frameRect.minX + 1, y: glowY,
                                  width: max(0, frameRect.width - 2), height: glowHeight)
            let edgeColor = CapturePalette.emerald.withAlphaComponent(glowAlpha)
            if let gradient = NSGradient(colorsAndLocations:
                (edgeColor.withAlphaComponent(0), 0.0),
                (edgeColor, 0.22),
                (edgeColor, 0.78),
                (edgeColor.withAlphaComponent(0), 1.0)
            ) {
                gradient.draw(in: glowRect, angle: 0)
            }
        }
    }
}

/// Thin 4 pt rounded progress bar comparing captured pixel height to the 16,384 px history budget.
@MainActor
private final class HeightBudgetBarView: NSView {
    private let fillLayer = CALayer()
    private var ratio: CGFloat = 0
    private var fillColor: NSColor = CapturePalette.emerald

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 2
        layer?.masksToBounds = true
        layer?.backgroundColor = CapturePalette.hairline.cgColor
        fillLayer.cornerRadius = 2
        fillLayer.backgroundColor = CapturePalette.emerald.cgColor
        layer?.addSublayer(fillLayer)
        heightAnchor.constraint(equalToConstant: 4).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    func update(heightPx: Int, budgetPx: Int) {
        let raw = budgetPx > 0 ? CGFloat(heightPx) / CGFloat(budgetPx) : 0
        ratio = min(max(raw, 0), 1)
        if raw > 1.0 {
            fillColor = CapturePalette.terracotta
        } else if raw >= 0.8 {
            fillColor = CapturePalette.amber
        } else {
            fillColor = CapturePalette.emerald
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.setDisableActions(true)
        } else {
            CATransaction.setAnimationDuration(0.16)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1))
        }
        fillLayer.frame = CGRect(x: 0, y: 0, width: bounds.width * ratio, height: bounds.height)
        fillLayer.backgroundColor = fillColor.cgColor
        CATransaction.commit()
    }
}

/// 1:1 native-scale loupe centered on the latest stitched seam row, with a thin
/// dashed emerald marker showing the exact pixel join so users verify zero repeats or gaps.
@MainActor
private final class SeamLoupeView: NSView {
    private var snapshot: ScrollCaptureController.SeamLoupeSnapshot?
    private let badgeLabel = NSTextField(labelWithString: "1:1 最新接缝")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.backgroundColor = CapturePalette.charcoalDeep.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = CapturePalette.parchment.withAlphaComponent(0.20).cgColor

        badgeLabel.font = CapturePalette.mono(11, weight: .medium)
        badgeLabel.textColor = CapturePalette.parchmentBright
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.backgroundColor = CapturePalette.charcoalDeep.withAlphaComponent(0.84).cgColor
        badgeLabel.layer?.cornerRadius = 4
        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badgeLabel)
        NSLayoutConstraint.activate([
            badgeLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            badgeLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func update(snapshot: ScrollCaptureController.SeamLoupeSnapshot?, hasStitched: Bool) {
        self.snapshot = snapshot
        badgeLabel.stringValue = hasStitched ? " 1:1 最新接缝 " : " 等待滚动拼接 "
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let snapshot, let context = NSGraphicsContext.current?.cgContext else {
            let prompt = "滚动页面查看 1:1 接缝"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: CapturePalette.mono(11, weight: .regular),
                .foregroundColor: CapturePalette.parchmentMuted
            ]
            let size = (prompt as NSString).size(withAttributes: attrs)
            let origin = NSPoint(x: (bounds.width - size.width) / 2,
                                 y: (bounds.height - size.height) / 2 - 4)
            (prompt as NSString).draw(at: origin, withAttributes: attrs)
            return
        }

        let scale = max(1, snapshot.backingScale)
        let drawWidth = CGFloat(snapshot.image.width) / scale
        let drawHeight = CGFloat(snapshot.image.height) / scale
        let drawY = (bounds.height - drawHeight) / 2
        let drawRect = CGRect(x: 0, y: drawY, width: drawWidth, height: drawHeight)

        context.saveGState()
        context.interpolationQuality = .none
        context.draw(snapshot.image, in: drawRect)
        context.restoreGState()

        if let seamRatio = snapshot.seamRatioFromTop {
            // Convert top-down pixel ratio inside the crop to AppKit bottom-up y.
            let lineY = drawRect.maxY - seamRatio * drawRect.height
            let clampedY = min(max(lineY, 2), bounds.height - 2)
            let line = NSBezierPath()
            line.move(to: NSPoint(x: 0, y: clampedY))
            line.line(to: NSPoint(x: bounds.width, y: clampedY))
            line.lineWidth = 1
            let pattern: [CGFloat] = [4, 3]
            line.setLineDash(pattern, count: 2, phase: 0)
            CapturePalette.emerald.setStroke()
            line.stroke()
        }
    }
}

/// Manual scroll-capture session for one fixed region.
///
/// Flow: the overlay hands over a confirmed selection, this controller hides
/// the full-screen dim panels (so the user can scroll the real window with
/// the wheel — the border panel ignores mouse events entirely), photographs
/// the region ten times a second, detects each scroll delta with
/// `ScrollStitcher`, and composites the color frames into one tall image.
///
/// Safety guarantees:
/// - consecutive capture failures pause safely once a canvas exists instead
///   of discarding the stitched image,
/// - each stitched segment is undoable via "撤回上段" / `⌘Z`,
/// - a 1:1 latest-seam loupe lets the user inspect every join without
///   squashing the preview.
@MainActor
final class ScrollCaptureController {
    enum SessionStatus: Equatable {
        case capturing
        case mismatch(direction: Int)
        case paused
    }

    enum StitchEdge: Equatable, Sendable {
        case bottom
        case top
    }

    struct SeamLoupeSnapshot: @unchecked Sendable {
        let image: CGImage
        let seamRatioFromTop: CGFloat?
        let backingScale: CGFloat
    }

    struct StitchState: @unchecked Sendable {
        var canvasImage: CGImage?
        var canvasTop = 0        // placement-space top of the current canvas
        var lastFrameTop = 0     // placement-space top of the last matched frame
        var lastGray: GrayFrame?
        var frameWidth = 0
        var frameHeight = 0
        var direction = 0        // +1 capturing downward, -1 upward, 0 unknown
        var stitchedFrames = 0   // frames matched onto the first one
        var lastSeamY: Int?      // top-left pixel row in `canvasImage` of the latest join
        var lastEdge: StitchEdge = .bottom
        var lastLoupe: SeamLoupeSnapshot?
    }

    enum StitchOutcome: @unchecked Sendable {
        case unchanged
        case noMatch(String)
        case updated(StitchState, thumbnail: CGImage?, log: String)
        /// The canvas hit its size budget; finish with what is there.
        case full(StitchState)
    }

    var onFinish: ((CGImage) -> Void)?
    var onSave: ((CGImage) -> Void)?
    var onCancel: (() -> Void)?

    static let historyHeightBudget = 16_384
    static let failurePauseThreshold = 25
    private static let maxSegmentHistory = 6
    private static let panelWidth: CGFloat = 248
    private static let contentWidth: CGFloat = 224
    private static let loupeHeight: CGFloat = 92

    private nonisolated static let maxPixelCount = 64_000_000   // same budget as AnnotationRenderer
    private nonisolated static let maxHeight = 24_000

    private let selection: CGRect
    private let displayFrame: CGRect
    private let grabber = ScreenGrabber()

    private var borderPanel: ScrollPanel?
    private var borderView: BorderView?
    private var controlPanel: ScrollPanel?
    private var controlSurface: CaptureSurfaceView?
    private var statusDot: NSView?
    private var titleLabel: NSTextField?
    private var heightLabel: NSTextField?
    private var budgetLabel: NSTextField?
    private var budgetBar: HeightBudgetBarView?
    private var loupeView: SeamLoupeView?
    private var overviewView: NSImageView?
    private var overviewHeightConstraint: NSLayoutConstraint?
    private var hintLabel: NSTextField?
    private var undoButton: CaptureActionButton?
    private var cancelButton: CaptureActionButton?
    private var primaryButton: CaptureActionButton?

    private var keyMonitor: Any?
    private var timer: Timer?
    private var tickInFlight = false
    private(set) var consecutiveFailures = 0
    private(set) var closed = false
    private(set) var status: SessionStatus = .capturing
    private(set) var segmentHistory: [StitchState] = []

    // Compositing state, all in top-left-origin pixel coordinates of the region.
    // It is only ever replaced on the main actor, with a value the background
    // stitch step derived from the previous one (`tickInFlight` keeps those
    // steps strictly sequential).
    private(set) var state = StitchState()
    var canvasImage: CGImage? { state.canvasImage }
    var canUndoSegment: Bool { !segmentHistory.isEmpty }
    var primaryActionTitle: String { status == .paused ? "保留已截" : "完成" }

    private var displayScale: CGFloat {
        NSScreen.screens.first(where: { $0.frame == displayFrame })?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
    }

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
        borderView?.stopTimer()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        borderPanel?.orderOut(nil)
        controlPanel?.orderOut(nil)
        borderPanel = nil
        controlPanel = nil
        borderView = nil
        controlSurface = nil
        statusDot = nil
        titleLabel = nil
        heightLabel = nil
        budgetLabel = nil
        budgetBar = nil
        loupeView = nil
        overviewView = nil
        overviewHeightConstraint = nil
        hintLabel = nil
        undoButton = nil
        cancelButton = nil
        primaryButton = nil
    }

    func finish() {
        guard !closed else { return }
        let image = canvasImage
        Diagnostics.log("scroll: finish canvasHeight=\(image?.height ?? -1) status=\(status)")
        invalidate()
        if let image { onFinish?(image) } else { onCancel?() }
    }

    func save() {
        guard !closed else { return }
        let image = canvasImage
        Diagnostics.log("scroll: save canvasHeight=\(image?.height ?? -1) status=\(status)")
        invalidate()
        if let image {
            if let onSave {
                onSave(image)
            } else {
                onFinish?(image)
            }
        } else {
            onCancel?()
        }
    }

    func cancel() {
        guard !closed else { return }
        Diagnostics.log("scroll: cancel canvasHeight=\(canvasImage?.height ?? -1)")
        invalidate()
        onCancel?()
    }

    /// Reverts the stitched canvas by one segment (for accidental overshoot or glitch).
    @discardableResult
    func undoLastSegment() -> Bool {
        guard !closed, let previous = segmentHistory.popLast() else { return false }
        state = previous
        if case .mismatch = status {
            status = .capturing
        }
        borderView?.setWarning(status == .paused)
        let thumbnail = state.canvasImage.flatMap { Self.thumbnail(from: $0) }
        let scale = displayScale
        let loupe = state.canvasImage.flatMap {
            Self.seamLoupe(from: $0, seamY: state.lastSeamY,
                           targetWidthPx: Int(Self.contentWidth * scale),
                           targetHeightPx: Int(Self.loupeHeight * scale),
                           backingScale: scale)
        }
        refreshPanelChrome(thumbnail: thumbnail, loupe: loupe)
        return true
    }

    /// Records a capture error tick. Once failures reach `failurePauseThreshold`:
    /// - if a stitched canvas already exists, enters `.paused` safely without losing it;
    /// - if nothing has been captured yet, cancels cleanly.
    func recordCaptureFailure() {
        guard !closed, status != .paused else { return }
        consecutiveFailures += 1
        guard consecutiveFailures >= Self.failurePauseThreshold else { return }
        if let canvasImage {
            Diagnostics.log("scroll: capture failed \(consecutiveFailures) times in a row, pausing safely with \(canvasImage.height) px canvas")
            timer?.invalidate()
            timer = nil
            status = .paused
            borderView?.setWarning(true)
            refreshPanelChrome(thumbnail: nil, loupe: nil)
        } else {
            Diagnostics.log("scroll: capture failed \(consecutiveFailures) times in a row before first frame, cancelling")
            cancel()
        }
    }

    // MARK: - Panels

    /// Builds the side-docked warm-charcoal control surface (also callable directly for offscreen inspection).
    func buildControlSurfaceView() -> CaptureSurfaceView {
        let surface = CaptureSurfaceView(cornerRadius: 14, withinWindowBlending: false)
        controlSurface = surface

        // Row 1: status dot + title + Mono pixel height readout
        let dot = NSView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = CapturePalette.emerald.cgColor
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7)
        ])
        statusDot = dot

        let title = NSTextField(labelWithString: "长截中")
        title.font = CapturePalette.mono(12, weight: .semibold)
        title.textColor = CapturePalette.parchmentBright
        titleLabel = title

        let height = NSTextField(labelWithString: "0 px")
        height.font = CapturePalette.mono(12, weight: .medium)
        height.textColor = CapturePalette.parchment
        height.alignment = .right
        heightLabel = height

        let leftStatus = NSStackView(views: [dot, title])
        leftStatus.orientation = .horizontal
        leftStatus.alignment = .centerY
        leftStatus.spacing = 6

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [leftStatus, headerSpacer, height])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6

        // Row 2: 16,384 px history budget readout + progress bar
        let budget = NSTextField(labelWithString: "历史预算 0 / 16,384 px")
        budget.font = CapturePalette.mono(11, weight: .regular)
        budget.textColor = CapturePalette.parchmentSecondary
        budgetLabel = budget

        let bar = HeightBudgetBarView()
        budgetBar = bar

        let budgetGroup = NSStackView(views: [budget, bar])
        budgetGroup.orientation = .vertical
        budgetGroup.alignment = .leading
        budgetGroup.spacing = 4
        bar.widthAnchor.constraint(equalTo: budgetGroup.widthAnchor).isActive = true

        // Row 3: 1:1 latest seam loupe
        let loupe = SeamLoupeView()
        loupe.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        loupe.heightAnchor.constraint(equalToConstant: Self.loupeHeight).isActive = true
        loupeView = loupe

        // Row 4: compact overview strip
        let overview = NSImageView()
        overview.imageScaling = .scaleProportionallyUpOrDown
        overview.wantsLayer = true
        overview.layer?.backgroundColor = CapturePalette.charcoalDeep.cgColor
        overview.layer?.cornerRadius = 7
        overview.layer?.borderWidth = 1
        overview.layer?.borderColor = CapturePalette.hairline.cgColor
        overview.translatesAutoresizingMaskIntoConstraints = false
        let overviewHeight = overview.heightAnchor.constraint(equalToConstant: 44)
        overviewHeightConstraint = overviewHeight
        overview.widthAnchor.constraint(equalToConstant: Self.contentWidth).isActive = true
        overviewHeight.isActive = true
        overviewView = overview

        // Row 5: concise status hint
        let hint = NSTextField(wrappingLabelWithString: "慢速滚动页面自动拼接 · 回车完成")
        hint.font = CapturePalette.mono(11, weight: .regular)
        hint.textColor = CapturePalette.parchmentSecondary
        hint.maximumNumberOfLines = 2
        hint.preferredMaxLayoutWidth = Self.contentWidth
        hintLabel = hint

        // Row 6: pure SF Symbol + concise verb buttons
        let undoBtn = CaptureActionButton(title: "撤回上段", symbolName: "arrow.uturn.backward",
                                          fontSize: 11, horizontalPadding: 8, verticalPadding: 4,
                                          target: self, action: #selector(undoSegmentAction))
        undoBtn.toolTip = "撤回最近一段拼接 (⌘Z)"
        undoBtn.isEnabled = false
        undoButton = undoBtn

        let cancelBtn = CaptureActionButton(title: "取消", symbolName: "xmark",
                                            fontSize: 11, horizontalPadding: 8, verticalPadding: 4,
                                            target: self, action: #selector(cancelAction))
        cancelBtn.toolTip = "放弃长截图 (Esc)"
        cancelButton = cancelBtn

        let primaryBtn = CaptureActionButton(title: "完成", symbolName: "checkmark",
                                             fontSize: 12, horizontalPadding: 10, verticalPadding: 5,
                                             role: .primary, target: self, action: #selector(finishAction))
        primaryBtn.toolTip = "完成并复制长截图 (回车)"
        primaryButton = primaryBtn

        let secondaryRow = NSStackView(views: [undoBtn, cancelBtn])
        secondaryRow.orientation = .horizontal
        secondaryRow.distribution = .fillEqually
        secondaryRow.spacing = 6

        let actionStack = NSStackView(views: [secondaryRow, primaryBtn])
        actionStack.orientation = .vertical
        actionStack.alignment = .leading
        actionStack.spacing = 6
        secondaryRow.widthAnchor.constraint(equalTo: actionStack.widthAnchor).isActive = true
        primaryBtn.widthAnchor.constraint(equalTo: actionStack.widthAnchor).isActive = true

        let rootStack = NSStackView(views: [headerRow, budgetGroup, loupe, overview, hint, actionStack])
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        rootStack.translatesAutoresizingMaskIntoConstraints = false

        surface.contentContainer.addSubview(rootStack)
        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: surface.contentContainer.topAnchor),
            rootStack.leadingAnchor.constraint(equalTo: surface.contentContainer.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: surface.contentContainer.trailingAnchor),
            rootStack.bottomAnchor.constraint(equalTo: surface.contentContainer.bottomAnchor),
            headerRow.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            budgetGroup.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            hint.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            actionStack.widthAnchor.constraint(equalToConstant: Self.contentWidth)
        ])
        surface.syncScale(displayScale)
        return surface
    }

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
        // panel, and its border would be photographed into the frames.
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

        let surface = buildControlSurfaceView()
        surface.layoutSubtreeIfNeeded()
        let size = CGSize(width: Self.panelWidth, height: ceil(surface.fittingSize.height))
        let placed = ScrollPanelLayout.place(selection: selection, in: displayFrame, panelSize: size)

        let control = ScrollPanel(contentRect: placed.frame,
                                  styleMask: [.borderless, .nonactivatingPanel],
                                  backing: .buffered, defer: false)
        control.isOpaque = false
        control.backgroundColor = .clear
        control.hasShadow = false
        control.hidesOnDeactivate = false
        // Must stay at `.screenSaver` after `isFloatingPanel = true` so ScreenGrabber excludes it.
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
                let command = event.modifierFlags.contains(.command)
                if command, event.charactersIgnoringModifiers?.lowercased() == "z" {
                    self.undoLastSegment()
                    return true
                }
                if command, event.charactersIgnoringModifiers?.lowercased() == "s" {
                    self.save()
                    return true
                }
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
    @objc private func undoSegmentAction() { undoLastSegment() }

    private func layoutControlPanel() {
        guard let controlPanel, let controlSurface else { return }
        controlSurface.layoutSubtreeIfNeeded()
        let size = CGSize(width: Self.panelWidth, height: ceil(controlSurface.fittingSize.height))
        let placed = ScrollPanelLayout.place(selection: selection, in: displayFrame, panelSize: size)
        controlPanel.setFrame(placed.frame, display: true)
    }

    // MARK: - Capture loop

    private func tick() {
        guard !closed, status != .paused, !tickInFlight else { return }
        tickInFlight = true
        let scale = displayScale
        let loupeWidthPx = Int(Self.contentWidth * scale)
        let loupeHeightPx = Int(Self.loupeHeight * scale)
        Task { [weak self] in
            guard let self else { return }
            defer { tickInFlight = false }
            do {
                // Both session panels (border and controls) must be excluded
                // before the grabber may reuse its content filter.
                let frame = try await grabber.captureRegion(selection, displayFrame: displayFrame,
                                                           minimumExcludedWindows: 2)
                guard !closed, status != .paused else { return }
                consecutiveFailures = 0
                guard frame.width >= 8, frame.height >= 8 else { return }
                let previous = state
                let outcome = await Task.detached(priority: .userInitiated) {
                    Self.stitch(previous, frame: frame,
                                loupeWidthPx: loupeWidthPx,
                                loupeHeightPx: loupeHeightPx,
                                backingScale: scale)
                }.value
                guard !closed, status != .paused else { return }
                apply(outcome)
            } catch {
                recordCaptureFailure()
            }
        }
    }

    func apply(_ outcome: StitchOutcome) {
        switch outcome {
        case .unchanged:
            break
        case .noMatch(let message):
            Diagnostics.log(message)
            status = .mismatch(direction: state.direction)
            borderView?.setWarning(true)
            refreshPanelChrome(thumbnail: nil, loupe: nil)
        case .updated(let next, let thumbnail, let message):
            if state.canvasImage != nil, next.stitchedFrames > state.stitchedFrames {
                segmentHistory.append(state)
                if segmentHistory.count > Self.maxSegmentHistory {
                    segmentHistory.removeFirst(segmentHistory.count - Self.maxSegmentHistory)
                }
            }
            state = next
            status = .capturing
            Diagnostics.log(message)
            borderView?.setWarning(false)
            if next.stitchedFrames > 0 {
                borderView?.flashCaptured(edge: next.lastEdge == .top ? .top : .bottom)
            }
            refreshPanelChrome(thumbnail: thumbnail, loupe: next.lastLoupe)
        case .full(let next):
            state = next
            finish()
        }
    }

    /// Pure step: previous state plus one region frame in, next state out.
    /// Touches nothing but its arguments, so it runs off the main actor.
    nonisolated static func stitch(_ previous: StitchState,
                                   frame: CGImage,
                                   loupeWidthPx: Int = 448,
                                   loupeHeightPx: Int = 184,
                                   backingScale: CGFloat = 2) -> StitchOutcome {
        guard let gray = grayFrame(from: frame) else { return .unchanged }
        var state = previous
        guard let lastGray = state.lastGray else {
            state.canvasImage = frame
            state.frameWidth = frame.width
            state.frameHeight = frame.height
            state.canvasTop = 0
            state.lastFrameTop = 0
            state.lastGray = gray
            state.lastSeamY = nil
            state.lastEdge = .bottom
            state.lastLoupe = seamLoupe(from: frame, seamY: nil,
                                        targetWidthPx: loupeWidthPx,
                                        targetHeightPx: loupeHeightPx,
                                        backingScale: backingScale)
            return .updated(state,
                            thumbnail: thumbnail(from: frame),
                            log: "scroll: first frame \(frame.width)x\(frame.height)")
        }
        let frameWidth = state.frameWidth, frameHeight = state.frameHeight
        guard frame.width == frameWidth, frame.height == frameHeight else { return .unchanged }
        let stillness = ScrollStitcher.meanAbsoluteDifference(lastGray, gray)
        if stillness < 1.2 { return .unchanged }
        let match = ScrollStitcher.match(previous: lastGray, current: gray)
        guard let dy = match.dy else {
            if state.stitchedFrames == 0 {
                // Nothing has been stitched onto the first frame yet, so throw the bad
                // one out (taken while the overlay was still fading, or a page settling).
                state.canvasImage = frame
                state.canvasTop = 0
                state.lastFrameTop = 0
                state.lastGray = gray
                state.lastSeamY = nil
                state.lastLoupe = seamLoupe(from: frame, seamY: nil,
                                            targetWidthPx: loupeWidthPx,
                                            targetHeightPx: loupeHeightPx,
                                            backingScale: backingScale)
                return .updated(state,
                                thumbnail: thumbnail(from: frame),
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
        let newHeight = plan.canvasHeight
        let keptTop = state.canvasTop + plan.keptCanvasTop - plan.canvasTop
        context.draw(kept, in: CGRect(x: 0, y: newHeight - keptTop - kept.height,
                                      width: frameWidth, height: kept.height))
        let sourceTop = plan.frameTop + plan.frameSourceTop - plan.canvasTop
        context.draw(source, in: CGRect(x: 0, y: newHeight - sourceTop - source.height,
                                        width: frameWidth, height: source.height))
        guard let merged = context.makeImage() else { return .unchanged }

        let seamY = dy > 0 ? sourceTop : (sourceTop + source.height)
        let edge: StitchEdge = dy > 0 ? .bottom : .top
        state.canvasImage = merged
        state.canvasTop = plan.canvasTop
        state.lastFrameTop = plan.frameTop
        state.lastGray = gray
        state.direction = plan.direction
        state.stitchedFrames += 1
        state.lastSeamY = min(max(seamY, 0), merged.height)
        state.lastEdge = edge
        state.lastLoupe = seamLoupe(from: merged, seamY: state.lastSeamY,
                                    targetWidthPx: loupeWidthPx,
                                    targetHeightPx: loupeHeightPx,
                                    backingScale: backingScale)
        return .updated(state,
                        thumbnail: thumbnail(from: merged),
                        log: "scroll: stitched dy=\(dy) best=\(fmt(match.bestScore)) second=\(fmt(match.runnerUpScore)) fixedTop=\(match.fixedTop) fixedBottom=\(match.fixedBottom) skipTop=\(plan.frameSourceTop) skipBottom=\(plan.frameSourceBottom) direction=\(plan.direction) canvasHeight=\(merged.height)")
    }

    private nonisolated static func fmt(_ value: Double) -> String {
        value.isFinite ? String(format: "%.2f", value) : "inf"
    }

    // MARK: - Live UI updates

    func refreshPanelChrome(thumbnail: CGImage?, loupe: SeamLoupeSnapshot?) {
        let heightPx = canvasImage?.height ?? 0
        heightLabel?.stringValue = Self.formatPixels(heightPx)
        budgetBar?.update(heightPx: heightPx, budgetPx: Self.historyHeightBudget)

        if heightPx > Self.historyHeightBudget {
            budgetLabel?.stringValue = "超出 16,384 px 历史上限 · 建议保存"
            budgetLabel?.textColor = CapturePalette.terracotta
        } else {
            let pct = Int(round(Double(heightPx) * 100.0 / Double(Self.historyHeightBudget)))
            budgetLabel?.stringValue = "历史上限 16,384 px · \(pct)%"
            budgetLabel?.textColor = CapturePalette.parchmentSecondary
        }

        switch status {
        case .capturing:
            statusDot?.layer?.backgroundColor = CapturePalette.emerald.cgColor
            titleLabel?.stringValue = "长截中"
            controlSurface?.borderColor = CapturePalette.hairline
            hintLabel?.stringValue = state.stitchedFrames > 0
                ? "已拼接 \(state.stitchedFrames) 段 · 往回滚可自动修剪"
                : "慢速滚动页面自动拼接 · 回车完成"
            hintLabel?.textColor = CapturePalette.parchmentSecondary
            primaryButton?.update(title: "完成", symbolName: "checkmark")
            primaryButton?.toolTip = "完成并复制长截图 (回车)"
        case .mismatch(let direction):
            statusDot?.layer?.backgroundColor = CapturePalette.amber.cgColor
            titleLabel?.stringValue = "滚太快没接上"
            controlSurface?.borderColor = CapturePalette.amber.withAlphaComponent(0.70)
            let arrow = direction < 0 ? "↓" : "↑"
            hintLabel?.stringValue = "\(arrow) 稍微回滚一点即可接回，或点完成保留"
            hintLabel?.textColor = CapturePalette.amber
            primaryButton?.update(title: "完成", symbolName: "checkmark")
            primaryButton?.toolTip = "完成并复制已截部分 (回车)"
        case .paused:
            statusDot?.layer?.backgroundColor = CapturePalette.amber.cgColor
            titleLabel?.stringValue = "已安全暂停"
            controlSurface?.borderColor = CapturePalette.amber.withAlphaComponent(0.85)
            hintLabel?.stringValue = "抓帧连续中断，已保留当前 \(Self.formatPixels(heightPx)) 长图"
            hintLabel?.textColor = CapturePalette.parchmentBright
            primaryButton?.update(title: "保留已截", symbolName: "checkmark.shield")
            primaryButton?.toolTip = "导出已安全保留的长截图 (回车)"
        }

        undoButton?.isEnabled = canUndoSegment

        if let loupe {
            loupeView?.update(snapshot: loupe, hasStitched: state.stitchedFrames > 0)
        }
        if let overviewView, let thumbnail {
            overviewView.image = NSImage(cgImage: thumbnail,
                                         size: NSSize(width: thumbnail.width, height: thumbnail.height))
            let aspectHeight = Self.contentWidth * CGFloat(thumbnail.height) / CGFloat(max(1, thumbnail.width))
            let displayHeight = min(168, max(44, aspectHeight))
            if let constraint = overviewHeightConstraint, abs(constraint.constant - displayHeight) > 2 {
                constraint.constant = displayHeight
                layoutControlPanel()
            }
        }
    }

    private static func formatPixels(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        let formatted = formatter.string(from: NSNumber(value: value)) ?? "\(value)"
        return "\(formatted) px"
    }

    /// Extracts a 1:1 native-scale crop centered vertically on `seamY`, starting
    /// at the leading edge (`x = 0`) so timestamps and line starts stay sharp.
    nonisolated static func seamLoupe(from image: CGImage,
                                      seamY: Int?,
                                      targetWidthPx: Int,
                                      targetHeightPx: Int,
                                      backingScale: CGFloat) -> SeamLoupeSnapshot? {
        let actualW = min(image.width, max(1, targetWidthPx))
        let actualH = min(image.height, max(1, targetHeightPx))
        let originY: Int
        let ratio: CGFloat?
        if let seamY {
            let clamped = min(max(seamY, 0), image.height)
            originY = min(max(0, clamped - actualH / 2), max(0, image.height - actualH))
            ratio = CGFloat(clamped - originY) / CGFloat(actualH)
        } else {
            originY = max(0, image.height - actualH)
            ratio = nil
        }
        guard let crop = image.cropping(to: CGRect(x: 0, y: originY, width: actualW, height: actualH)) else {
            return nil
        }
        return SeamLoupeSnapshot(image: crop, seamRatioFromTop: ratio, backingScale: backingScale)
    }

    /// Bounded downscale of the stitched canvas for the side panel's overview strip.
    private nonisolated static func thumbnail(from image: CGImage) -> CGImage? {
        let scale = min(480 / CGFloat(image.width), 960 / CGFloat(image.height), 1)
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
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? GrayFrame(width: width, height: height, pixels: pixels) : nil
    }
}
