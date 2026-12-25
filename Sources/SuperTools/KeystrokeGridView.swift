import AppKit

/// A graph after GitHub's contribution graph: one square per day, weeks as columns
/// from Sunday down to Saturday, darker for more.
///
/// Three things must not be mixed up: a day nobody counted (outline only), a day
/// with no typing (plain square) and a day that is partly missing (a dot).
final class KeystrokeGridView: NSView, NSViewToolTipOwner {
    /// Half a year is what fits the settings page at a square size that is still
    /// easy to point at.
    static let weeks = 26
    private static let cell: CGFloat = 12
    private static let pitch: CGFloat = 15
    private static let left: CGFloat = 20
    private static let top: CGFloat = 17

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

    private static var size: NSSize {
        NSSize(width: left + CGFloat(weeks) * pitch - (pitch - cell), height: top + 7 * pitch - (pitch - cell))
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { Self.size }

    func show(_ tally: KeystrokeTally, now: Date, calendar: Calendar) {
        self.calendar = calendar
        columns = tally.grid(weeks: Self.weeks, today: now, calendar: calendar)
        removeAllToolTips()
        for (column, days) in columns.enumerated() {
            for row in days.indices { addToolTip(slot(column, row), owner: self, userData: nil) }
        }
        setAccessibilityLabel("最近 \(Self.weeks) 周每天的敲键次数。\(tally.todayText(now, calendar: calendar))")
        needsDisplay = true
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        description(at: point) ?? ""
    }

    func description(at point: NSPoint) -> String? {
        let column = Int(((point.x - Self.left) / Self.pitch).rounded(.down))
        let row = Int(((point.y - Self.top) / Self.pitch).rounded(.down))
        guard columns.indices.contains(column), columns[column].indices.contains(row) else { return nil }
        return KeystrokeTally.describe(columns[column][row], calendar: calendar)
    }

    /// The square plus the gap after it, so the pointer never falls in between.
    private func slot(_ column: Int, _ row: Int) -> NSRect {
        NSRect(x: Self.left + CGFloat(column) * Self.pitch, y: Self.top + CGFloat(row) * Self.pitch,
               width: Self.pitch, height: Self.pitch)
    }

    override func draw(_ dirtyRect: NSRect) {
        let text: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        for (row, name) in [(1, "一"), (3, "三"), (5, "五")] {
            (name as NSString).draw(at: NSPoint(x: 2, y: Self.top + CGFloat(row) * Self.pitch - 1), withAttributes: text)
        }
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
        guard let record = day.day else {
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 2, yRadius: 2)
            outline.setStroke()
            path.stroke()
            return
        }
        (day.level == 0 ? emptyFill : levels[day.level - 1]).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()
        if record.incomplete {
            let dot = NSRect(x: rect.midX - 2, y: rect.midY - 2, width: 4, height: 4)
            // A light ring keeps the dot visible on the darkest squares.
            NSColor.white.withAlphaComponent(0.9).setFill()
            NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(ovalIn: dot).fill()
        }
    }

    /// GitHub's greens; on dark backgrounds the busiest day is the brightest.
    private static let levels: [NSColor] = [(0x9BE9A8, 0x0E4429), (0x40C463, 0x006D32),
                                            (0x30A14E, 0x26A641), (0x216E39, 0x39D353)].map { light, dark in
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

/// 没有记录 □ · 没记全 ⊡ · 少 ▢▢▢▢▢ 多
final class KeystrokeLegendView: NSView {
    private let emptyFill: NSColor
    private let outline: NSColor

    init(emptyFill: NSColor, outline: NSColor) {
        self.emptyFill = emptyFill
        self.outline = outline
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: 300, height: 14) }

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
        func square(_ day: KeystrokeTally.Day?, _ level: Int) {
            x -= 12
            KeystrokeGridView.drawSquare(at: NSPoint(x: x, y: 1), cell: .init(date: .distantPast, day: day, level: level),
                                         emptyFill: emptyFill, outline: outline)
            x -= 3
        }
        word("多")
        for level in (0...4).reversed() { square(.init(count: level), level) }
        word("少")
        x -= 10
        word("没记全")
        square(.init(count: 1, incomplete: true), 1)
        x -= 10
        word("没有记录")
        square(nil, 0)
    }
}
