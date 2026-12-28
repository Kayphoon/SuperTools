import AppKit
import CoreImage
import QuartzCore

/// Where the history panel hangs on a display. It always grows out of the top edge
/// and covers the menu bar; the only difference without a notch is that nothing is
/// there to start from.
struct HistoryIslandLayout: Equatable {
    static let preferredWidth: CGFloat = 820
    static let bodyHeight: CGFloat = 472

    /// 0 on a display without a notch.
    var notchWidth: CGFloat
    var notchHeight: CGFloat
    /// The search bar; on a notched display it runs behind the notch.
    var barHeight: CGFloat
    /// The open panel in screen coordinates, without the flares beside it.
    var surface: CGRect

    var hasNotch: Bool { notchWidth > 0 }

    var openShape: IslandShape {
        IslandShape(width: surface.width, height: surface.height, flare: 40, corner: 44)
    }

    /// Exactly covers the notch, or is a flat line in the top edge.
    var closedShape: IslandShape {
        hasNotch
            ? IslandShape(width: notchWidth, height: notchHeight, flare: 6, corner: 10)
            : IslandShape(width: 192, height: 0, flare: 6, corner: 10)
    }

    static func make(
        screenFrame: CGRect,
        safeAreaTop: CGFloat,
        auxiliaryLeft: CGRect?,
        auxiliaryRight: CGRect?
    ) -> HistoryIslandLayout {
        let hasNotch = safeAreaTop > 0
        var notchWidth: CGFloat = 0
        var centerX = screenFrame.midX
        if hasNotch {
            if let left = auxiliaryLeft, let right = auxiliaryRight, right.minX > left.maxX {
                notchWidth = max(140, right.minX - left.maxX)
                centerX = (left.maxX + right.minX) / 2
            } else {
                notchWidth = 184
            }
        }
        let barHeight = max(44, safeAreaTop + 6)
        let width = min(preferredWidth, screenFrame.width - 100)
        let height = min(barHeight + bodyHeight, screenFrame.height - 40)
        return HistoryIslandLayout(
            notchWidth: notchWidth.rounded(),
            notchHeight: safeAreaTop,
            barHeight: barHeight.rounded(),
            surface: CGRect(
                x: (centerX - width / 2).rounded(),
                y: (screenFrame.maxY - height).rounded(),
                width: width.rounded(),
                height: height.rounded()
            )
        )
    }

    @MainActor
    static func make(for screen: NSScreen) -> HistoryIslandLayout {
        make(
            screenFrame: screen.frame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryLeft: screen.auxiliaryTopLeftArea,
            auxiliaryRight: screen.auxiliaryTopRightArea
        )
    }
}

/// One moment of the black outline that hangs from the top edge of the screen.
/// `flare` is the concave curve into the edge, outside `width`; `corner` the bottom radius.
struct IslandShape: Equatable {
    var width: CGFloat
    var height: CGFloat
    var flare: CGFloat
    var corner: CGFloat
    var widthVelocity: CGFloat = 0
    var heightVelocity: CGFloat = 0
    var flareVelocity: CGFloat = 0
    var cornerVelocity: CGFloat = 0

    /// Outline in a y-up space where `top` is the top of the screen. Every shape yields
    /// the same path elements, so consecutive frames interpolate.
    func path(centerX: CGFloat, top: CGFloat, closed: Bool = true) -> CGPath {
        let height = max(0, self.height)
        let fit = min(1, height / max(1, flare + corner))
        let flare = max(0, self.flare * fit)
        let radius = max(0, corner * fit)
        let left = centerX - width / 2
        let right = centerX + width / 2
        let bottom = top - height
        let path = CGMutablePath()

        func curve(_ from: CGPoint, _ tip: CGPoint, _ to: CGPoint) {
            let k: CGFloat = 0.5523
            path.addCurve(
                to: to,
                control1: CGPoint(x: from.x + (tip.x - from.x) * k, y: from.y + (tip.y - from.y) * k),
                control2: CGPoint(x: to.x + (tip.x - to.x) * k, y: to.y + (tip.y - to.y) * k)
            )
        }

        let start = CGPoint(x: left - flare, y: top)
        path.move(to: start)
        curve(start, CGPoint(x: left, y: top), CGPoint(x: left, y: top - flare))
        path.addLine(to: CGPoint(x: left, y: bottom + radius))
        curve(CGPoint(x: left, y: bottom + radius), CGPoint(x: left, y: bottom), CGPoint(x: left + radius, y: bottom))
        path.addLine(to: CGPoint(x: right - radius, y: bottom))
        curve(CGPoint(x: right - radius, y: bottom), CGPoint(x: right, y: bottom), CGPoint(x: right, y: bottom + radius))
        path.addLine(to: CGPoint(x: right, y: top - flare))
        curve(CGPoint(x: right, y: top - flare), CGPoint(x: right, y: top), CGPoint(x: right + flare, y: top))
        if closed { path.closeSubpath() }
        return path
    }
}

