import Foundation
import SuperCapture

/// Makes and undoes every change to macOS's two preference files.
///
/// The order is always the same: read what is saved, record the original in the
/// backup on disk, change, read back. If the backup cannot be written nothing is
/// changed. Callable from any thread but the main one; locks keep
/// read-modify-write steps whole. The icon has a lock of its own, because hiding
/// a new icon cannot wait for the slower capsule changes.
final class OverrideSettingsEditor: @unchecked Sendable {
    enum Failure: Error, Equatable {
        /// SuperTools may not read or write the file.
        case noAccess
        /// The file has a shape SuperTools does not know (a newer macOS).
        case unknownFormat
        /// The backup cannot be read or written.
        case backup
    }

    private let preferences: OverridePreferences
    private let store: OverrideBackupStore
    private let capsuleLock = NSLock()
    private let iconLock = NSLock()
    private let backupLock = NSLock()
    /// The icon's original entry is in the backup already, so a change made in a
    /// hurry does not have to read the file. Guarded by `iconLock`.
    private var hasIconBackup = false

    init(preferences: OverridePreferences, store: OverrideBackupStore) {
        self.preferences = preferences
        self.store = store
    }

    var hasBackup: Bool { store.exists }

    // MARK: - Capsules

    struct Snapshot {
        var active: [OverrideClient]
        var hidden: [String]
    }

    func snapshot() throws -> Snapshot {
        guard let domain = preferences.universalAccess() else { throw Failure.noAccess }
        guard let hidden = OverrideClients.hidden(in: domain) else { throw Failure.unknownFormat }
        return Snapshot(active: OverrideClients.active(in: domain[OverrideTarget.displayStateKey] as? Data) ?? [],
                        hidden: hidden)
    }

    /// Hides or shows the capsule of `clients`. Returns the hidden list as saved.
    @discardableResult
    func setLiveActivity(hidden: Bool, clients: [String]) throws -> [String] {
        capsuleLock.lock()
        defer { capsuleLock.unlock() }
        guard let domain = preferences.universalAccess() else { throw Failure.noAccess }
        guard let before = OverrideClients.hidden(in: domain) else { throw Failure.unknownFormat }
        let pending = clients.filter { before.contains($0) != hidden }
        guard !pending.isEmpty else { return before }

        var recorded: [String] = []
        try updateBackup { backup in
            if backup.originalHiddenClients == nil {
                backup.originalHiddenClients = before
                backup.hiddenClientsKeyExisted = domain[OverrideTarget.hiddenClientsKey] != nil
            }
            for id in pending where backup.liveActivityHidden[id] == nil {
                backup.liveActivityHidden[id] = !hidden
                recorded.append(id)
            }
        }
        let saved = try write(hidden: hidden, clients: pending, before: before)
        let failed = pending.filter { saved.contains($0) != hidden }
        try updateBackup { backup in
            // Not changed after all, so there is nothing to put back.
            for id in recorded where failed.contains(id) { backup.liveActivityHidden[id] = nil }
            // Back to the original by this change.
            for id in pending where !failed.contains(id) && backup.liveActivityHidden[id] == hidden {
                backup.liveActivityHidden[id] = nil
            }
        }
        Diagnostics.log("override: capsule \(hidden ? "hidden" : "shown") for \(pending.count - failed.count)/\(pending.count) app(s)")
        guard failed.isEmpty else { throw Failure.noAccess }
        return saved
    }

    /// macOS's own function first, then `defaults` for whatever it did not save.
    private func write(hidden: Bool, clients: [String], before: [String]) throws -> [String] {
        preferences.requestLiveActivity(hidden: hidden, clients: clients)
        let afterRequest = try snapshot().hidden
        let unsaved = clients.filter { afterRequest.contains($0) != hidden }
        guard !unsaved.isEmpty else { return afterRequest }
        let list = Self.updated(afterRequest, clients: unsaved, hidden: hidden)
        guard preferences.writeHiddenClients(list) else { return afterRequest }
        return try snapshot().hidden
    }

    /// `current` with `clients` added at the end or removed; everyone else stays in place.
    static func updated(_ current: [String], clients: [String], hidden: Bool) -> [String] {
        guard hidden else { return current.filter { !clients.contains($0) } }
        var result = current
        for id in clients where !result.contains(id) { result.append(id) }
        return result
    }

    /// Clients whose capsule SuperTools hid, as opposed to the user in System Settings.
    func hiddenBySuperTools() -> Set<String> {
        let backup = (try? loadBackup()) ?? OverrideBackup()
        return Set(backup.liveActivityHidden.filter { !$0.value }.keys)
    }

    // MARK: - Fallback icon

