import AppKit

/// A graph after GitHub's contribution graph: one square per day, weeks as columns
/// from Sunday down to Saturday, darker for more. Wider than the page, so it lives
/// in a `KeystrokeGridScrollView`.
///
/// Two things must not be mixed up: a day nobody counted (outline only) and a day
/// with no typing (plain square).
final class KeystrokeGridView: NSView, NSViewToolTipOwner {
    /// A full year plus the current week.
    static let weeks = 53
    static let cell: CGFloat = 14
    static let pitch: CGFloat = 17
    static let top: CGFloat = 18

    private let emptyFill: NSColor
    private let outline: NSColor
    private var columns: [[KeystrokeTally.Cell]] = []
    private var calendar = Calendar(identifier: .gregorian)

    init(emptyFill: NSColor, outline: NSColor) {
        self.emptyFill = emptyFill
        self.outline = outline
        super.init(frame: NSRect(origin: .zero, size: Self.size))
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
        removeAllToolTips()
        for (column, days) in columns.enumerated() {
            for row in days.indices { addToolTip(slot(column, row), owner: self, userData: nil) }
        }
        let today = columns.last?.last.map { KeystrokeTally.describe($0, calendar: calendar) } ?? ""
        setAccessibilityLabel("过去一年每天的敲键次数。\(today)")
        needsDisplay = true
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        description(at: point) ?? ""
    }

    func description(at point: NSPoint) -> String? {
        let column = Int((point.x / Self.pitch).rounded(.down))
        let row = Int(((point.y - Self.top) / Self.pitch).rounded(.down))
        guard columns.indices.contains(column), columns[column].indices.contains(row) else { return nil }
        return KeystrokeTally.describe(columns[column][row], calendar: calendar)
    }

    /// The square plus the gap after it, so the pointer never falls in between.
    private func slot(_ column: Int, _ row: Int) -> NSRect {
        NSRect(x: CGFloat(column) * Self.pitch, y: Self.top + CGFloat(row) * Self.pitch,
               width: Self.pitch, height: Self.pitch)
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
            let x = slot(column, 0).minX
            // Named where its first full week starts.
            if month != previousMonth, x >= labelEnd, column < Self.weeks - 1 {
                let label = "\(month)月" as NSString
                label.draw(at: NSPoint(x: x, y: 0), withAttributes: text)
                labelEnd = x + label.size(withAttributes: text).width + 4
            }
            previousMonth = month
            for (row, day) in days.enumerated() {
                Self.drawSquare(at: slot(column, row).origin, cell: day, emptyFill: emptyFill, outline: outline)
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

/// Shows the latest weeks; the rest of the year is a sideways swipe away.
final class KeystrokeGridScrollView: NSScrollView {
    /// Room under the squares for the overlay scroller.
    private static let scrollerRoom: CGFloat = 8

    init(grid: KeystrokeGridView) {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        scrollerStyle = .overlay
        hasHorizontalScroller = true
        autohidesScrollers = true
        horizontalScrollElasticity = .allowed
        verticalScrollElasticity = .none
        documentView = grid
        heightAnchor.constraint(equalToConstant: KeystrokeGridView.size.height + Self.scrollerRoom).isActive = true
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
        flashScrollers()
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
