import AppKit
import CoreGraphics
import SuperCapture

/// How many keys were pressed on each day, worked out from a running total.
///
/// The system only offers "key presses since the window server started", so a day's
/// number is the sum of differences between readings. Whenever a difference cannot
/// be pinned to one calendar day (SuperTools was not running across midnight), it is
/// left out rather than guessed.
struct KeystrokeTally: Codable, Equatable {
    struct Day: Codable, Equatable {
        var count = 0
    }

    /// The last reading that has been accounted for. Kept on disk so a relaunch
    /// (an update, for example) can pick up the presses made in between.
    struct Checkpoint: Codable, Equatable {
        var reading: UInt32
        var date: Date
        var day: String
        /// When the counter behind `reading` started from zero.
        var counterStart: Date?
    }

    struct Sample {
        var reading: UInt32
        var date: Date
        var counterStart: Date?
    }

    /// Readings normally arrive once a minute, so a difference this short that
    /// straddles midnight is off by seconds at most.
    static let shortGap: TimeInterval = 120

    var version = 1
    var days: [String: Day] = [:]
    var checkpoint: Checkpoint?

    static func dayKey(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: - Readings

    /// Counting starts: either switched on just now, or SuperTools was launched.
    mutating func begin(_ sample: Sample, calendar: Calendar) {
        let today = Self.dayKey(sample.date, calendar)
        defer { setCheckpoint(sample, day: today) }
        // Just switched on: what the counter already holds is from before that
        // and is none of our business.
        guard let last = checkpoint else { return }
        if let before = last.counterStart, let now = sample.counterStart,
           abs(before.timeIntervalSince(now)) < 1, sample.reading >= last.reading {
            // Same counter: the difference is exactly what was typed while away.
            if last.day == today { add(Int(sample.reading - last.reading), to: today) }
            return
        }
        // The Mac restarted or the user logged in again, so the counter is new.
        if let start = sample.counterStart, start > last.date, Self.dayKey(start, calendar) == today {
            add(Int(sample.reading), to: today)
        }
    }

    /// A reading while SuperTools keeps running. `slept` says the Mac was asleep
    /// since the last one, so whatever was typed was typed after it woke up.
    mutating func record(_ sample: Sample, calendar: Calendar, slept: Bool = false) {
        guard let last = checkpoint else { return }
        let today = Self.dayKey(sample.date, calendar)
        defer { setCheckpoint(sample, day: today) }
        // Not expected while the app lives, but a counter that went back has
        // restarted, so its whole value is new.
        let typed = Int(sample.reading >= last.reading ? sample.reading - last.reading : sample.reading)
        guard typed > 0, last.day != today, !slept else {
            add(typed, to: today)
            return
        }
        guard abs(sample.date.timeIntervalSince(last.date)) <= Self.shortGap else { return }
        let midnight = calendar.startOfDay(for: sample.date)
        let beforeMidnight = midnight.timeIntervalSince(last.date)
        let afterMidnight = sample.date.timeIntervalSince(midnight)
        // `beforeMidnight` is negative when only the time zone changed the date.
        add(typed, to: beforeMidnight > 0 && beforeMidnight >= afterMidnight ? last.day : today)
    }

    /// One press seen as it happened, of a key the system total leaves out.
    mutating func press(at date: Date, calendar: Calendar) {
        guard checkpoint != nil else { return }
        add(1, to: Self.dayKey(date, calendar))
    }

    /// Move past presses that are not the user's, made while another account was
    /// using the Mac.
    mutating func skip(to sample: Sample, calendar: Calendar) {
        guard checkpoint != nil else { return }
        setCheckpoint(sample, day: Self.dayKey(sample.date, calendar))
    }

    /// Switched off. The rest of the day goes uncounted.
    mutating func end(_ sample: Sample, calendar: Calendar) {
        guard checkpoint != nil else { return }
        record(sample, calendar: calendar)
        checkpoint = nil
    }

    private mutating func setCheckpoint(_ sample: Sample, day: String) {
        // A day the app was watching is on record even when nothing was typed;
        // that is what tells it apart from a day nobody counted.
        add(0, to: day)
        checkpoint = Checkpoint(reading: sample.reading, date: sample.date, day: day,
                                counterStart: sample.counterStart)
    }

    private mutating func add(_ count: Int, to day: String) { days[day, default: Day()].count += count }

    // MARK: - Contribution grid

    struct Cell: Equatable {
        let date: Date
        /// `nil` when nothing was recorded on that day.
        let day: Day?
        /// 0 (nothing typed) to 4 (busiest).
        let level: Int
    }

    /// The scale never tops out below this, so a first afternoon of light typing
    /// does not get the darkest square.
    static let smallestFullScale = 4000

    static func level(_ count: Int, busiest: Int) -> Int {
        guard count > 0 else { return 0 }
        let scale = max(busiest, smallestFullScale)
        return min(4, (count * 4 + scale - 1) / scale)
    }

    /// Columns of weeks, oldest first, each Sunday to Saturday like GitHub's graph.
    /// The last column stops at today.
    func grid(weeks: Int, today: Date, calendar: Calendar) -> [[Cell]] {
        let start = calendar.startOfDay(for: today)
        let weekday = calendar.component(.weekday, from: start) - 1
        let dates = (0..<((weeks - 1) * 7 + weekday + 1)).reversed().compactMap {
            calendar.date(byAdding: .day, value: -$0, to: start)
        }
        let recorded = dates.map { days[Self.dayKey($0, calendar)] }
        let busiest = recorded.compactMap { $0?.count }.max() ?? 0
        let cells = zip(dates, recorded).map { date, day in
            Cell(date: date, day: day, level: Self.level(day?.count ?? 0, busiest: busiest))
        }
        return stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<min($0 + 7, cells.count)]) }
    }

    // MARK: - Summary

    /// The figures above the graph. All of them cover exactly the days it draws.
    struct Summary: Equatable {
        struct Span: Equatable {
            var count = 0
            /// Days on record, including those with no typing.
            var recordedDays = 0
        }

        var today: Day?
        var yesterday: Day?
        var lastWeek = Span()
        var lastMonth = Span()
        var year = Span()
        /// Per recorded day before today, which is not over yet.
        var average: Int?
        var busiest: Cell?
        /// Days in a row with typing. A day that has only just begun does not end it.
        var streak = 0
        var longestStreak = 0
    }

    /// `cells` are consecutive days, the last one being today.
    static func summary(of cells: [Cell]) -> Summary {
        func span(_ cells: some Sequence<Cell>) -> Summary.Span {
            let recorded = cells.compactMap(\.day)
            return .init(count: recorded.reduce(0) { $0 + $1.count }, recordedDays: recorded.count)
        }
        func isActive(_ cell: Cell) -> Bool { (cell.day?.count ?? 0) > 0 }

        var summary = Summary()
        let past = cells.dropLast()
        summary.today = cells.last?.day
        summary.yesterday = past.last?.day
        summary.lastWeek = span(cells.suffix(7))
        summary.lastMonth = span(cells.suffix(30))
        summary.year = span(cells)
        let before = span(past)
        if before.recordedDays > 0 {
            summary.average = Int((Double(before.count) / Double(before.recordedDays)).rounded())
        }
        summary.busiest = cells.filter(isActive).max { ($0.day?.count ?? 0) < ($1.day?.count ?? 0) }

        var run = 0
        for cell in cells {
            run = isActive(cell) ? run + 1 : 0
            summary.longestStreak = max(summary.longestStreak, run)
        }
        let upToNow = cells.last.map(isActive) == true ? cells[...] : past
        summary.streak = upToNow.reversed().prefix(while: isActive).count
        return summary
    }

    // MARK: - Wording

    static func number(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    static func countText(_ day: Day) -> String { "\(number(day.count)) 次" }

    func todayText(_ now: Date, calendar: Calendar) -> String {
        guard let day = days[Self.dayKey(now, calendar)] else { return "今天没有记录" }
        return "今天敲键 \(Self.countText(day))"
    }

    static func shortDateText(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.month, .day, .weekday], from: date)
        let weekday = ["日", "一", "二", "三", "四", "五", "六"][(parts.weekday ?? 1) - 1]
        return "\(parts.month ?? 0)月\(parts.day ?? 0)日 周\(weekday)"
    }

    static func describe(_ cell: Cell, calendar: Calendar) -> String {
        let date = "\(calendar.component(.year, from: cell.date))年" + shortDateText(cell.date, calendar: calendar)
        guard let day = cell.day else { return "\(date)：没有记录" }
        return "\(date)：\(countText(day))"
    }
}

