import AppKit
import QuartzCore

/// Visual tokens for SuperCapture's transient dark surfaces:
/// deep warm charcoal (`#191815` @ 92%), parchment text (`#F7F5EF`),
/// 14% parchment hairline border, single warm terracotta accent (`#C96442`),
/// and native `SF Mono` typography on the `11 / 12 / 13` integer scale.
enum CapturePalette {
    static let charcoal = NSColor(srgbRed: 0x19 / 255.0, green: 0x18 / 255.0, blue: 0x15 / 255.0, alpha: 0.92)
    static let charcoalSoft = NSColor(srgbRed: 0x19 / 255.0, green: 0x18 / 255.0, blue: 0x15 / 255.0, alpha: 0.84)
    static let charcoalDeep = NSColor(srgbRed: 0x12 / 255.0, green: 0x11 / 255.0, blue: 0x0F / 255.0, alpha: 0.95)
    static let scrim = NSColor(srgbRed: 0x12 / 255.0, green: 0x11 / 255.0, blue: 0x0F / 255.0, alpha: 0.50)

    static let parchment = NSColor(srgbRed: 0xF7 / 255.0, green: 0xF5 / 255.0, blue: 0xEF / 255.0, alpha: 1.0)
    static let parchmentBright = NSColor(srgbRed: 0xFA / 255.0, green: 0xF8 / 255.0, blue: 0xF4 / 255.0, alpha: 1.0)
    static let parchmentSecondary = NSColor(srgbRed: 0xF7 / 255.0, green: 0xF5 / 255.0, blue: 0xEF / 255.0, alpha: 0.72)
    static let parchmentMuted = NSColor(srgbRed: 0xF7 / 255.0, green: 0xF5 / 255.0, blue: 0xEF / 255.0, alpha: 0.45)

    static let hairline = NSColor(srgbRed: 0xF7 / 255.0, green: 0xF5 / 255.0, blue: 0xEF / 255.0, alpha: 0.14)
    static let hoverFill = NSColor(srgbRed: 0xF7 / 255.0, green: 0xF5 / 255.0, blue: 0xEF / 255.0, alpha: 0.11)
    static let activeFill = NSColor(srgbRed: 0xF7 / 255.0, green: 0xF5 / 255.0, blue: 0xEF / 255.0, alpha: 0.18)
    static let activeBorder = NSColor(srgbRed: 0xF7 / 255.0, green: 0xF5 / 255.0, blue: 0xEF / 255.0, alpha: 0.28)

    static let terracotta = NSColor(srgbRed: 0xC9 / 255.0, green: 0x64 / 255.0, blue: 0x42 / 255.0, alpha: 1.0)
    static let terracottaHover = NSColor(srgbRed: 0xD4 / 255.0, green: 0x70 / 255.0, blue: 0x4D / 255.0, alpha: 1.0)
    static let emerald = NSColor(srgbRed: 0x3D / 255.0, green: 0x9A / 255.0, blue: 0x6D / 255.0, alpha: 1.0)
    static let amber = NSColor(srgbRed: 0xD9 / 255.0, green: 0x82 / 255.0, blue: 0x2B / 255.0, alpha: 1.0)

    /// Four low-saturation paper-ink annotation colours:
    /// terracotta `#C96442`, amber `#D49A2A`, ink blue `#2B5B84`, charcoal `#262522`.
    static let annotationColors: [NSColor] = [
        terracotta,
        NSColor(srgbRed: 0xD4 / 255.0, green: 0x9A / 255.0, blue: 0x2A / 255.0, alpha: 1.0),
        NSColor(srgbRed: 0x2B / 255.0, green: 0x5B / 255.0, blue: 0x84 / 255.0, alpha: 1.0),
        NSColor(srgbRed: 0x26 / 255.0, green: 0x25 / 255.0, blue: 0x22 / 255.0, alpha: 1.0)
    ]
    static let annotationColorNames = ["陶土", "琥珀", "墨蓝", "炭黑"]

    static func mono(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }
}

/// Frosted warm-charcoal transient surface (`#191815` @ 92% + subtle blur + 14% parchment hairline).
@MainActor
final class CaptureSurfaceView: NSView {
    let contentContainer = NSView()
    private let effectView = NSVisualEffectView()
    private let tintLayer = CALayer()
    private let cornerRadius: CGFloat