/// Springs sampled up front and played as keyframes. Width, height and radii need
/// different damping (only the height may bounce when opening), which one spring on
/// `path` cannot express, and the samples also tell where a reversed animation starts.
enum IslandMotion {
    static let frameRate: Double = 120

    enum Kind {
        /// To the full panel, with a slight bounce downwards.
        case open
        /// Back into the notch, without any.
        case close
    }

    private struct Spring {
        var stiffness: CGFloat
        var damping: CGFloat
        var mass: CGFloat

        func step(_ value: inout CGFloat, _ velocity: inout CGFloat, to target: CGFloat, dt: CGFloat) {
            velocity += (-stiffness * (value - target) - damping * velocity) / mass * dt
            value += velocity * dt
        }
    }

    static func frames(from start: IslandShape, to end: IslandShape, kind: Kind) -> [IslandShape] {
        let width: Spring
        let height: Spring
        switch kind {
        case .open:
            width = Spring(stiffness: 320, damping: 31, mass: 0.85)
            height = Spring(stiffness: 260, damping: 24.5, mass: 0.9)
        case .close:
            width = Spring(stiffness: 460, damping: 40, mass: 0.85)
            height = Spring(stiffness: 460, damping: 40.5, mass: 0.9)
        }
        // The curves lead on the way out and linger on the way in, so that no frame looks square.
        let radius = kind == .open
            ? Spring(stiffness: 760, damping: 46, mass: 0.9)
            : Spring(stiffness: 300, damping: 33, mass: 0.9)
        let substeps = 4
        let dt = CGFloat(1 / (frameRate * Double(substeps)))
        var shape = start
        var frames = [start]
        while frames.count < Int(frameRate) {
            for _ in 0..<substeps {
                width.step(&shape.width, &shape.widthVelocity, to: end.width, dt: dt)
                height.step(&shape.height, &shape.heightVelocity, to: end.height, dt: dt)
                radius.step(&shape.flare, &shape.flareVelocity, to: end.flare, dt: dt)
                radius.step(&shape.corner, &shape.cornerVelocity, to: end.corner, dt: dt)
                // Shrinking past the notch would show it sticking out below.
                if kind != .open, shape.heightVelocity < 0, shape.height < end.height {
                    shape.height = end.height
                    shape.heightVelocity = 0
                }
            }
            let distance = abs(shape.width - end.width) + abs(shape.height - end.height)
                + abs(shape.flare - end.flare) + abs(shape.corner - end.corner)
            let speed = abs(shape.widthVelocity) + abs(shape.heightVelocity)
            if distance < 0.5, speed < 12 { break }
            frames.append(shape)
        }
        frames.append(end)
        return frames
    }

    static func play(_ paths: [CGPath], on layer: CALayer, keyPath: String) {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = paths
        animation.calculationMode = .linear
        animation.duration = Double(paths.count - 1) / frameRate
        layer.add(animation, forKey: "island.shape")
    }

    static func fade(_ layer: CALayer, to value: Float, delay: Double, duration: Double) {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = (layer.presentation() ?? layer).opacity
        animation.toValue = value
        schedule(animation, on: layer, delay: delay, duration: duration)
        layer.opacity = value
        layer.add(animation, forKey: "island.opacity")
    }

    /// Content comes into focus as the panel opens and goes out of focus as it closes.
    @MainActor
    static func focus(_ view: NSView, appearing: Bool, delay: Double, duration: Double) {
        guard let layer = view.layer else { return }
        fade(layer, to: appearing ? 1 : 0, delay: delay, duration: duration)
        view.alphaValue = appearing ? 1 : 0

        guard let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputRadiusKey: 0]) else { return }
        blur.name = "focus"
        view.layerUsesCoreImageFilters = true
        view.contentFilters = [blur]
        let animation = CABasicAnimation(keyPath: "filters.focus.inputRadius")
        animation.fromValue = appearing ? 10 : 0
        animation.toValue = appearing ? 0 : 8
        schedule(animation, on: layer, delay: delay, duration: duration)
        if !appearing { animation.fillMode = .both; animation.isRemovedOnCompletion = false }
        layer.add(animation, forKey: "island.focus")
    }

    /// Drops the blur once it is no longer animating, so text is drawn plainly again.
    @MainActor
    static func endFocus(_ view: NSView) {
        view.layer?.removeAnimation(forKey: "island.focus")
        view.contentFilters = []
    }

    private static func schedule(_ animation: CAAnimation, on layer: CALayer, delay: Double, duration: Double) {
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        animation.duration = duration
        animation.fillMode = .backwards
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
    }
}

/// Content view of the history window. The window keeps its final frame and only
/// the outline moves, so the content is laid out once and uncovered, never squeezed.
@MainActor
final class HistoryIslandView: NSView {
    /// Room around the panel for its shadow and the spring's overshoot.
    static let sideMargin: CGFloat = 60
    static let bottomMargin: CGFloat = 60

