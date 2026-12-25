import AppKit
import Foundation
import Testing
@testable import SuperTools

private let agent = OverrideTarget.agentID

/// The two preference files, in memory.
private final class FakePreferences: OverridePreferences {
    var domain: [String: Any]? = [:]
    var visibility: [OverrideVisibilityScope: OverrideBackup.Visibility] = [:]
    var tracked: Data?
    var isListReadable = true
    /// macOS can refuse the private function's write, or both ways.
    var savesRequests = true
    var savesDefaults = true
    private let lock = NSLock()
    private var writes: [Bool?] = []
    /// What each write made of the icon's entry. Read while a keeper works.
    var allowedWrites: [Bool?] {
        lock.lock()
        defer { lock.unlock() }
        return writes
    }
    var requests = 0

    init(hidden: [String]? = nil, tracked entries: [Any]? = nil) {
        if let hidden { domain?[OverrideTarget.hiddenClientsKey] = hidden }
        tracked = entries.flatMap { try? TrackedApplications.encode($0) }
    }

    var hidden: [String]? { domain?[OverrideTarget.hiddenClientsKey] as? [String] }
    var entries: [Any] { (try? TrackedApplications.decode(tracked)) ?? [] }

    func universalAccess() -> [String: Any]? { domain }

    func requestLiveActivity(hidden: Bool, clients: [String]) {
        requests += 1
        guard savesRequests else { return }
        let list = OverrideSettingsEditor.updated(self.hidden ?? [], clients: clients, hidden: hidden)
        domain?[OverrideTarget.hiddenClientsKey] = list
    }

    func writeHiddenClients(_ clients: [String]?) -> Bool {
        guard savesDefaults else { return false }
        domain?[OverrideTarget.hiddenClientsKey] = clients
        return true
    }

    func statusItemVisibility(_ scope: OverrideVisibilityScope) throws -> OverrideBackup.Visibility {
        visibility[scope] ?? .missing
    }

    func setStatusItemVisibility(_ value: OverrideBackup.Visibility, _ scope: OverrideVisibilityScope) -> Bool {
        visibility[scope] = value
        return true
    }

    func trackedApplications() throws -> Data? {
        guard isListReadable else { throw TrackedApplications.ListError.unavailable }
        return tracked
    }

    func writeTrackedApplications(_ data: Data) -> Bool {
        tracked = data
        let allowed = TrackedApplications.isAllowed(agent, in: entries)
        lock.lock()
        writes.append(allowed)
        lock.unlock()
        return true
    }
}

private func entry(_ id: String, allowed: Bool?, extra: [String: Any] = [:]) -> [Any] {
    var value = extra
    if let allowed { value["isAllowed"] = allowed }
    return [["bundle": ["_0": id]], value]
}

private func equal(_ a: [Any], _ b: [Any]) -> Bool { (a as NSArray).isEqual(to: b) }

private func withStore(_ body: (OverrideBackupStore) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(OverrideBackupStore(fileURL: directory.appendingPathComponent("backup.plist")))
}

// MARK: - Control Center's list

struct TrackedApplicationsTests {
    @Test func changesOnlyTheTargetEntry() throws {
        let other = entry("com.example.other", allowed: true, extra: ["future": ["a", 1]])
        let list = other + entry(agent, allowed: true, extra: ["location": "kept"])
        let updated = try TrackedApplications.setting(false, for: agent, in: list)
        #expect(equal(updated, other + entry(agent, allowed: false, extra: ["location": "kept"])))
        #expect(TrackedApplications.isAllowed(agent, in: updated) == false)
    }

    @Test func addsAMissingEntryAndRemovesItAgain() throws {
        let list = entry("com.example.other", allowed: false)
        let updated = try TrackedApplications.setting(true, for: agent, in: list)
        #expect(updated.count == 4)
        #expect(TrackedApplications.isAllowed(agent, in: updated) == true)
        #expect(try equal(TrackedApplications.restoring([], for: agent, in: updated), list))
    }

    @Test func handlesDuplicateEntriesTogether() throws {
        let list = entry(agent, allowed: true) + entry("com.example.other", allowed: true) + entry(agent, allowed: false)
        #expect(TrackedApplications.isAllowed(agent, in: list) == nil)
        let original = TrackedApplications.pairs(of: agent, in: list)
        let updated = try TrackedApplications.setting(false, for: agent, in: list)
        #expect(TrackedApplications.isAllowed(agent, in: updated) == false)
        #expect(try equal(TrackedApplications.restoring(original, for: agent, in: updated), list))
    }

    @Test func restoreKeepsWhatChangedSince() throws {
        let original = TrackedApplications.pairs(of: agent, in: entry(agent, allowed: true, extra: ["location": "old"]))
        let now = entry("com.example.new", allowed: false) + entry(agent, allowed: false, extra: ["location": "new"])
        let restored = try TrackedApplications.restoring(original, for: agent, in: now)
        #expect(equal(restored, entry("com.example.new", allowed: false) + entry(agent, allowed: true, extra: ["location": "new"])))
    }