    var borderColor: NSColor = CapturePalette.hairline {
        didSet { effectView.layer?.borderColor = borderColor.cgColor }
    }

    var fillColor: NSColor = CapturePalette.charcoal {
        didSet { tintLayer.backgroundColor = fillColor.cgColor }
    }

    init(cornerRadius: CGFloat = 12,
         withinWindowBlending: Bool = true,
         fillColor: NSColor = CapturePalette.charcoal,
         borderColor: NSColor = CapturePalette.hairline) {
        self.cornerRadius = cornerRadius
        self.fillColor = fillColor
        self.borderColor = borderColor
        super.init(frame: .zero)
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.36
        layer?.shadowRadius = 14
        layer?.shadowOffset = CGSize(width: 0, height: -4)

        effectView.translatesAutoresizingMaskIntoConstraints = false
        effectView.appearance = NSAppearance(named: .darkAqua)
        effectView.material = .hudWindow
        effectView.state = .active
        effectView.blendingMode = withinWindowBlending ? .withinWindow : .behindWindow
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = cornerRadius
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = borderColor.cgColor

        tintLayer.backgroundColor = fillColor.cgColor
        tintLayer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
        effectView.layer?.addSublayer(tintLayer)

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.wantsLayer = true
        effectView.addSubview(contentContainer)
        addSubview(effectView)

        NSLayoutConstraint.activate([
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentContainer.topAnchor.constraint(equalTo: effectView.topAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: effectView.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tintLayer.frame = effectView.bounds
        CATransaction.commit()
    }

    func syncScale(_ scale: CGFloat) {
        layer?.contentsScale = scale
        effectView.layer?.contentsScale = scale
        tintLayer.contentsScale = scale
        contentContainer.layer?.contentsScale = scale
    }
}

/// 1 pt parchment hairline vertical separator for dark capture bars.
@MainActor
final class CaptureHairlineDivider: NSView {
    init(height: CGFloat = 16) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = CapturePalette.hairline.cgColor
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 1),
            heightAnchor.constraint(equalToConstant: height)
        ])
    }

    required init?(coder: NSCoder) { nil }
}

/// Pure SF Symbol + concise verb button for transient dark capture bars.
/// Shortcuts belong in `toolTip` and keyboard handlers, never on the button face.
@MainActor
final class CaptureActionButton: NSButton {
    enum Role: Equatable {
        case regular
        case active
        case primary
        case warning
    }

    var role: Role = .regular {
        didSet {
            guard role != oldValue else { return }
            applyVisualState()
        }
    }

    override var isEnabled: Bool {
        didSet { applyVisualState() }
    }

    private var isHovered = false
    private var tracking: NSTrackingArea?
    private let fontSize: CGFloat
    private let horizontalPadding: CGFloat
    private let verticalPadding: CGFloat
    private var iconName: String?

    init(title: String,
         symbolName: String? = nil,
         fontSize: CGFloat = 12,
         horizontalPadding: CGFloat = 9,
         verticalPadding: CGFloat = 5,
         role: Role = .regular,
         target: AnyObject?,
         action: Selector?) {
        self.fontSize = fontSize
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.role = role
        self.iconName = symbolName
        super.init(frame: .zero)
        self.target = target
        self.action = action
        self.title = title
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        font = CapturePalette.mono(fontSize, weight: .medium)
        if let symbolName {
            configureSymbol(symbolName)
        } else {
            imagePosition = .noImage
        }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        applyVisualState()
    }

    required init?(coder: NSCoder) { nil }

    func update(title: String, symbolName: String? = nil) {
        self.title = title
        if let symbolName {
            self.iconName = symbolName
            configureSymbol(symbolName)
        }
        applyVisualState()
        invalidateIntrinsicContentSize()
    }