/// `keystrokes.json`: one total per day, next to `settings.json` and nowhere else.
struct KeystrokeStore {
    let fileURL: URL

    init(fileURL: URL) { self.fileURL = fileURL }

    init() throws {
        fileURL = try SettingsStore.defaultURL().deletingLastPathComponent()
            .appendingPathComponent("keystrokes.json")
    }

    func load() -> KeystrokeTally {
        guard let data = try? Data(contentsOf: fileURL) else { return KeystrokeTally() }
        do {
            return try JSONDecoder().decode(KeystrokeTally.self, from: data)
        } catch {
            // Keep what cannot be read: the next save would overwrite the only copy.
            let aside = fileURL.deletingPathExtension().appendingPathExtension("unreadable.json")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            Diagnostics.log("keystrokes: unreadable file moved to \(aside.lastPathComponent)")
            return KeystrokeTally()
        }
    }

    func save(_ tally: KeystrokeTally) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(tally).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

/// Reads the system's key-press total once a minute while the switch is on.
///
/// That total never says which key it was and needs no permission. The system
/// counts key-down events at the hardware level, so the Command+V that
/// `PasteSynthesizer` posts to the session is not in the total (software that posts
/// at `cghidEventTap` is). Auto-repeat is not in it either, and neither are modifiers
/// and the volume/brightness keys: `ModifierKeyMonitor` adds those as they are
/// pressed, so only while SuperTools is running.
@MainActor
final class KeystrokeCounter {
    private static let interval: TimeInterval = 60