    @Test func refusesUnknownShapes() throws {
        #expect(throws: TrackedApplications.ListError.self) { try TrackedApplications.decode(Data("nonsense".utf8)) }
        let odd = try TrackedApplications.encode(["only one"])
        #expect(throws: TrackedApplications.ListError.self) { try TrackedApplications.decode(odd) }
        let wrongValue: [Any] = [["bundle": ["_0": agent]], "text"]
        #expect(throws: TrackedApplications.ListError.self) {
            try TrackedApplications.setting(false, for: agent, in: wrongValue)
        }
        #expect(try TrackedApplications.decode(nil).isEmpty)
    }
}

// MARK: - Backup, change, restore

struct OverrideSettingsEditorTests {
    @Test func restoresEverythingAndLeavesOtherAppsAlone() throws {
        try withStore { store in
            let list = entry("com.example.other", allowed: true) + entry(agent, allowed: true)
            let preferences = FakePreferences(hidden: ["com.user.hidden"], tracked: list)
            preferences.visibility[.currentHost] = .value(true)
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)

            try editor.setLiveActivity(hidden: true, clients: ["a", "b"])
            try editor.turnOffIcon(leaveAllowed: false)
            #expect(preferences.hidden == ["com.user.hidden", "a", "b"])
            #expect(preferences.visibility == [.currentHost: .value(false), .anyHost: .value(false)])
            #expect(TrackedApplications.isAllowed(agent, in: preferences.entries) == false)
            #expect(store.exists)

            // Another app's entry changes while the feature is on.
            preferences.domain?[OverrideTarget.hiddenClientsKey] = ["com.user.hidden", "a", "b", "com.user.later"]
            try editor.restore()
            #expect(preferences.hidden == ["com.user.hidden", "com.user.later"])
            #expect(preferences.visibility == [.currentHost: .value(true), .anyHost: .missing])
            #expect(equal(preferences.entries, list))
            #expect(!store.exists)
        }
    }

    @Test func aSecondRunNeverReplacesTheOriginals() throws {
        try withStore { store in
            let preferences = FakePreferences(hidden: ["mine"], tracked: entry(agent, allowed: true))
            // Each round is a fresh process: after a crash, an update or a second switch-on.
            for round in ["a", "b", "c"] {
                let editor = OverrideSettingsEditor(preferences: preferences, store: store)
                try editor.setLiveActivity(hidden: true, clients: ["mine", "a", round])
                try editor.turnOffIcon(leaveAllowed: false)
                #expect(editor.setIconAllowed(true))
                #expect(editor.setIconAllowed(false))
            }
            let backup = try store.load()
            #expect(backup.liveActivityHidden == ["a": false, "b": false, "c": false])
            #expect(backup.originalHiddenClients == ["mine"])
            #expect(backup.visibility == [.currentHost: .missing, .anyHost: .missing])

            try OverrideSettingsEditor(preferences: preferences, store: store).restore()
            #expect(preferences.hidden == ["mine"])
            #expect(equal(preferences.entries, entry(agent, allowed: true)))
        }
    }

    @Test func leavesNoListBehindWhenThereWasNone() throws {
        try withStore { store in
            let preferences = FakePreferences()
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            try editor.setLiveActivity(hidden: true, clients: ["a"])
            #expect(preferences.hidden == ["a"])
            try editor.restore()
            #expect(preferences.domain?.keys.contains(OverrideTarget.hiddenClientsKey) == false)
        }
    }

    @Test func fallsBackWhenMacOSDoesNotSaveTheRequest() throws {
        try withStore { store in
            let preferences = FakePreferences(hidden: ["other"])
            preferences.savesRequests = false
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            let saved = try editor.setLiveActivity(hidden: true, clients: ["a"])
            #expect(saved == ["other", "a"])
            #expect(preferences.requests == 1)
        }
    }

    @Test func aRefusedChangeOwesNoRestore() throws {
        try withStore { store in
            let preferences = FakePreferences(hidden: ["other"])
            preferences.savesRequests = false
            preferences.savesDefaults = false
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            #expect(throws: OverrideSettingsEditor.Failure.noAccess) {
                try editor.setLiveActivity(hidden: true, clients: ["a"])
            }
            let owed = try store.load()
            #expect(owed.isEmpty)
            #expect(preferences.hidden == ["other"])
        }
    }

    @Test func anUnreadableListIsNeverWritten() throws {
        try withStore { store in
            let preferences = FakePreferences(tracked: entry("com.example.other", allowed: true))
            let before = preferences.tracked
            preferences.isListReadable = false
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            #expect(throws: OverrideSettingsEditor.Failure.noAccess) { try editor.turnOffIcon(leaveAllowed: false) }
            #expect(!editor.setIconAllowed(false))
            #expect(preferences.tracked == before)

            preferences.domain?[OverrideTarget.hiddenClientsKey] = ["a": 1]
            #expect(throws: OverrideSettingsEditor.Failure.unknownFormat) {
                try editor.setLiveActivity(hidden: true, clients: ["b"])
            }
            preferences.domain = nil
            #expect(throws: OverrideSettingsEditor.Failure.noAccess) {
                try editor.setLiveActivity(hidden: true, clients: ["b"])
            }
        }
    }

    @Test func aDamagedBackupStopsEveryChange() throws {
        try withStore { store in
            try FileManager.default.createDirectory(at: store.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let damaged = Data("damaged".utf8)
            try damaged.write(to: store.fileURL)
            let preferences = FakePreferences(hidden: [], tracked: entry(agent, allowed: true))
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            #expect(throws: OverrideSettingsEditor.Failure.backup) { try editor.setLiveActivity(hidden: true, clients: ["a"]) }
            #expect(throws: OverrideSettingsEditor.Failure.backup) { try editor.turnOffIcon(leaveAllowed: false) }
            #expect(preferences.hidden == [])
            #expect(TrackedApplications.isAllowed(agent, in: preferences.entries) == true)
            #expect(try Data(contentsOf: store.fileURL) == damaged)
        }
    }

    @Test func aFailedRestoreKeepsWhatIsStillOwed() throws {
        try withStore { store in
            let preferences = FakePreferences(tracked: entry(agent, allowed: true))
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            try editor.setLiveActivity(hidden: true, clients: ["a"])
            try editor.turnOffIcon(leaveAllowed: false)
            preferences.isListReadable = false
            #expect(throws: OverrideSettingsEditor.Failure.noAccess) { try editor.restore() }
            // The capsules are back, the icon is still owed.
            #expect((preferences.hidden ?? []).isEmpty)
            #expect(try store.load().trackedPairs?.count == 1)
            preferences.isListReadable = true
            try editor.restore()
            #expect(TrackedApplications.isAllowed(agent, in: preferences.entries) == true)
            #expect(!store.exists)
        }
    }

    @Test func backupIsPrivateAndReadable() throws {
        try withStore { store in
            var backup = OverrideBackup()
            backup.liveActivityHidden = ["a": false, "/usr/local/bin/tool": true]
            backup.originalHiddenClients = ["/usr/local/bin/tool"]
            backup.visibility = [.currentHost: .value(true), .anyHost: .missing]
            backup.trackedPairs = [entry(agent, allowed: true)]
            try store.save(backup)
            let mode = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
            #expect(try String(contentsOf: store.fileURL, encoding: .utf8).hasPrefix("<?xml"))
            let loaded = try store.load()
            #expect(loaded.liveActivityHidden == backup.liveActivityHidden)
            #expect(loaded.originalHiddenClients == backup.originalHiddenClients)
            #expect(loaded.visibility == backup.visibility)
            #expect(loaded.trackedPairs?.count == 1)
            try store.save(OverrideBackup())
            #expect(!store.exists)
        }
    }
}

