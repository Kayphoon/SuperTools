import AppKit
import Foundation
import SuperCapture

/// What the settings page shows about the feature.
struct ProtectionOverrideState: Equatable {
    enum Phase: Equatable {
        case off
        case working
        case active
        /// macOS does not let SuperTools use one of the two locations.
        case needsAccess
        case unknownFormat
        case backupUnusable
        case restoring
        /// The switch is off but the original settings are not all back.
        case restoreFailed
    }

    var availability: OverrideAvailability
    var phase: Phase = .off
    /// Last look at the menu bar. `nil`: not looked yet, or no way to tell.
    var isIconGone: Bool?

    /// The switch must stay usable while something is left to put back.
    var canToggle: Bool { availability == .available || phase != .off }
}

/// Hides the capsule and fallback icon macOS 27.3 shows while an app uses System
/// & App Protection Override. Lives on the main thread and does its work on
/// `queue`; the icon has a queue of its own in `FallbackIconKeeper`.
///
/// While the feature is off nothing is running, and none of the protected files
/// is even looked at.
@MainActor
final class ProtectionOverrideController {
    enum Preparation: Equatable {
        /// SuperTools can use both locations.
        case ready
        case cancelled
        case failed(OverrideSettingsEditor.Failure)
    }

    /// SuperTools uses the same permission for menu capture and pasting, so it can
    /// have a capsule of its own before macOS lists it.
    nonisolated static let ownID = SettingsStore.bundleIdentifier

    var onChange: ((ProtectionOverrideState) -> Void)?
    private(set) var state: ProtectionOverrideState { didSet { if state != oldValue { onChange?(state) } } }

    private var isEnabled = false
    private let editor: OverrideSettingsEditor
    private let queue = DispatchQueue(label: "com.supertools.override", qos: .utility)
    private var keeper: FallbackIconKeeper?
    private var stream: OverrideLogStream?
    private var observer: OverrideClientObserver?
    private var checkTimer: Timer?
    private var notificationTokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var didRestoreBookmarks = false
    private var isPassScheduled = false
    /// Bumped on every start and stop, so late results of an earlier run are dropped.
    private var run = 0

    static let checkInterval: TimeInterval = 60

    init(editor: OverrideSettingsEditor, availability: OverrideAvailability = .current) {
        self.editor = editor
        state = ProtectionOverrideState(availability: availability)
    }

    convenience init() throws {
        self.init(editor: OverrideSettingsEditor(preferences: SystemOverridePreferences(), store: try OverrideBackupStore()))
    }

    // MARK: - Turning on

    /// Asks for whatever access is missing, one panel at a time. Changes nothing yet.
    func prepare() async -> Preparation {
        // Putting settings back works without the private function.
        guard state.availability == .available || state.phase != .off else { return .failed(.unknownFormat) }
        restoreBookmarksOnce()
        for location in OverrideFileAccess.Location.allCases {
            if await onQueue({ OverrideFileAccess.isUsable(location) }) { continue }
            guard await OverrideFileAccess.ask(for: location) else { return .cancelled }
            guard await onQueue({ OverrideFileAccess.isUsable(location) }) else { return .failed(.noAccess) }
        }
        let editor = self.editor
        let snapshot = await onQueue { Result { try editor.snapshot() } }
        switch snapshot {
        case .success:
            return .ready
        case .failure(let error):
            return .failed(error as? OverrideSettingsEditor.Failure ?? .unknownFormat)
        }
    }

    // MARK: - Applying settings

