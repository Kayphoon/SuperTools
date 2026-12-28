import AppKit

/// A graph after GitHub's contribution graph: one square per day, weeks as columns
/// from Sunday down to Saturday, darker for more. Wider than the page, so it lives
/// in a `KeystrokeGridScrollView`.
///
/// Two things must not be mixed up: a day nobody counted (outline only) and a day
/// with no typing (plain square).
final class KeystrokeGridView: NSView {
    /// A full year plus the current week.
    static let weeks = 53
    static let cell: CGFloat = 14
    static let pitch: CGFloat = 17
    static let top: CGFloat = 18

    private let emptyFill: NSColor
    private let outline: NSColor
    private lazy var hover = DayHover(fill: emptyFill, outline: outline)
    private var columns: [[KeystrokeTally.Cell]] = []
    private var calendar = Calendar(identifier: .gregorian)

    init(emptyFill: NSColor, outline: NSColor) {
        self.emptyFill = emptyFill
        self.outline = outline
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow,
                                                              .mouseEnteredAndExited, .mouseMoved],
                                       owner: self, userInfo: nil))
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) { nil }

    static var size: NSSize {
        NSSize(width: CGFloat(weeks) * pitch - (pitch - cell), height: top + 7 * pitch - (pitch - cell))
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { Self.size }

    /// `columns` come from `KeystrokeTally.grid(weeks:today:calendar:)`.
    func show(_ columns: [[KeystrokeTally.Cell]], calendar: Calendar) {
        self.calendar = calendar
        self.columns = columns
        let today = columns.last?.last.map { KeystrokeTally.describe($0, calendar: calendar) } ?? ""
        setAccessibilityLabel("过去一年每天的敲键次数。\(today)")
        needsDisplay = true
        if hover.superview != nil { updateHover() }
    }

    func description(at point: NSPoint) -> String? {
        Self.hit(at: point, columns: columns).map { KeystrokeTally.describe($0.cell, calendar: calendar) }
    }

    private static func square(_ column: Int, _ row: Int) -> NSRect {
        NSRect(x: CGFloat(column) * pitch, y: top + CGFloat(row) * pitch, width: cell, height: cell)
    }

    static func hit(at point: NSPoint, columns: [[KeystrokeTally.Cell]]) -> (cell: KeystrokeTally.Cell, rect: NSRect)? {
        guard NSRect(origin: .zero, size: size).contains(point), point.y >= top else { return nil }
        let column = Int(point.x / pitch)
        let row = Int((point.y - top) / pitch)
        guard columns.indices.contains(column), columns[column].indices.contains(row) else { return nil }
        // Gaps belong to the preceding day, but the tooltip anchors to the drawn square.
        return (columns[column][row], square(column, row))
    }

    /// Screen coordinates, with positive y pointing up.
    static func hoverFrame(for square: NSRect, size: NSSize, in area: NSRect) -> NSRect {
        let width = min(size.width, area.width)
        let height = min(size.height, area.height)
        let above = square.maxY + 6
        let y = above + height <= area.maxY ? above : square.minY - 6 - height
        return NSRect(x: min(max(area.minX, square.midX - width / 2), area.maxX - width),
                      y: min(max(area.minY, y), area.maxY - height), width: width, height: height)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        hideHover()
        if let window {
            NotificationCenter.default.removeObserver(self, name: nil, object: window)
        }
        NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        let center = NotificationCenter.default
        for name in [NSWindow.willCloseNotification, NSWindow.didResignKeyNotification,
                     NSWindow.willMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(hideHover), name: name, object: window)
        }
        for name in [NSWindow.didMoveNotification, NSWindow.didChangeOcclusionStateNotification] {
            center.addObserver(self, selector: #selector(updateHover), name: name, object: window)
        }
        // Includes momentum scrolling and the scroll view's manual wheel translation.
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(updateHover),
                               name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        hideHover()
    }

    override func mouseEntered(with event: NSEvent) { updateHover() }
    override func mouseMoved(with event: NSEvent) { updateHover() }
    override func mouseExited(with event: NSEvent) { hideHover() }

    @objc private func hideHover() { hover.removeFromSuperview() }

    @objc private func updateHover() {
        guard let window, window.isKeyWindow, window.isVisible, window.occlusionState.contains(.visible),
              !isHiddenOrHasHiddenAncestor, let root = window.contentView else { return hideHover() }
        let mouse = NSEvent.mouseLocation
        let point = convert(window.convertPoint(fromScreen: mouse), from: nil)
        guard visibleRect.contains(point), let hit = Self.hit(at: point, columns: columns),
              let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else { return hideHover() }

        // A sibling above the page escapes the clip view without opening another window.
        let area = window.convertToScreen(root.convert(root.bounds, to: nil)).intersection(screen.visibleFrame)
        guard !area.isEmpty else { return hideHover() }
        let anchor = window.convertToScreen(convert(hit.rect, to: nil))
        let text = KeystrokeTally.describe(hit.cell, calendar: calendar)
        let frame = Self.hoverFrame(for: anchor, size: hover.setText(text), in: area)
        hover.frame = root.convert(window.convertFromScreen(frame), from: nil)
        if hover.superview == nil { root.addSubview(hover) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let text: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        // The oldest column often holds the last days of a month; naming it would
        // leave no room for the month that starts right after.
        let months = columns.map { $0.first.map { calendar.component(.month, from: $0.date) } }
        var previousMonth = months.count > 1 && months[0] != months[1] ? months[0] : nil
        var labelEnd: CGFloat = 0
        for (column, days) in columns.enumerated() {
            guard let month = months[column] else { continue }
            let x = Self.square(column, 0).minX
            // Named where its first full week starts.
            if month != previousMonth, x >= labelEnd, column < Self.weeks - 1 {
                let label = "\(month)月" as NSString
                label.draw(at: NSPoint(x: x, y: 0), withAttributes: text)
                labelEnd = x + label.size(withAttributes: text).width + 4
            }
            previousMonth = month
            for (row, day) in days.enumerated() {
                Self.drawSquare(at: Self.square(column, row).origin, cell: day, emptyFill: emptyFill, outline: outline)
            }
        }
    }

    static func drawSquare(at origin: NSPoint, cell day: KeystrokeTally.Cell, emptyFill: NSColor, outline: NSColor) {
        let rect = NSRect(origin: origin, size: NSSize(width: cell, height: cell))
        guard day.day != nil else {
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            outline.setStroke()
            path.stroke()
            return
        }
        (day.level == 0 ? emptyFill : levels[day.level - 1]).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3).fill()
    }

    /// GitHub's greens in light mode, softer ones in dark mode, where the busiest
    /// day is the brightest.
    private static let levels: [NSColor] = [(0x9BE9A8, 0x0E4429), (0x40C463, 0x48694D),
                                            (0x30A14E, 0x759B78), (0x216E39, 0x98C09A)].map { light, dark in
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

private final class DayHover: NSView {
    private let fill: NSColor
    private let outline: NSColor
    private let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor.labelColor
    ]
    private var text = ""

    init(fill: NSColor, outline: NSColor) {
        self.fill = fill
        self.outline = outline
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setText(_ value: String) -> NSSize {
        if text != value {
            text = value
            needsDisplay = true
        }
        let size = (text as NSString).size(withAttributes: attributes)
        return NSSize(width: ceil(size.width) + 18, height: ceil(size.height) + 10)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        fill.setFill()
        path.fill()
        outline.setStroke()
        path.stroke()
        (text as NSString).draw(at: NSPoint(x: 9, y: 5), withAttributes: attributes)
    }
}

/// Shows the latest weeks; the rest of the year is a sideways swipe away.
///
/// No scroller: with "always show scroll bars" macOS turns it into a permanent bar
/// that covers the last row. The column cut off at the edge says there is more.
final class KeystrokeGridScrollView: NSScrollView {
    init(grid: KeystrokeGridView) {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasHorizontalScroller = false
        hasVerticalScroller = false
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .none
        documentView = grid
        heightAnchor.constraint(equalToConstant: KeystrokeGridView.size.height).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    func showLatest() {
        window?.contentView?.layoutSubtreeIfNeeded()
        let end = max(0, KeystrokeGridView.size.width - contentView.bounds.width)
        contentView.scroll(to: NSPoint(x: end, y: 0))
        reflectScrolledClipView(contentView)
    }

    /// A plain mouse wheel only turns up and down, and nothing else on the page
    /// scrolls, so let it move through the weeks.
    override func scrollWheel(with event: NSEvent) {
        guard !event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0, event.scrollingDeltaY != 0 else {
            super.scrollWheel(with: event)
            return
        }
        let end = max(0, KeystrokeGridView.size.width - contentView.bounds.width)
        let x = contentView.bounds.minX - event.scrollingDeltaY * KeystrokeGridView.pitch
        contentView.scroll(to: NSPoint(x: min(max(0, x), end), y: 0))
        reflectScrolledClipView(contentView)
    }
}

/// 少 ▢▢▢▢▢ 多
///
/// Days nobody counted are left out: their outline and tooltip explain themselves.
final class KeystrokeLegendView: NSView {
    private let emptyFill: NSColor

    init(emptyFill: NSColor) {
        self.emptyFill = emptyFill
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 130, height: 14) }

    override func draw(_ dirtyRect: NSRect) {
        let text: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        // Laid out from the right edge, under the end of the graph.
        var x = bounds.maxX
        func word(_ string: String) {
            let size = (string as NSString).size(withAttributes: text)
            x -= size.width
            (string as NSString).draw(at: NSPoint(x: x, y: (14 - size.height) / 2), withAttributes: text)
            x -= 4
        }
        word("多")
        for level in (0...4).reversed() {
            x -= KeystrokeGridView.cell
            KeystrokeGridView.drawSquare(at: NSPoint(x: x, y: 0),
                                         cell: .init(date: .distantPast, day: .init(count: level), level: level),
                                         emptyFill: emptyFill, outline: .clear)
            x -= KeystrokeGridView.pitch - KeystrokeGridView.cell
        }
        x -= 2
        word("少")
    }
}