// MARK: - Which capsules

struct ProtectionOverridePolicyTests {
    private typealias Configuration = ProtectionOverrideController.Configuration

    private func state(_ ids: [String]) throws -> Data {
        let clients = ids.map { ["client": ["identityKey": "bundle:\($0)", "displayName": "App \($0)"]] }
        return try PropertyListSerialization.data(fromPropertyList: ["clients": clients], format: .binary, options: 0)
    }

    @Test func aNewAppKeepsItsCapsuleUntilTrusted() throws {
        try withStore { store in
            let preferences = FakePreferences()
            preferences.domain?[OverrideTarget.displayStateKey] = try state(["known", "stranger"])
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            let own = ProtectionOverrideController.ownID
            func update(_ configuration: Configuration, revealed: Set<String> = []) throws -> Set<String> {
                let snapshot = try ProtectionOverrideController.updateCapsules(
                    configuration, revealed: revealed, editor: editor, tapOwners: { ["tapper"] })
                return Set(snapshot.hidden)
            }
            #expect(try update(Configuration(isEnabled: true, trusted: ["known"])) == ["known", own])
            #expect(try update(Configuration(isEnabled: true, hidesAllApps: true, trusted: ["known"]))
                    == ["known", "stranger", "tapper", own])
            // Back to the list: only what SuperTools hid for the wider mode returns.
            #expect(try update(Configuration(isEnabled: true, trusted: ["known"])) == ["known", own])
            #expect(try update(Configuration(isEnabled: true)) == [own])
            try editor.restore()
            #expect((preferences.hidden ?? []).isEmpty)
        }
    }

    @Test func theUsersOwnChoiceStaysUnlessTrustIsTakenAway() throws {
        try withStore { store in
            let preferences = FakePreferences(hidden: ["mine"])
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            let own = ProtectionOverrideController.ownID
            let off = Configuration(isEnabled: true)
            var hidden = try ProtectionOverrideController.updateCapsules(off, editor: editor, tapOwners: { [] }).hidden
            #expect(hidden == ["mine", own])
            hidden = try ProtectionOverrideController.updateCapsules(off, revealed: ["mine"], editor: editor, tapOwners: { [] }).hidden
            #expect(hidden == [own])
            try editor.restore()
            #expect(preferences.hidden == ["mine"])
        }
    }

    @Test func listsActiveAndTrustedApps() throws {
        let data = try state(["b", "a", "b"])
        let active = try #require(OverrideClients.active(in: data))
        #expect(active == [OverrideClient(id: "b", name: "App b"), OverrideClient(id: "a", name: "App a")])
        let snapshot = OverrideSettingsEditor.Snapshot(
            active: active + [OverrideClient(id: ProtectionOverrideController.ownID, name: "SuperTools")], hidden: [])
        let apps = ProtectionOverrideController.apps(in: snapshot, trusted: ["a", "gone"], name: { "Z \($0)" })
        #expect(apps.map(\.id) == ["a", "b", "gone"])
        #expect(apps.map(\.isTrusted) == [true, false, true])
        #expect(OverrideClients.active(in: nil) == [])
        #expect(OverrideClients.active(in: Data("x".utf8)) == nil)
        #expect(OverrideClients.normalized("path:/bin/tool") == "/bin/tool")
    }

    @Test func readsTheRealSystemVersion() throws {
        func version(_ major: Int, _ minor: Int) -> OperatingSystemVersion {
            OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
        }
        func resolve(_ version: OperatingSystemVersion?, _ hasFunction: Bool = true) -> OverrideAvailability {
            OverrideAvailability.resolve(version: version, hasFunction: hasFunction)
        }
        // An app built with an older SDK is told 16.0 on macOS 26 and later.
        let real = try #require(SystemVersion.real(reported: version(16, 0), ask: { "27.3.1\n" }))
        #expect(real.majorVersion == 27)
        #expect(real.minorVersion == 3)
        #expect(real.patchVersion == 1)
        #expect(SystemVersion.real(reported: version(15, 7), ask: { Issue.record("不该启动 sw_vers"); return nil })?.majorVersion == 15)
        #expect(resolve(real) == .available)
        #expect(resolve(real, false) == .functionMissing)
        #expect(resolve(version(28, 0)) == .available)
        #expect(resolve(version(27, 2)) == .unsupportedSystem)
        #expect(resolve(version(15, 7)) == .unsupportedSystem)
        #expect(resolve(SystemVersion.real(reported: version(16, 0), ask: { nil })) == .unsupportedSystem)
    }

    @Test func helperArgumentsRoundTrip() throws {
        let request = try #require(LiveActivityHelper.parse(LiveActivityHelper.arguments(hidden: true, clients: ["a", "/b c"])))
        #expect(request.hidden)
        #expect(request.clients == ["a", "/b c"])
        #expect(LiveActivityHelper.parse([LiveActivityHelper.argument, "hide"]) == nil)
        #expect(LiveActivityHelper.parse([LiveActivityHelper.argument, "other", "a"]) == nil)
    }
}