    let content: NSView
    /// The window is a little larger than the panel; a click out there closes it.
    var onOutsideClick: (() -> Void)?

    private let surface = NSView()
    private let outline = CAShapeLayer()
    private let shade = CALayer()
    private let edge = CAShapeLayer()
    private var island: HistoryIslandLayout
    private var frames: [IslandShape]
    private var startedAt: CFTimeInterval = 0
    private var run = 0

    init(content: NSView, layout: HistoryIslandLayout) {
        self.content = content
        island = layout
        frames = [layout.closedShape]
        super.init(frame: CGRect(origin: .zero, size: Self.windowFrame(for: layout).size))
        wantsLayer = true

        shade.shadowColor = NSColor.black.cgColor
        shade.shadowOpacity = 0.34
        shade.shadowRadius = 22
        shade.shadowOffset = CGSize(width: 0, height: -12)
        layer?.addSublayer(shade)

        surface.wantsLayer = true
        surface.layer?.backgroundColor = NSColor.black.cgColor
        surface.layer?.mask = outline
        addSubview(surface)
        content.wantsLayer = true
        surface.addSubview(content)

        edge.fillColor = nil
        edge.strokeColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.2).cgColor
        edge.lineWidth = 1
        edge.zPosition = 1
        layer?.addSublayer(edge)
        apply(layout)
    }

    required init?(coder: NSCoder) { nil }

    static func windowFrame(for layout: HistoryIslandLayout) -> CGRect {
        CGRect(
            x: layout.surface.minX - sideMargin,
            y: layout.surface.minY - bottomMargin,
            width: layout.surface.width + sideMargin * 2,
            height: layout.surface.height + bottomMargin
        )
    }

    func apply(_ layout: HistoryIslandLayout) {
        island = layout
        setFrameSize(Self.windowFrame(for: layout).size)
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func layout() {
        super.layout()
        surface.frame = bounds
        content.frame = CGRect(x: Self.sideMargin, y: Self.bottomMargin, width: island.surface.width, height: island.surface.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [outline, shade, edge] { layer.frame = bounds }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for layer in [outline, shade, edge] { layer.contentsScale = scale }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return content.frame.contains(convert(point, from: superview)) ? hit : self
    }

    override func mouseDown(with event: NSEvent) {
        if !content.frame.contains(convert(event.locationInWindow, from: nil)) { onOutsideClick?() }
    }

    // MARK: Motion

    /// Jumps to one end without animating.
    func settle(open: Bool) {
        let shape = open ? island.openShape : island.closedShape
        frames = [shape]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in [outline, shade, edge] { layer.removeAllAnimations() }
        content.layer?.removeAllAnimations()
        IslandMotion.endFocus(content)
        place(shape)
        shade.opacity = open ? 1 : 0
        edge.opacity = open ? 1 : 0
        content.alphaValue = open ? 1 : 0
        CATransaction.commit()
    }

    /// Grows out of the notch or tucks back in, from wherever the outline is now.
    func animate(open: Bool, completion: (() -> Void)? = nil) {
        let target = open ? island.openShape : island.closedShape
        frames = IslandMotion.frames(from: currentShape, to: target, kind: open ? .open : .close)
        startedAt = CACurrentMediaTime()
        run += 1
        let thisRun = run

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                if let self, open, self.run == thisRun { IslandMotion.endFocus(self.content) }
            }
            completion?()
        }
        let closedPaths = frames.map { path(for: $0) }
        IslandMotion.play(closedPaths, on: outline, keyPath: "path")
        IslandMotion.play(closedPaths, on: shade, keyPath: "shadowPath")
        IslandMotion.play(frames.map { path(for: $0, closed: false) }, on: edge, keyPath: "path")
        place(target)

        IslandMotion.fade(shade, to: open ? 1 : 0, delay: 0, duration: open ? 0.18 : 0.12)
        IslandMotion.fade(edge, to: open ? 1 : 0, delay: open ? 0.08 : 0, duration: open ? 0.16 : 0.08)
        IslandMotion.focus(content, appearing: open, delay: open ? 0.1 : 0, duration: open ? 0.26 : 0.11)
        CATransaction.commit()
    }

    private var currentShape: IslandShape {
        let index = Int((CACurrentMediaTime() - startedAt) * IslandMotion.frameRate)
        return frames[min(max(index, 0), frames.count - 1)]
    }

    private func path(for shape: IslandShape, closed: Bool = true) -> CGPath {
        shape.path(centerX: bounds.midX, top: bounds.maxY, closed: closed)
    }

    private func place(_ shape: IslandShape) {
        let closedPath = path(for: shape)
        outline.path = closedPath
        shade.shadowPath = closedPath
        // Open along the top, or the stroke would draw a line across the screen edge.
        edge.path = path(for: shape, closed: false)
    }
}
