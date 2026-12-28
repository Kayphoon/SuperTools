import AppKit
import Foundation
import Testing
@testable import SuperTools

struct KeystrokeStatsTests {
    private static func calendar(_ zone: String = "Asia/Shanghai") -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private let calendar = KeystrokeStatsTests.calendar()
    private let boot = KeystrokeStatsTests.date("2026-12-20T08:00:00+08:00")

    private static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    private func sample(_ reading: UInt32, _ text: String, start: Date? = nil) -> KeystrokeTally.Sample {
        .init(reading: reading, date: Self.date(text), counterStart: start ?? boot)
    }

    /// Already counting, with nothing on record yet.
    private func running(_ reading: UInt32, _ text: String) -> KeystrokeTally {
        let start = sample(reading, text)
        var tally = KeystrokeTally()
        tally.checkpoint = .init(reading: reading, date: start.date,
                                 day: KeystrokeTally.dayKey(start.date, calendar), counterStart: boot)
        return tally
    }

    // MARK: - While running

    @Test func countsFromTheMomentItIsSwitchedOn() {
        var tally = KeystrokeTally()
        tally.begin(sample(50_000, "2026-12-25T15:00:00+08:00"), calendar: calendar)
        #expect(tally.days == ["2026-12-25": .init(count: 0)])
        tally.record(sample(50_120, "2026-12-25T15:01:00+08:00"), calendar: calendar)
        tally.record(sample(50_150, "2026-12-25T15:02:00+08:00"), calendar: calendar)
        #expect(tally.days == ["2026-12-25": .init(count: 150)])
    }

    @Test func midnightReadingClosesTheOldDay() {
        var tally = running(100, "2026-12-25T23:59:20+08:00")
        tally.record(sample(140, "2026-12-26T00:00:01+08:00"), calendar: calendar)
        tally.record(sample(145, "2026-12-26T00:01:01+08:00"), calendar: calendar)
        #expect(tally.days == ["2026-12-25": .init(count: 40), "2026-12-26": .init(count: 5)])
    }

    @Test func sleepAcrossMidnightCountsTowardsTheMorning() {
        var tally = running(100, "2026-12-25T23:00:00+08:00")
        tally.record(sample(103, "2026-12-26T08:00:03+08:00"), calendar: calendar, slept: true)
        #expect(tally.days == ["2026-12-26": .init(count: 3)])
    }

    @Test func longGapAcrossMidnightIsNotGuessed() {
        var tally = running(100, "2026-12-25T20:00:00+08:00")
        tally.record(sample(900, "2026-12-26T09:00:00+08:00"), calendar: calendar)
        #expect(tally.days == ["2026-12-26": .init()])
    }

    @Test func timeZoneChangeUsesTheNewLocalDay() {
        var tally = running(100, "2026-12-26T00:30:00+08:00")
        // Landed in London: the same minute is still the 25th there.
        tally.record(sample(110, "2026-12-26T00:31:00+08:00"), calendar: Self.calendar("Europe/London"))
        #expect(tally.days == ["2026-12-25": .init(count: 10)])
    }

    @Test func counterGoingBackwardsNeverSubtracts() {
        var tally = running(9_000, "2026-12-25T10:00:00+08:00")
        tally.record(sample(12, "2026-12-25T10:01:00+08:00"), calendar: calendar)
        #expect(tally.days == ["2026-12-25": .init(count: 12)])
    }

    @Test func anotherAccountsTypingIsSkipped() {
        var tally = running(100, "2026-12-25T10:00:00+08:00")
        tally.skip(to: sample(5_000, "2026-12-25T12:00:00+08:00"), calendar: calendar)
        tally.record(sample(5_010, "2026-12-25T12:01:00+08:00"), calendar: calendar)
        #expect(tally.days == ["2026-12-25": .init(count: 10)])
    }

    // MARK: - Relaunch and restart

    @Test func relaunchOnTheSameDayPicksUpWhatWasTypedMeanwhile() {
        var tally = running(100, "2026-12-25T10:00:00+08:00")
        tally.begin(sample(400, "2026-12-25T14:00:00+08:00"), calendar: calendar)
        #expect(tally.days == ["2026-12-25": .init(count: 300)])
    }

    @Test func relaunchOnALaterDayIsNotGuessed() {
        var tally = running(100, "2026-12-23T10:00:00+08:00")
        tally.begin(sample(400, "2026-12-25T14:00:00+08:00"), calendar: calendar)
        // The 24th was not watched at all, so it has no entry rather than a zero.
        #expect(tally.days == ["2026-12-25": .init()])
    }