// MARK: - Log lines

struct OverrideLogEventTests {
    private let id = "0B7C8C1E-0000-4000-8000-1234567890AB"

    private func line(_ process: String, _ message: String) -> String {
        "2026-12-25 16:27:00.123 Df \(process)[612:1a2b] [com.apple.menubar:scenes] \(message)"
    }

    @Test func recognisesTheLinesItActsOn() {
        let scene = "com.apple.accessibility.AXVisualSupportAgent com.apple.appkit.status-items:\(id)"
        #expect(OverrideLogEvent(line: line("MenuBarAgent", "Registered new scene: \(scene)"))
                == .iconRegistered(scene: id, agent: 612, isSnapshot: false))
        #expect(OverrideLogEvent(line: line("MenuBarAgent", "Registered new scene: \(scene)-Snapshot-1"))
                == .iconRegistered(scene: id, agent: 612, isSnapshot: true))
        #expect(OverrideLogEvent(line: line("MenuBarAgent", "Unregistering scene: \(scene)")) == .iconUnregistered)
        #expect(OverrideLogEvent(line: line("MenuBarAgent", "Creating status item 42")) == .statusItemCreated)
        #expect(OverrideLogEvent(line: line("MenuBarAgent", "Preferences: changed 'trackedApplications'")) == .allowlistChanged)
        #expect(OverrideLogEvent(line: line("MenuBarAgent", "activity 7: active")) == .liveActivityActive)
        #expect(OverrideLogEvent(line: line("AXVisualSupportAgent", "Showing the menu extra")) == .iconShownByOwner)
        #expect(OverrideLogEvent(line: line("AXVisualSupportAgent", "Removed the menu extra")) == .iconRemovedByOwner)
    }

    @Test func ignoresTheHeaderAndOtherProcesses() {
        // The header repeats the whole predicate, "Showing the menu extra" included.
        #expect(OverrideLogEvent(line: "Filtering the log data using \"\(OverrideLogEvent.predicate)\"") == .attached)
        #expect(OverrideLogEvent(line: "Timestamp               Ty Process[PID:TID]") == nil)
        #expect(OverrideLogEvent(line: line("OtherApp", "Creating status item 42")) == nil)
        // Another app's scene is not the fallback icon's.
        #expect(OverrideLogEvent(line: line("MenuBarAgent", "Registered new scene: com.example com.apple.appkit.status-items:\(id)")) == nil)
    }

}