    /// Brings the Mac in line with the settings. Also the way back after a crash:
    /// a backup on disk while the switch is off means a restore is still owed.
    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if enabled {
            guard state.availability == .available, keeper == nil else { return }
            start()
        } else if keeper != nil || editor.hasBackup {
            stopAndRestore()
        }
    }

    /// "Try again" on the settings page, after access was granted anew.
    func retry() {
        if isEnabled {
            guard keeper != nil else { return setEnabled(true) }
            state.phase = .working
            keeper?.check(completion: iconCheckHandler())
            schedulePass(after: 0)
        } else if editor.hasBackup {
            stopAndRestore()
        }
    }

    private func start() {
        restoreBookmarksOnce()
        run += 1
        let run = self.run
        iconFailure = nil
        capsuleFailure = nil
        didFirstPass = false
        state.phase = .working
        state.isIconGone = nil
        Diagnostics.log("override: on")

        let keeper = FallbackIconKeeper(editor: editor, onPresence: { [weak self] presence in
            Task { @MainActor in self?.show(presence, run: run) }
        })
        self.keeper = keeper
        let stream = OverrideLogStream(onEvent: { [weak self, weak keeper] event in
            keeper?.handle(event)
            guard event == .liveActivityActive || event == .iconShownByOwner else { return }
            Task { @MainActor in self?.clientActivity(run: run) }
        }, onLost: { [weak keeper] in keeper?.streamLost() })
        self.stream = stream

        let observer = OverrideClientObserver { [weak self] in
            MainActor.assumeIsolated { self?.schedulePass(after: 0.1) }
        }
        observer.start()
        self.observer = observer

        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked"))
        let timer = Timer(timeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        timer.tolerance = Self.checkInterval / 6
        RunLoop.main.add(timer, forMode: .common)
        checkTimer = timer

        // After an earlier restore on the same queue has finished.
        let handler = iconCheckHandler()
        queue.async {
            keeper.start()
            stream.start()
            keeper.check(completion: handler)
        }
        // Hiding a capsule makes macOS put up the fallback icon. Give the log a moment
        // to attach, so that icon is caught before it is drawn.
        schedulePass(after: 1.5)
        // At login other items still join the menu bar, and macOS can be late to list apps.
        for delay in [5.0, 15, 30] {
            Self.after(delay) { [weak self] in
                guard let self, self.run == run else { return }
                self.check()
            }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let run = self.run
                for delay in [3.0, 8] {
                    Self.after(delay) { [weak self] in
                        guard let self, self.run == run else { return }
                        self.check()
                    }
                }
            }
        }
        notificationTokens.append((center, token))
    }

    /// Ends everything that watches. The returned work belongs on `queue`: a start
    /// that was requested just before may still be waiting there.
    private func stopWatching() -> (_ timeout: TimeInterval?) -> Void {
        run += 1
        isPassScheduled = false
        checkTimer?.invalidate()
        checkTimer = nil
        for (center, token) in notificationTokens { center.removeObserver(token) }
        notificationTokens = []
        observer?.stop()
        observer = nil
        let stream = self.stream
        self.stream = nil
        let keeper = self.keeper
        self.keeper = nil
        stream?.stop()
        keeper?.cancel()
        return { timeout in
            stream?.stop()
            keeper?.stop(timeout: timeout)
        }
    }

    private func stopAndRestore() {
        restoreBookmarksOnce()
        let finish = stopWatching()
        let run = self.run
        state.phase = .restoring
        state.isIconGone = nil
        let editor = self.editor
        queue.async {
            // However long it takes: a late write must not follow the restore.
            finish(nil)
            let result = Result { try editor.restore() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.run == run else { return }
                if case .success = result { self.state.phase = .off } else { self.state.phase = .restoreFailed }
            }
        }
    }

    /// Quitting keeps the indicators hidden, so an update or a restart does not
    /// bring them back; only the switch restores them. Ends all watching, leaves
    /// the icon not allowed and lets a restore in progress finish.
    func stopForTermination() {
        guard keeper != nil || state.phase == .restoring else { return }
        let finish = stopWatching()
        let done = DispatchSemaphore(value: 0)
        queue.async {
            finish(1.5)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 3)
    }

    // MARK: - Capsules

    private func clientActivity(run: Int) {
        guard run == self.run else { return }
        // macOS lists a new client a little after its capsule appears.
        schedulePass(after: 0.1)
        Self.after(1.5) { [weak self] in
            guard let self, self.run == run else { return }
            self.schedulePass(after: 0)
        }
    }

    private func check() {
        keeper?.check(completion: iconCheckHandler())
        schedulePass(after: 0)
    }

    /// Bursts of events share one pass.
    private func schedulePass(after delay: TimeInterval) {
        guard keeper != nil, !isPassScheduled else { return }
        isPassScheduled = true
        let run = self.run
        Self.after(delay) { [weak self] in
            guard let self, self.run == run else { return }
            self.isPassScheduled = false
            self.pass(run: run)
        }
    }

    private func pass(run: Int) {
        let editor = self.editor
        queue.async {
            let result = Result { try Self.hideAllCapsules(editor: editor) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.run == run else { return }
                self.show(result)
            }
        }
    }

    /// Hides the capsule of every app that uses Protection Override right now, and
    /// SuperTools' own. Nothing is shown again until the feature is turned off.
    nonisolated static func hideAllCapsules(editor: OverrideSettingsEditor,
                                            tapOwners: () -> [String] = OverrideClients.tapOwners) throws {
        let snapshot = try editor.snapshot()
        let clients = Set(snapshot.active).union(tapOwners()).union([ownID]).subtracting(snapshot.hidden)
        if !clients.isEmpty { try editor.hideCapsules(of: clients.sorted()) }
    }

    // MARK: - Results

    private var iconFailure: OverrideSettingsEditor.Failure?
    private var capsuleFailure: OverrideSettingsEditor.Failure?
    private var didFirstPass = false

    private func iconCheckHandler() -> (Result<Void, Error>) -> Void {
        let run = self.run
        return { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.run == run else { return }
                self.iconFailure = Self.failure(in: result)
                self.updatePhase()
            }
        }
    }

    private func show(_ result: Result<Void, Error>) {
        capsuleFailure = Self.failure(in: result)
        didFirstPass = true
        updatePhase()
    }

    private func show(_ presence: OverrideIconTracker.Presence, run: Int) {
        guard run == self.run else { return }
        switch presence {
        case .absent, .hidden: state.isIconGone = true
        case .visible: state.isIconGone = false
        case .unknown: state.isIconGone = nil
        }
    }

    private func updatePhase() {
        guard keeper != nil else { return }
        switch iconFailure ?? capsuleFailure {
        case nil: state.phase = didFirstPass ? .active : .working
        case .noAccess: state.phase = .needsAccess
        case .unknownFormat: state.phase = .unknownFormat
        case .backup: state.phase = .backupUnusable
        }
    }

    private nonisolated static func failure(in result: Result<Void, Error>) -> OverrideSettingsEditor.Failure? {
        guard case .failure(let error) = result else { return nil }
        return error as? OverrideSettingsEditor.Failure ?? .unknownFormat
    }

    // MARK: - Helpers

    private static func after(_ delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(body) }
    }

    private func restoreBookmarksOnce() {
        guard !didRestoreBookmarks else { return }
        didRestoreBookmarks = true
        OverrideFileAccess.restoreBookmarks()
    }

    private func onQueue<Value>(_ body: @escaping () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: body()) }
        }
    }
}