    @Test func restartInTheMorningCountsFromTheNewZero() {
        let morning = Self.date("2026-12-25T09:00:00+08:00")
        var clean = running(100, "2026-12-24T18:00:00+08:00")
        clean.record(sample(110, "2026-12-24T18:00:30+08:00"), calendar: calendar)
        clean.begin(sample(20, "2026-12-25T09:01:00+08:00", start: morning), calendar: calendar)
        #expect(clean.days == ["2026-12-24": .init(count: 10), "2026-12-25": .init(count: 20)])

        // A reading above the old one must not be mistaken for the same counter.
        var quit = running(100, "2026-12-24T12:00:00+08:00")
        quit.begin(sample(150, "2026-12-25T09:01:00+08:00", start: morning), calendar: calendar)
        #expect(quit.days == ["2026-12-25": .init(count: 150)])
    }

    @Test func counterFromAnEarlierDayIsNotCreditedToToday() {
        var tally = running(100, "2026-12-22T12:00:00+08:00")
        tally.begin(sample(7_000, "2026-12-25T09:01:00+08:00", start: Self.date("2026-12-23T09:00:00+08:00")),
                    calendar: calendar)
        #expect(tally.days["2026-12-25"] == .init(count: 0))
    }

    @Test func switchingOffForgetsTheReading() {
        var tally = running(100, "2026-12-25T10:00:00+08:00")
        tally.end(sample(130, "2026-12-25T10:00:40+08:00"), calendar: calendar)
        #expect(tally.checkpoint == nil)
        #expect(tally.days == ["2026-12-25": .init(count: 30)])
        tally.begin(sample(9_000, "2026-12-26T10:00:00+08:00"), calendar: calendar)
        #expect(tally.days["2026-12-26"] == .init(count: 0))
    }

    // MARK: - Grid

    @Test func gridRunsSundayToTodayAndKeepsUnrecordedDaysApart() throws {
        var tally = KeystrokeTally()
        tally.days = ["2026-12-25": .init(count: 8_000), "2026-12-24": .init(count: 0),
                      "2026-12-23": .init(count: 1)]
        let now = Self.date("2026-12-25T15:00:00+08:00") // a Friday
        let grid = tally.grid(weeks: 26, today: now, calendar: calendar)
        #expect(grid.count == 26)
        #expect(grid.dropLast().allSatisfy { $0.count == 7 })
        let week = try #require(grid.last)
        #expect(week.count == 6)
        #expect(calendar.component(.weekday, from: week[0].date) == 1)
        #expect(week[5].level == 4)
        #expect(week[4].day == .init() && week[4].level == 0)
        #expect(week[3].level == 1)
        #expect(week[2].day == nil)
        #expect(KeystrokeTally.describe(week[5], calendar: calendar) == "2026年12月25日 周五：8,000 次")
        #expect(KeystrokeTally.describe(week[3], calendar: calendar) == "2026年12月23日 周三：1 次")
        #expect(KeystrokeTally.describe(week[2], calendar: calendar) == "2026年12月22日 周二：没有记录")
    }

    @Test @MainActor func hoverIncludesGapsBetweenDays() throws {
        let now = Self.date("2026-12-25T15:00:00+08:00") // Friday
        let columns = KeystrokeTally().grid(weeks: KeystrokeGridView.weeks, today: now, calendar: calendar)
        let top = KeystrokeGridView.top
        let pitch = KeystrokeGridView.pitch
        let side = KeystrokeGridView.cell
        let size = KeystrokeGridView.size
        func day(_ x: CGFloat, _ y: CGFloat) -> KeystrokeTally.Cell? {
            KeystrokeGridView.hit(at: NSPoint(x: x, y: y), columns: columns)?.cell
        }

        #expect(day(0, top) == columns[0][0])
        #expect(day(0, size.height - 0.5) == columns[0][6])
        #expect(day(-0.5, top) == nil)
        #expect(day(1, top - 0.5) == nil) // month labels
        #expect(day(side, top) == columns[0][0]) // between columns
        #expect(day(1, top + side) == columns[0][0]) // between rows
        #expect(day(0, size.height) == nil)
        #expect(day(size.width, top) == nil)
        #expect(day(size.width - 1, top + 6 * pitch) == nil) // tomorrow

        let point = NSPoint(x: size.width - 0.5, y: top + 5 * pitch + side - 0.5)
        let hit = try #require(KeystrokeGridView.hit(at: point, columns: columns))
        #expect(hit.cell == columns.last?.last)
        #expect(hit.rect == NSRect(x: size.width - side, y: top + 5 * pitch, width: side, height: side))
    }