    private let store: KeystrokeStore
    private let read: () -> KeystrokeTally.Sample
    private var tally: KeystrokeTally
    private var timer: Timer?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var slept = false
    private var switchedOut = false
    /// Presses added since the last save.
    private var unsaved = false
    private let modifierKeys = ModifierKeyMonitor()
    private(set) var isRunning = false

    /// Called after each timed reading so an open window can follow along.
    var onChange: (() -> Void)?

    init(store: KeystrokeStore, read: @escaping () -> KeystrokeTally.Sample = KeystrokeCounter.systemSample) {
        self.store = store
        self.read = read
        tally = store.load()
    }

    /// Local calendar days, whatever calendar the user displays dates in.
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        return calendar
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isRunning else { return }
        if enabled {
            isRunning = true
            tally.begin(read(), calendar: Self.calendar)
            save()
            observe()
            modifierKeys.start { [weak self] in self?.countPress() }
            let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            tally.end(read(), calendar: Self.calendar)
            save()
            tearDown()
        }
        Diagnostics.log("keystrokes: counting=\(enabled)")
    }

    /// The app is quitting with the switch still on: keep the checkpoint so the
    /// next launch can continue from it.
    func suspend() {
        guard isRunning else { return }
        sample()
        tearDown()
    }

    /// The tally including everything typed up to now.
    func current() -> KeystrokeTally {
        if isRunning { sample() }
        return tally
    }

    private func tick() {
        sample()
        onChange?()
    }

    /// A modifier or media key went down. Written to disk with the next reading.
    func countPress(at date: Date = Date()) {
        guard isRunning, !switchedOut else { return }
        tally.press(at: date, calendar: Self.calendar)
        unsaved = true
    }

    private func sample() {
        let before = tally
        let now = read()
        if switchedOut {
            tally.skip(to: now, calendar: Self.calendar)
        } else {
            tally.record(now, calendar: Self.calendar, slept: slept)
        }
        // An idle minute only moves the checkpoint's time; not worth a write.
        if unsaved || tally.days != before.days || tally.checkpoint?.reading != before.checkpoint?.reading {
            save()
        }
    }

    private func save() {
        do {
            try store.save(tally)
            unsaved = false
        }
        catch { Diagnostics.log("keystrokes: save failed — \(error.localizedDescription)") }
    }

    // MARK: - System events

    private func observe() {
        let workspace = NSWorkspace.shared.notificationCenter
        on(workspace, NSWorkspace.willSleepNotification) { $0.sample(); $0.slept = true }
        on(workspace, NSWorkspace.didWakeNotification) { $0.sample(); $0.slept = false }
        // Fast user switching: the hardware total also covers the other account.
        on(workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.sample(); $0.switchedOut = true }
        on(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.sample(); $0.switchedOut = false }
        on(workspace, NSWorkspace.willPowerOffNotification) { $0.sample() }
        on(.default, .NSCalendarDayChanged) { $0.tick() }
        on(.default, .NSSystemTimeZoneDidChange) { $0.tick() }
    }

    private func on(_ center: NotificationCenter, _ name: Notification.Name,
                    _ action: @escaping @MainActor (KeystrokeCounter) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append((center, token))
    }

    private func tearDown() {
        modifierKeys.stop()
        timer?.invalidate()
        timer = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
        slept = false
        switchedOut = false
        isRunning = false
    }

    // MARK: - The system counter

    nonisolated static func systemSample() -> KeystrokeTally.Sample {
        // `hidSystemState` holds hardware events only; `combinedSessionState`
        // would add keys that programs synthesise.
        KeystrokeTally.Sample(reading: CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown),
                              date: Date(), counterStart: windowServerStart)
    }

    /// The counter restarts with the window server. That process cannot be replaced
    /// under a running app, so one lookup per launch is enough.
    nonisolated static let windowServerStart: Date? = {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0 else { return nil }
        // Processes may appear between the two calls.
        let stride = MemoryLayout<kinfo_proc>.stride
        var processes = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 64)
        size = processes.count * stride
        guard sysctl(&name, 3, &processes, &size, nil, 0) == 0 else { return nil }
        for process in processes.prefix(size / stride) {
            let command = withUnsafeBytes(of: process.kp_proc.p_comm) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard command == "WindowServer" else { continue }
            let started = process.kp_proc.p_un.__p_starttime
            return Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
        }
        return nil
    }()
}