// MARK: - The running feature

/// These start the real `/usr/bin/log`, one after the other.
@Suite(.serialized)
struct ProtectionOverrideRunTests {
    private func logProcesses() -> Int {
        let list = SystemOverridePreferences.run("/usr/bin/pgrep", ["-P", "\(getpid())", "-x", "log"])
        return String(decoding: list.output, as: UTF8.self).split(separator: "\n").count
    }

    /// Waits for a condition the main thread has to be free for.
    @MainActor
    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    @Test @MainActor func turnsOnAndBackOff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OverrideBackupStore(fileURL: directory.appendingPathComponent("backup.plist"))
        let list = entry(agent, allowed: true)
        let preferences = FakePreferences(hidden: ["mine"], tracked: list)
        let editor = OverrideSettingsEditor(preferences: preferences, store: store)
        let controller = ProtectionOverrideController(editor: editor, availability: .available)

        controller.apply(.init(isEnabled: true, trusted: ["app"]))
        #expect(controller.state.phase == .working)
        #expect(try await eventually { controller.state.phase == .active })
        #expect(preferences.hidden == ["mine", "app", ProtectionOverrideController.ownID])
        #expect(preferences.visibility[.anyHost] == .value(false))
        #expect(store.exists)
        #expect(try await eventually { self.logProcesses() == 1 })

        controller.apply(.init(isEnabled: false, trusted: ["app"]))
        #expect(try await eventually { controller.state.phase == .off })
        #expect(preferences.hidden == ["mine"])
        #expect(equal(preferences.entries, list))
        #expect(!store.exists)
        #expect(try await eventually { self.logProcesses() == 0 })

        // Off again before the start has even begun.
        controller.apply(.init(isEnabled: true))
        controller.apply(.init(isEnabled: false))
        #expect(try await eventually { controller.state.phase == .off })
        #expect(try await eventually { self.logProcesses() == 0 })
        #expect(equal(preferences.entries, list))

        // Quitting keeps the change and the backup; the next launch, with the switch
        // off by then, still restores.
        controller.apply(.init(isEnabled: true, trusted: ["app"]))
        #expect(try await eventually { controller.state.phase == .active })
        controller.stopForTermination()
        #expect(try await eventually { self.logProcesses() == 0 })
        #expect(TrackedApplications.isAllowed(agent, in: preferences.entries) == false)
        #expect(store.exists)
        let next = ProtectionOverrideController(
            editor: OverrideSettingsEditor(preferences: preferences, store: store), availability: .functionMissing)
        next.apply(.init(isEnabled: false))
        #expect(try await eventually { next.state.phase == .off && !store.exists })
        #expect(preferences.hidden == ["mine"])
        #expect(equal(preferences.entries, list))
    }

    /// The real `log` accepts the predicate, and stopping ends it.
    @Test func theStreamAttachesAndStops() {
        let attached = DispatchSemaphore(value: 0)
        let lost = DispatchSemaphore(value: 0)
        let stream = OverrideLogStream(onEvent: { if $0 == .attached { attached.signal() } }, onLost: { lost.signal() })
        stream.start()
        #expect(attached.wait(timeout: .now() + 30) == .success)
        stream.stop()
        // Ended on purpose, so it neither reports a loss nor starts again.
        #expect(lost.wait(timeout: .now() + 3) == .timedOut)
    }
}

// MARK: - The fallback icon

struct OverrideIconTrackerTests {
    private typealias Tracker = OverrideIconTracker

    private func registered(_ scene: String = "A", agent: Int32 = 1, snapshot: Bool = false) -> OverrideLogEvent {
        .iconRegistered(scene: scene, agent: agent, isSnapshot: snapshot)
    }

    private func armed() -> Tracker {
        var tracker = Tracker()
        #expect(tracker.handle(.attached, at: 0) == [.look])
        #expect(tracker.saw(.absent, at: 0) == [.setAllowed(true)])
        return tracker
    }

    @Test func catchesANewIconWithOneChange() {
        var tracker = armed()
        #expect(tracker.handle(registered(), at: 10).contains(.schedule(.creation, after: Tracker.creationDelay)))
        let actions = tracker.handle(.statusItemCreated, at: 10.1)
        #expect(actions.filter { $0 == .setAllowed(false) }.count == 1)
        #expect(!actions.contains(.setAllowed(true)))
        #expect(!tracker.isArmed)
        // Further scenes of the same icon, and other apps' items, change nothing.
        #expect(tracker.handle(registered(snapshot: true), at: 10.2) == [])
        #expect(tracker.handle(.statusItemCreated, at: 11) == [])
    }