    @Test @MainActor func hoverDescriptionTracksRefreshedCounts() {
        let grid = KeystrokeGridView(emptyFill: .clear, outline: .clear)
        let now = Self.date("2026-12-25T15:00:00+08:00")
        let point = NSPoint(x: 5, y: KeystrokeGridView.top + 5 * KeystrokeGridView.pitch + 5)
        var tally = KeystrokeTally()
        func refresh() -> String? {
            grid.show(tally.grid(weeks: 1, today: now, calendar: calendar), calendar: calendar)
            return grid.description(at: point)
        }
        #expect(refresh() == "2026年12月25日 周五：没有记录")
        tally.days["2026-12-25"] = .init(count: 0)
        #expect(refresh() == "2026年12月25日 周五：0 次")
        tally.days["2026-12-25"] = .init(count: 8_000)
        #expect(refresh() == "2026年12月25日 周五：8,000 次")
    }

    @Test @MainActor func hoverStaysOnTheScreenContainingTheCell() {
        let screen = NSRect(x: -1440, y: 40, width: 1440, height: 860)
        let size = NSSize(width: 210, height: 28)
        let left = NSRect(x: screen.minX, y: screen.minY, width: 14, height: 14)
        let above = KeystrokeGridView.hoverFrame(for: left, size: size, in: screen)
        #expect(screen.contains(above))
        #expect(above.size == size)
        #expect(above.minX <= left.maxX)
        #expect(above.minY >= left.maxY)

        let right = NSRect(x: screen.maxX - 14, y: screen.maxY - 14, width: 14, height: 14)
        let below = KeystrokeGridView.hoverFrame(for: right, size: size, in: screen)
        #expect(screen.contains(below))
        #expect(below.size == size)
        #expect(below.maxX >= right.minX)
        #expect(below.maxY <= right.minY)
    }

    @Test func summaryCoversTheDaysInTheGraph() throws {
        let now = Self.date("2026-12-25T00:10:00+08:00")
        var tally = KeystrokeTally()
        #expect(KeystrokeTally.summary(of: tally.grid(weeks: 53, today: now, calendar: calendar).flatMap { $0 }) == .init())

        // Today has only just begun; most days were not counted, the 10th was idle.
        tally.days = ["2026-12-25": .init(count: 0), "2026-12-24": .init(count: 300), "2026-12-23": .init(count: 100),
                      "2026-12-12": .init(count: 10), "2026-12-11": .init(count: 20), "2026-12-10": .init(count: 0),
                      "2026-03-03": .init(count: 5), "2026-03-02": .init(count: 5), "2026-03-01": .init(count: 5),
                      "2024-01-01": .init(count: 9_999)]
        var cells = tally.grid(weeks: 53, today: now, calendar: calendar).flatMap { $0 }
        var summary = KeystrokeTally.summary(of: cells)
        #expect(summary.today == .init(count: 0))
        #expect(summary.yesterday == .init(count: 300))
        #expect(summary.lastWeek == .init(count: 400, recordedDays: 3))
        #expect(summary.lastMonth == .init(count: 430, recordedDays: 6))
        #expect(summary.year == .init(count: 445, recordedDays: 9))
        #expect(summary.average == 56) // 445 over the 8 recorded days before today
        #expect(try #require(summary.busiest).day == .init(count: 300))
        #expect(summary.streak == 2)
        #expect(summary.longestStreak == 3)

        tally.days["2026-12-25"] = .init(count: 1)
        cells = tally.grid(weeks: 53, today: now, calendar: calendar).flatMap { $0 }
        summary = KeystrokeTally.summary(of: cells)
        #expect(summary.streak == 3)
        #expect(summary.average == 56)
    }

    @Test func levelsScaleWithTheBusiestDay() {
        #expect([0, 1, 1_000, 1_001, 4_000].map { KeystrokeTally.level($0, busiest: 300) } == [0, 1, 1, 2, 4])
        #expect([5_000, 5_001, 20_000].map { KeystrokeTally.level($0, busiest: 20_000) } == [1, 2, 4])
    }

    // MARK: - Storage and wiring

