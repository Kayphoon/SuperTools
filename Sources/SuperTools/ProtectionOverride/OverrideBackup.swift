import Foundation

/// What the two system preference files held before SuperTools changed them.
///
/// Each value is recorded once, right before SuperTools changes it for the
/// first time, and saved to disk before the change is made. Later changes never
/// overwrite a recorded value, so turning the switch on twice, a crash or an app
/// update cannot replace the originals with already changed values.
struct OverrideBackup {
    /// AXVisualSupportAgent's own "show the menu bar item" preference, which exists
    /// once for this Mac and once for all Macs of the user.
    enum Visibility: Equatable {
        case missing
        case value(Bool)
    }

    /// Clients whose capsule showed until SuperTools hid it. Those the user had
    /// hidden in System Settings are not in here and stay hidden.
    var hiddenClients: [String] = []
    /// The complete hidden-clients list at the first change. `nil` until then;
    /// kept so the file can also be used to restore by hand.
    var originalHiddenClients: [String]?
    /// Whether the hidden-clients preference existed at all.
    var hiddenClientsKeyExisted = true
    var visibility: [OverrideVisibilityScope: Visibility] = [:]
    /// Control Center's entries for the fallback icon. `nil`: not changed yet.
    /// Empty: there was no entry.
    var trackedPairs: [[Any]]?

    var isEmpty: Bool {
        hiddenClients.isEmpty && visibility.isEmpty && trackedPairs == nil
    }

    // MARK: - Property list

    private enum Key {
        static let version = "version"
        static let hiddenClients = "clientsHiddenBySuperTools"
        static let originalClients = "originalHiddenClients"
        static let hiddenClientsExisted = "hiddenClientsKeyExisted"
        static let visibility = "statusItemVisibility"
        static let tracked = "trackedApplicationsPairs"
    }

    private static let currentVersion = 1

    init() {}

    init(propertyList: Any) throws {
        guard let root = propertyList as? [String: Any],
              root[Key.version] as? Int == Self.currentVersion,
              let hidden = root[Key.hiddenClients] as? [String],
              let visible = root[Key.visibility] as? [String: Any] else { throw OverrideBackupError.unreadable }
        hiddenClients = hidden
        originalHiddenClients = root[Key.originalClients] as? [String]
        hiddenClientsKeyExisted = root[Key.hiddenClientsExisted] as? Bool ?? true
        for (name, value) in visible {
            guard let scope = OverrideVisibilityScope(rawValue: name) else { throw OverrideBackupError.unreadable }
            if let flag = value as? Bool {
                visibility[scope] = .value(flag)
            } else {
                visibility[scope] = .missing
            }
        }
        if let pairs = root[Key.tracked] {
            guard let pairs = pairs as? [[Any]], pairs.allSatisfy({ $0.count == 2 }) else {
                throw OverrideBackupError.unreadable
            }
            trackedPairs = pairs
        }
    }

    var propertyList: [String: Any] {
        var root: [String: Any] = [
            Key.version: Self.currentVersion,
            Key.hiddenClients: hiddenClients,
            Key.hiddenClientsExisted: hiddenClientsKeyExisted
        ]
        root[Key.visibility] = Dictionary(uniqueKeysWithValues: visibility.map { scope, value -> (String, Any) in
            switch value {
            case .missing: return (scope.rawValue, "missing")
            case .value(let flag): return (scope.rawValue, flag)
            }
        })
        if let originalHiddenClients { root[Key.originalClients] = originalHiddenClients }
        if let trackedPairs { root[Key.tracked] = trackedPairs }
        return root
    }
}

enum OverrideVisibilityScope: String, CaseIterable {
    case currentHost, anyHost

    var host: CFString {
        self == .currentHost ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
    }
}

enum OverrideBackupError: Error { case unreadable }

/// The backup on disk, next to `settings.json`. The file exists exactly while
/// something still has to be put back.
struct OverrideBackupStore {
    let fileURL: URL

    init(fileURL: URL) { self.fileURL = fileURL }

    init() throws {
        fileURL = try SettingsStore.defaultURL().deletingLastPathComponent()
            .appendingPathComponent("protection-override-backup.plist")
    }

    var exists: Bool { FileManager.default.fileExists(atPath: fileURL.path) }

    /// Throws on a file it cannot read, so a damaged backup is never replaced by
    /// one that holds SuperTools' own values.
    func load() throws -> OverrideBackup {
        guard exists else { return OverrideBackup() }
        let data = try Data(contentsOf: fileURL)
        return try OverrideBackup(propertyList: PropertyListSerialization.propertyList(from: data, format: nil))
    }

    func save(_ backup: OverrideBackup) throws {
        guard !backup.isEmpty else {
            if exists { try FileManager.default.removeItem(at: fileURL) }
            return
        }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // XML, so it can be read and used by hand.
        let data = try PropertyListSerialization.data(fromPropertyList: backup.propertyList, format: .xml, options: 0)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