    /// Turns off the icon in both places. `leaveAllowed` keeps Control Center's
    /// entry as it is while the watcher holds it allowed on purpose.
    func turnOffIcon(leaveAllowed: Bool) throws {
        iconLock.lock()
        defer { iconLock.unlock() }
        for scope in OverrideVisibilityScope.allCases {
            let current = try mapped { try preferences.statusItemVisibility(scope) }
            guard current != .value(false) else { continue }
            try updateBackup { if $0.visibility[scope] == nil { $0.visibility[scope] = current } }
            guard preferences.setStatusItemVisibility(.value(false), scope) else { throw Failure.noAccess }
        }
        let entries = try trackedEntries()
        guard !leaveAllowed, TrackedApplications.isAllowed(OverrideTarget.agentID, in: entries) != false else { return }
        try writeAllowed(false, entries: entries)
    }

    func isIconAllowed() -> Bool? {
        iconLock.lock()
        defer { iconLock.unlock() }
        return (try? trackedEntries()).flatMap { TrackedApplications.isAllowed(OverrideTarget.agentID, in: $0) }
    }

    func setIconAllowed(_ allowed: Bool) -> Bool {
        iconLock.lock()
        defer { iconLock.unlock() }
        do {
            try writeAllowed(allowed, entries: trackedEntries())
            return true
        } catch {
            Diagnostics.log("override: menu bar list not written (\(error))")
            return false
        }
    }

    private func writeAllowed(_ allowed: Bool, entries: [Any]) throws {
        if !hasIconBackup {
            try updateBackup {
                if $0.trackedPairs == nil {
                    $0.trackedPairs = TrackedApplications.pairs(of: OverrideTarget.agentID, in: entries)
                }
            }
            hasIconBackup = true
        }
        let updated = try mapped { try TrackedApplications.setting(allowed, for: OverrideTarget.agentID, in: entries) }
        try write(entries: updated)
    }

    private func trackedEntries() throws -> [Any] {
        try mapped { try TrackedApplications.decode(preferences.trackedApplications()) }
    }

    private func write(entries: [Any]) throws {
        let data = try mapped { try TrackedApplications.encode(entries) }
        guard preferences.writeTrackedApplications(data) else { throw Failure.noAccess }
    }

    // MARK: - Restore

    /// Puts back everything the backup lists and deletes the backup once all of it
    /// is confirmed. What could not be put back stays listed for another try.
    func restore() throws {
        guard store.exists else { return }
        var firstFailure: Failure?
        func attempt(_ step: () throws -> Void) {
            do { try step() } catch { firstFailure = firstFailure ?? (error as? Failure ?? .unknownFormat) }
        }
        attempt(restoreCapsules)
        attempt(restoreIcon)
        if let firstFailure {
            Diagnostics.log("override: restore incomplete (\(firstFailure)); backup kept")
            throw firstFailure
        }
        Diagnostics.log("override: original settings restored")
    }

    private func restoreCapsules() throws {
        capsuleLock.lock()
        defer { capsuleLock.unlock() }
        let backup = try loadBackup()
        guard !backup.liveActivityHidden.isEmpty else { return }
        for hidden in [true, false] {
            let ids = backup.liveActivityHidden.filter { $0.value == hidden }.map(\.key).sorted()
            let before = try snapshot().hidden
            let pending = ids.filter { before.contains($0) != hidden }
            if !pending.isEmpty { _ = try write(hidden: hidden, clients: pending, before: before) }
        }
        let saved = try snapshot().hidden
        guard backup.liveActivityHidden.allSatisfy({ saved.contains($0.key) == $0.value }) else { throw Failure.noAccess }
        // There was no list before; leave none behind.
        if saved.isEmpty, !backup.hiddenClientsKeyExisted { _ = preferences.writeHiddenClients(nil) }
        try updateBackup {
            $0.liveActivityHidden = [:]
            $0.originalHiddenClients = nil
            $0.hiddenClientsKeyExisted = true
        }
    }

    private func restoreIcon() throws {
        iconLock.lock()
        defer { iconLock.unlock() }
        hasIconBackup = false
        let backup = try loadBackup()
        if let pairs = backup.trackedPairs {
            let restored = try mapped {
                try TrackedApplications.restoring(pairs, for: OverrideTarget.agentID, in: trackedEntries())
            }
            try write(entries: restored)
            try updateBackup { $0.trackedPairs = nil }
        }
        for (scope, value) in backup.visibility {
            guard preferences.setStatusItemVisibility(value, scope) else { throw Failure.noAccess }
            try updateBackup { $0.visibility[scope] = nil }
        }
    }

    // MARK: - Helpers

    private func loadBackup() throws -> OverrideBackup {
        backupLock.lock()
        defer { backupLock.unlock() }
        do { return try store.load() } catch { throw Failure.backup }
    }

    private func updateBackup(_ change: (inout OverrideBackup) -> Void) throws {
        backupLock.lock()
        defer { backupLock.unlock() }
        do {
            var backup = try store.load()
            change(&backup)
            try store.save(backup)
        } catch {
            throw Failure.backup
        }
    }

    private func mapped<Value>(_ body: () throws -> Value) throws -> Value {
        do { return try body() } catch let failure as Failure {
            throw failure
        } catch TrackedApplications.ListError.unavailable {
            throw Failure.noAccess
        } catch {
            throw Failure.unknownFormat
        }
    }
}