    @Test func fileIsPrivateAndHoldsOnlyDailyTotals() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeystrokeStore(fileURL: directory.appendingPathComponent("keystrokes.json"))
        #expect(store.load() == KeystrokeTally())
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        var tally = running(100, "2026-12-25T10:00:00+08:00")
        tally.record(sample(130, "2026-12-25T10:01:00+08:00"), calendar: calendar)
        try store.save(tally)
        #expect(store.load() == tally)
        let mode = { (path: String) in
            try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        }
        #expect(try mode(directory.path) == 0o700)
        #expect(try mode(store.fileURL.path) == 0o600)

        try Data("not json".utf8).write(to: store.fileURL)
        #expect(store.load() == KeystrokeTally())
        #expect(try String(contentsOf: directory.appendingPathComponent("keystrokes.unreadable.json"), encoding: .utf8) == "not json")
    }

    /// Files written before 2026-12-28 also carry `incomplete` and `sessionEnded`.
    @Test func olderFileKeepsItsCounts() throws {
        let json = #"{"version":1,"days":{"2026-12-25":{"count":1234,"incomplete":true}},"checkpoint":{"reading":9,"date":0,"day":"2026-12-25","sessionEnded":true}}"#
        let tally = try JSONDecoder().decode(KeystrokeTally.self, from: Data(json.utf8))
        #expect(tally.days == ["2026-12-25": .init(count: 1_234)])
        #expect(tally.checkpoint?.reading == 9)
    }

    @Test @MainActor func counterWritesNothingUntilSwitchedOnAndResumesAfterRelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeystrokeStore(fileURL: directory.appendingPathComponent("keystrokes.json"))
        var reading: UInt32 = 700
        let start = Date().addingTimeInterval(-3_600)
        let read = { KeystrokeTally.Sample(reading: reading, date: Date(), counterStart: start) }

        let first = KeystrokeCounter(store: store, read: read)
        first.setEnabled(false)
        #expect(first.current() == KeystrokeTally())
        first.suspend()
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        first.setEnabled(true)
        reading += 25
        #expect(first.current().days.values.reduce(0) { $0 + $1.count } == 25)
        first.suspend()
        reading += 5
        let second = KeystrokeCounter(store: store, read: read)
        second.setEnabled(true)
        #expect(second.current().days.values.reduce(0) { $0 + $1.count } == 30)
        second.setEnabled(false)
        reading += 1_000
        #expect(second.current().days.values.reduce(0) { $0 + $1.count } == 30)
        #expect(store.load().checkpoint == nil)
    }

    @Test @MainActor func modifierPressesAddToTheDayAndSurviveARelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = KeystrokeStore(fileURL: directory.appendingPathComponent("keystrokes.json"))
        let read = { KeystrokeTally.Sample(reading: 1_000, date: Date(), counterStart: Date(timeIntervalSince1970: 0)) }
        let counter = KeystrokeCounter(store: store, read: read)
        counter.countPress()
        #expect(counter.current() == KeystrokeTally())
        counter.setEnabled(true)
        counter.countPress()
        counter.countPress()
        #expect(counter.current().days.values.reduce(0) { $0 + $1.count } == 2)
        #expect(store.load().days.values.reduce(0) { $0 + $1.count } == 2)
        counter.setEnabled(false)
        counter.countPress()
        #expect(counter.current().days.values.reduce(0) { $0 + $1.count } == 2)
    }

    // MARK: - Modifier and media keys

    /// Which of the events, a moment apart, count as a press.
    private func presses(_ events: [(key: UInt16, flags: NSEvent.ModifierFlags)]) -> [Bool] {
        var keys = ModifierKeyPresses()
        return events.enumerated().map { index, event in
            keys.flagsChanged(key: event.key, flags: event.flags, timestamp: Double(index))
        }
    }

    @Test func modifierCountsOnPressNotRelease() {
        #expect(presses([(55, .command), (55, []), (63, .function), (63, [])]) == [true, false, true, false])
    }

    @Test func bothSidesOfAModifierCountSeparately() {
        #expect(presses([(56, .shift), (60, .shift), (56, .shift), (56, .shift), (56, .shift), (60, [])])
            == [true, true, false, true, false, false])
    }

    @Test func modifierSeenByBothMonitorsCountsOnce() {
        var keys = ModifierKeyPresses()
        let counted = [1.0, 1.0, 2.0].map { time in
            keys.flagsChanged(key: 55, flags: time == 1 ? .command : [], timestamp: time)
        }
        #expect(counted == [true, false, false])
    }

    @Test func missedReleaseDoesNotSwallowTheNextPress() {
        #expect(presses([(55, .command), (56, .shift), (55, [.command, .shift])]) == [true, true, true])
    }

    @Test func capsLockCountsOncePerPress() {
        #expect(presses([(57, .capsLock), (57, .capsLock), (57, []), (57, [])]) == [true, false, true, false])
    }

    @Test func heldVolumeKeyCountsOnce() {
        var keys = ModifierKeyPresses()
        // Volume up pressed, repeated, released, pressed again; then brightness up.
        let counted = [0x0A00, 0x0A01, 0x0B00, 0x0A00, 0x2_0A00].map { keys.mediaKey(data1: $0) }
        #expect(counted == [true, false, false, true, true])
    }

    @Test func settingDefaultsOffAndPersists() throws {
        #expect(!NativeSettings().keystrokeStatsEnabled)
        #expect(try !JSONDecoder().decode(NativeSettings.self, from: Data("{}".utf8)).keystrokeStatsEnabled)
        let data = try JSONEncoder().encode(NativeSettings(keystrokeStatsEnabled: true))
        #expect(try JSONDecoder().decode(NativeSettings.self, from: data).keystrokeStatsEnabled)
    }

    @Test @MainActor func menuShowsTodayOnlyWhileCounting() {
        let delegate = CaptureAppDelegate()
        let menu = delegate.makeStatusMenu(includeUpdates: true)
        let before = menu.items.map(\.title)
        delegate.refreshKeystrokeItem(menu, title: "今天敲键 1,234 次")
        delegate.refreshKeystrokeItem(menu, title: "今天敲键 1,235 次")
        #expect(menu.items.map(\.title) == Array(before[..<3]) + ["今天敲键 1,235 次"] + Array(before[3...]))
        delegate.refreshKeystrokeItem(menu, title: nil)
        #expect(menu.items.map(\.title) == before)
    }

    @Test @MainActor func settingsPageTogglesAndDrawsTheGrid() throws {
        func find<T: NSView>(_ type: T.Type, in view: NSView, where match: (T) -> Bool = { _ in true }) -> T? {
            if let hit = view as? T, match(hit) { return hit }
            for subview in view.subviews {
                if let hit = find(type, in: subview, where: match) { return hit }
            }
            return nil
        }
        let panel = SettingsPanel(settings: NativeSettings())
        var applied: [Bool] = []
        panel.onApply = { applied.append($0.keystrokeStatsEnabled) }
        let calendar = KeystrokeCounter.calendar
        var tally = KeystrokeTally()
        tally.days[KeystrokeTally.dayKey(Date(), calendar)] = .init(count: 1_234)
        panel.keystrokeProvider = { tally }
        let window = try #require(panel.window)
        #expect(window.frame.width == 680)
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        panel.selectKeystrokesSection()

        let root = try #require(window.contentView)
        root.layoutSubtreeIfNeeded()
        #expect(NSPoint(x: window.frame.minX, y: window.frame.maxY) == topLeft)
        let toggle = try #require(find(NSSwitch.self, in: root) { $0.accessibilityIdentifier() == "keystrokes.switch" })
        #expect(toggle.state == .off)
        toggle.performClick(nil)
        #expect(applied == [true])
        #expect(find(NSTextField.self, in: root) { $0.stringValue == "1,234 次（过去一年）" } != nil)

        let grid = try #require(find(KeystrokeGridView.self, in: root))
        let row = calendar.component(.weekday, from: Date()) - 1
        let today = NSPoint(x: 52 * KeystrokeGridView.pitch + 5,
                            y: KeystrokeGridView.top + CGFloat(row) * KeystrokeGridView.pitch + 5)
        // Opens on the latest week, with the start of the year scrolled away.
        #expect(window.frame.width == 680)
        #expect(grid.visibleRect.contains(today))
        #expect(grid.visibleRect.minX > 0)
        #expect(grid.description(at: today)?.contains("：1,234 次") == true)
        #expect(grid.description(at: NSPoint(x: 2, y: 2)) == nil) // the month names

        let hosted = SettingsPanel(settings: NativeSettings(), isHosted: true)
        #expect(find(KeystrokeGridView.self, in: try #require(hosted.window?.contentView)) == nil)
    }

    // MARK: - The real counter

    /// Runs against the actual window server.
    @Test func systemCounterOnlyGoesUp() {
        let first = KeystrokeCounter.systemSample()
        let second = KeystrokeCounter.systemSample()
        #expect(second.reading >= first.reading)
        #expect(first.counterStart == second.counterStart)
        if let start = first.counterStart { #expect(start < Date()) }
    }
}