    @Test func catchesItWithoutTheCreationLine() {
        var tracker = armed()
        _ = tracker.handle(registered(), at: 10)
        #expect(tracker.fired(.creation, at: 10.5).contains(.setAllowed(false)))
        var other = armed()
        #expect(other.handle(.iconShownByOwner, at: 10).contains(.schedule(.registration, after: Tracker.registrationDelay)))
        #expect(other.fired(.registration, at: 15).contains(.setAllowed(false)))
    }

    /// Locking takes the icon away, unlocking brings a new one.
    @Test func armsAgainOnlyAfterTheOwnerRemovedItsIcon() {
        var tracker = armed()
        _ = tracker.handle(registered(), at: 10)
        _ = tracker.handle(.statusItemCreated, at: 10.1)
        // MenuBarAgent dropping it is not enough: allowing it now would bring it back.
        #expect(tracker.handle(.iconUnregistered, at: 10.3) == [])
        #expect(!tracker.isArmed)
        #expect(tracker.handle(.iconRemovedByOwner, at: 20).contains(.schedule(.arm, after: Tracker.armDelay)))
        #expect(tracker.fired(.arm, at: 20.4) == [.setAllowed(true)])
        _ = tracker.handle(registered("B"), at: 30)
        #expect(tracker.handle(.statusItemCreated, at: 30.1).contains(.setAllowed(false)))
    }

    @Test func flipsAnIconThatIsAlreadyThere() {
        var tracker = Tracker()
        _ = tracker.handle(.attached, at: 0)
        #expect(tracker.saw(.visible, at: 0) == [.flip])
        #expect(tracker.flipped(removed: true, at: 1) == [])
        // MenuBarAgent restarted: the same scene under a new process is a new icon.
        _ = tracker.handle(registered("A", agent: 1), at: 40)
        _ = tracker.handle(.statusItemCreated, at: 40.1)
        #expect(tracker.fired(.flip, at: 40.6) == [.flip])
        _ = tracker.flipped(removed: true, at: 41)
        #expect(tracker.handle(registered("A", agent: 2), at: 80) != [])
    }

    @Test func itsOwnFlipDoesNotCauseAnother() {
        var tracker = Tracker()
        _ = tracker.handle(.attached, at: 0)
        _ = tracker.saw(.visible, at: 0)
        _ = tracker.flipped(removed: true, at: 5)
        #expect(tracker.handle(registered("new"), at: 4) == [])
        #expect(tracker.handle(registered("newer", snapshot: true), at: 6) == [])
        #expect(tracker.handle(.statusItemCreated, at: 6.1) == [])
    }

    @Test func backsOffWhenTheIconStays() {
        var tracker = Tracker()
        _ = tracker.handle(.attached, at: 0)
        #expect(tracker.saw(.visible, at: 0) == [.flip])
        #expect(tracker.flipped(removed: false, at: 1) == [.schedule(.look, after: 10)])
        #expect(tracker.saw(.visible, at: 5) == [.schedule(.flip, after: 6)])
        #expect(tracker.saw(.visible, at: 11) == [.flip])
        #expect(tracker.flipped(removed: false, at: 12) == [.schedule(.look, after: 30)])
        // An icon that keeps coming back does not make the menu bar flicker.
        var restless = Tracker()
        _ = restless.handle(.attached, at: 0)
        for time in [0.0, 5, 10, 15] {
            #expect(restless.saw(.visible, at: time) == [.flip])
            #expect(restless.flipped(removed: true, at: time) == [])
        }
        #expect(restless.saw(.visible, at: 20) == [.schedule(.flip, after: 295)])
    }

    @Test func withoutAccessibilityItStopsGuessing() {
        var tracker = Tracker()
        _ = tracker.handle(.attached, at: 0)
        #expect(tracker.saw(.unknown, at: 0) == [.flip])
        _ = tracker.flipped(removed: false, at: 0)
        #expect(tracker.saw(.unknown, at: 100) == [.flip])
        _ = tracker.flipped(removed: false, at: 100)
        #expect(tracker.saw(.unknown, at: 200) == [.flip])
        _ = tracker.flipped(removed: false, at: 200)
        #expect(tracker.saw(.unknown, at: 900) == [])
        _ = tracker.flipped(removed: true, at: 901)
        #expect(tracker.saw(.unknown, at: 1000) == [])
    }

    @Test func neverStaysAllowedWithoutTheLog() {
        var tracker = armed()
        #expect(tracker.streamLost(at: 5).contains(.setAllowed(false)))
        #expect(tracker.saw(.absent, at: 6) == [])
        _ = tracker.handle(.attached, at: 8)
        #expect(tracker.saw(.absent, at: 8) == [.setAllowed(true)])
        let neededWrite = tracker.stop()
        #expect(neededWrite)
        #expect(!tracker.isArmed)
        let neededAnother = tracker.stop()
        #expect(!neededAnother)
    }