    private func configureSymbol(_ name: String) {
        let config = NSImage.SymbolConfiguration(pointSize: fontSize, weight: .medium)
        let symbol = NSImage(systemSymbolName: name, accessibilityDescription: title)?
            .withSymbolConfiguration(config)
        symbol?.isTemplate = true
        image = symbol
        imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        imageHugsTitle = true
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        let width = ceil(base.width) + horizontalPadding * 2 + (image != nil && !title.isEmpty ? 3 : 0)
        let height = max(26, ceil(base.height) + verticalPadding * 2)
        return NSSize(width: width, height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyVisualState()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyVisualState()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        animatePress(down: true)
        super.mouseDown(with: event)
        animatePress(down: false)
    }

    private func animatePress(down: Bool) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer else { return }
        let bounds = layer.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scale: CGFloat = down ? 0.97 : 1.0
        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, bounds.midX, bounds.midY, 0)
        transform = CATransform3DScale(transform, scale, scale, 1)
        transform = CATransform3DTranslate(transform, -bounds.midX, -bounds.midY, 0)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.09)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        layer.transform = transform
        CATransaction.commit()
    }

    private func applyVisualState() {
        let enabled = isEnabled
        alphaValue = enabled ? 1.0 : 0.36
        let foreground: NSColor
        let background: NSColor
        let border: NSColor

        switch role {
        case .primary:
            foreground = CapturePalette.parchmentBright
            background = (isHovered && enabled) ? CapturePalette.terracottaHover : CapturePalette.terracotta
            border = .clear
        case .active:
            foreground = CapturePalette.parchmentBright
            background = CapturePalette.activeFill
            border = CapturePalette.activeBorder
        case .warning:
            foreground = CapturePalette.parchmentBright
            background = CapturePalette.amber.withAlphaComponent(isHovered && enabled ? 0.34 : 0.24)
            border = CapturePalette.amber.withAlphaComponent(0.75)
        case .regular:
            foreground = (isHovered && enabled) ? CapturePalette.parchmentBright : CapturePalette.parchment.withAlphaComponent(0.86)
            background = (isHovered && enabled) ? CapturePalette.hoverFill : .clear
            border = .clear
        }

        layer?.backgroundColor = background.cgColor
        layer?.borderWidth = border == .clear ? 0 : 1
        layer?.borderColor = border.cgColor
        contentTintColor = foreground

        if !title.isEmpty {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: CapturePalette.mono(fontSize, weight: role == .primary ? .semibold : .medium),
                    .foregroundColor: foreground,
                    .paragraphStyle: paragraph
                ]
            )
        }
    }
}

/// Direction-aware resize cursors for the eight selection handles.
enum CaptureCursors {
    static func cursor(for handle: ResizeHandle) -> NSCursor {
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeft, .bottomRight:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topLeft, directions: .all)
            }
            return diagonalNWSE
        case .topRight, .bottomLeft:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topRight, directions: .all)
            }
            return diagonalNESW
        }
    }

    private static let diagonalNWSE: NSCursor = makeDiagonalCursor(nwse: true)
    private static let diagonalNESW: NSCursor = makeDiagonalCursor(nwse: false)

    private static func makeDiagonalCursor(nwse: Bool) -> NSCursor {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            let p1 = nwse ? NSPoint(x: 4, y: 14) : NSPoint(x: 4, y: 4)
            let p2 = nwse ? NSPoint(x: 14, y: 4) : NSPoint(x: 14, y: 14)
            let arrow = NSBezierPath()
            arrow.move(to: p1)
            arrow.line(to: p2)
            // Arrowheads at both ends
            if nwse {
                arrow.move(to: NSPoint(x: 4, y: 9.5)); arrow.line(to: p1); arrow.line(to: NSPoint(x: 8.5, y: 14))
                arrow.move(to: NSPoint(x: 9.5, y: 4)); arrow.line(to: p2); arrow.line(to: NSPoint(x: 14, y: 8.5))
            } else {
                arrow.move(to: NSPoint(x: 4, y: 8.5)); arrow.line(to: p1); arrow.line(to: NSPoint(x: 8.5, y: 4))
                arrow.move(to: NSPoint(x: 9.5, y: 14)); arrow.line(to: p2); arrow.line(to: NSPoint(x: 14, y: 9.5))
            }
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            NSColor.white.setStroke()
            arrow.lineWidth = 3.2
            arrow.stroke()
            NSColor.black.setStroke()
            arrow.lineWidth = 1.6
            arrow.stroke()
            return true
        }
        return NSCursor(image: image, hotSpot: NSPoint(x: 9, y: 9))
    }
}