    @Test func keeperWritesInOrderAndEndsNotAllowed() throws {
        try withStore { store in
            let preferences = FakePreferences(tracked: entry(agent, allowed: true))
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            let keeper = FallbackIconKeeper(editor: editor, look: { .absent })
            keeper.start()
            keeper.handle(.attached)
            keeper.handle(registered())
            keeper.handle(.statusItemCreated)
            keeper.stop()
            #expect(preferences.allowedWrites == [true, false])
            // Stopped: later lines are ignored.
            keeper.handle(.iconRemovedByOwner)
            keeper.handle(.attached)
            keeper.stop()
            #expect(preferences.allowedWrites == [true, false])

            // Stopping while waiting for an icon does not leave the entry allowed.
            keeper.start()
            keeper.handle(.attached)
            keeper.stop()
            #expect(preferences.allowedWrites == [true, false, true, false])
            try editor.restore()
            #expect(TrackedApplications.isAllowed(agent, in: preferences.entries) == true)
        }
    }

    @Test func keeperFlipsAVisibleIcon() throws {
        try withStore { store in
            let preferences = FakePreferences(tracked: entry(agent, allowed: false))
            let editor = OverrideSettingsEditor(preferences: preferences, store: store)
            // Visible until it went from allowed to not allowed, like the real one.
            let keeper = FallbackIconKeeper(editor: editor, look: {
                preferences.allowedWrites.suffix(2) == [true, false] ? .hidden : .visible
            })
            keeper.start()
            keeper.handle(.attached)
            let deadline = Date().addingTimeInterval(20)
            while preferences.allowedWrites.count < 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            keeper.stop(timeout: 20)
            #expect(preferences.allowedWrites == [true, false])
        }
    }
}

// MARK: - The real preference system, on files of our own

struct SystemOverridePreferencesTests {
    @Test func readsAndWritesThroughMacOS() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let agentDomain = "com.supertools.tests.\(UUID().uuidString)"
        defer {
            try? FileManager.default.removeItem(at: directory)
            for scope in OverrideVisibilityScope.allCases {
                CFPreferencesSetValue(OverrideTarget.statusItemKey as CFString, nil, agentDomain as CFString,
                                      kCFPreferencesCurrentUser, scope.host)
                CFPreferencesSynchronize(agentDomain as CFString, kCFPreferencesCurrentUser, scope.host)
            }
        }
        let preferences = SystemOverridePreferences(universalAccessDomain: directory.appendingPathComponent("access").path,
                                                    agentDomain: agentDomain,
                                                    controlCenterDomain: directory.appendingPathComponent("center").path,
                                                    helper: nil)
        // A domain without any key looks the same as one without access.
        #expect(throws: TrackedApplications.ListError.self) { try preferences.trackedApplications() }
        let list = try TrackedApplications.encode(entry("com.example.other", allowed: true))
        #expect(preferences.writeTrackedApplications(list))
        // Ids can be paths, with anything in them.
        let others = ["com.user.hidden", "/Applications/Some App (Beta).app/tool", "/Applications/截图 & \"标注\" <1>/工具", "12"]
        #expect(preferences.writeHiddenClients(others))

        let store = OverrideBackupStore(fileURL: directory.appendingPathComponent("backup.plist"))
        let editor = OverrideSettingsEditor(preferences: preferences, store: store)
        #expect(try editor.setLiveActivity(hidden: true, clients: ["a"])
                == others + ["a"])
        try editor.turnOffIcon(leaveAllowed: false)
        #expect(editor.isIconAllowed() == false)
        for scope in OverrideVisibilityScope.allCases {
            #expect(try preferences.statusItemVisibility(scope) == .value(false))
        }

        try editor.restore()
        #expect(try editor.snapshot().hidden == others)
        let restored = try TrackedApplications.decode(preferences.trackedApplications())
        #expect(equal(restored, entry("com.example.other", allowed: true)))
        for scope in OverrideVisibilityScope.allCases {
            #expect(try preferences.statusItemVisibility(scope) == .missing)
        }
        #expect(!store.exists)
    }
}

// MARK: - Settings

struct ProtectionOverrideSettingsTests {
    @MainActor
    private func find<T: NSView>(_ id: String, as type: T.Type, in view: NSView) -> T? {
        if let match = view as? T, match.accessibilityIdentifier() == id { return match }
        for subview in view.subviews {
            if let match = find(id, as: type, in: subview) { return match }
        }
        return nil
    }

    @Test func isOffByDefaultAndSurvivesARoundTrip() throws {
        let legacy = try JSONDecoder().decode(NativeSettings.self, from: Data(#"{"pasteOnSelect":true}"#.utf8))
        #expect(!legacy.hideProtectionOverride)
        #expect(!legacy.hideProtectionOverrideForAllApps)
        #expect(legacy.trustedOverrideApps == nil)
        let settings = NativeSettings(hideProtectionOverride: true, trustedOverrideApps: ["a"])
        let decoded = try JSONDecoder().decode(NativeSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
    }

    @Test @MainActor func nothingIsAppliedWithoutAccess() async throws {
        let panel = SettingsPanel(settings: NativeSettings())
        let root = try #require(panel.window?.contentView)
        let toggle = try #require(find("protection.switch", as: NSSwitch.self, in: root))
        #expect(!toggle.isEnabled)
        panel.protectionState = ProtectionOverrideState(availability: .available)
        #expect(toggle.isEnabled)

        var applied: [NativeSettings] = []
        panel.onApply = { applied.append($0) }
        var answer = ProtectionOverrideController.Preparation.cancelled
        panel.onPrepareProtection = { answer }
        func turnOn() async throws {
            toggle.performClick(nil)
            for _ in 0..<200 where !toggle.isEnabled { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await turnOn()
        #expect(applied.isEmpty)
        #expect(toggle.state == .off)

        answer = .ready(suggested: ["com.example.a", "com.example.b"])
        try await turnOn()
        #expect(applied.last?.hideProtectionOverride == true)
        #expect(applied.last?.hideProtectionOverrideForAllApps == false)
        #expect(applied.last?.trustedOverrideApps == ["com.example.a", "com.example.b"])

        panel.protectionState.phase = .active
        panel.protectionState.apps = [.init(id: "com.example.a", name: "A", isTrusted: true)]
        let box = try #require(find("protection.app.com.example.a", as: NSButton.self, in: root))
        box.performClick(nil)
        #expect(applied.last?.trustedOverrideApps == ["com.example.b"])

        toggle.performClick(nil)
        #expect(applied.last?.hideProtectionOverride == false)
        // The choice is kept for the next time; the suggestion is only for the first.
        try await turnOn()
        #expect(applied.last?.trustedOverrideApps == ["com.example.b"])
    }

    /// The window has a fixed size, so the page has to fit above the status line.
    @Test @MainActor func thePageFitsTheWindow() throws {
        func labels(in view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap { labels(in: $0) }
        }
        let apps = (0..<30).map { ProtectionOverrideState.App(id: "app.\($0)", name: "App \($0)", isTrusted: true) }
        for (phase, gone) in [(ProtectionOverrideState.Phase.active, true), (.active, false), (.active, nil),
                              (.needsAccess, nil), (.restoreFailed, nil), (.backupUnusable, nil)] as [(ProtectionOverrideState.Phase, Bool?)] {
            let panel = SettingsPanel(settings: NativeSettings(hideProtectionOverride: true, trustedOverrideApps: apps.map(\.id)))
            panel.protectionState = ProtectionOverrideState(availability: .available, phase: phase, isIconGone: gone, apps: apps)
            panel.selectProtectionSection()
            let root = try #require(panel.window?.contentView)
            root.layoutSubtreeIfNeeded()
            let first = try #require(find("protection.app.app.0", as: NSButton.self, in: root))
            let list = try #require(first.enclosingScrollView)
            let frame = list.convert(list.bounds, to: root)
            // Two status lines end at 16 + 28 pt from the bottom.
            #expect(frame.minY >= 46, "\(phase): 列表底边 \(frame.minY)")
            #expect(frame.height >= 60)
            #expect(root.bounds.size == CGSize(width: 680, height: 470))
            let top = list.convert(first.convert(first.bounds, to: list), to: root).maxY
            #expect(top <= frame.maxY + 1 && top > frame.maxY - 30, "第一个 App 在列表顶端")
            for label in labels(in: root) where label.stringValue.count > 12 && !label.isHiddenOrHasHiddenAncestor {
                let needed = label.cell?.cellSize(forBounds: CGRect(x: 0, y: 0, width: label.bounds.width, height: 1000)).height ?? 0
                #expect(label.bounds.height + 1 >= needed, "\(label.stringValue) 被截断")
            }
        }
    }

    @Test @MainActor func hostedModeHasNoSuchPage() throws {
        let panel = SettingsPanel(settings: NativeSettings(), isHosted: true)
        let root = try #require(panel.window?.contentView)
        #expect(find("protection.switch", as: NSSwitch.self, in: root) == nil)
    }

    @Test @MainActor func theSwitchCanBeTurnedOffWhereTheFeatureIsGone() throws {
        let panel = SettingsPanel(settings: NativeSettings(hideProtectionOverride: true))
        let root = try #require(panel.window?.contentView)
        panel.protectionState = ProtectionOverrideState(availability: .functionMissing)
        let toggle = try #require(find("protection.switch", as: NSSwitch.self, in: root))
        #expect(toggle.isEnabled)
        #expect(toggle.state == .on)
    }

    @Test @MainActor func aControllerThatIsOffTouchesNothing() throws {
        try withStore { store in
            let preferences = FakePreferences(hidden: ["mine"], tracked: entry(agent, allowed: true))
            let controller = ProtectionOverrideController(
                editor: OverrideSettingsEditor(preferences: preferences, store: store), availability: .available)
            controller.apply(.init())
            controller.stopForTermination()
            #expect(controller.state.phase == .off)
            #expect(preferences.requests == 0)
            #expect(preferences.allowedWrites.isEmpty)
            #expect(!store.exists)
        }
    }
}
