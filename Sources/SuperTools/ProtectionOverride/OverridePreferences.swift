// Adapted from Disbar (https://github.com/stuible/disbar), MIT License,
// Copyright (c) 2026 Josh Stuible. Full notice in THIRD_PARTY_NOTICES.md.

import CoreFoundation
import Foundation
import notify

/// The macOS side of the Protection Override indicators: who draws the fallback
/// icon and which preferences decide about it.
enum OverrideTarget {
    /// Draws the capsule's fallback icon.
    static let agentID = "com.apple.accessibility.AXVisualSupportAgent"
    /// Lays out the menu bar and applies Control Center's list.
    static let menuBarAgentID = "com.apple.MenuBarAgent"
    static let statusItemKey = "NSStatusItem VisibleCC Item-0"
    static let trackedApplicationsKey = "trackedApplications"
    static let universalAccessDomain = "com.apple.universalaccess"
    static let hiddenClientsKey = "APIUsageLiveActivityHiddenClients"
    static let displayStateKey = "DisplayInUseState"
    /// Posted by the private setter once it has saved; AXVisualSupportAgent re-reads the list on it.
    static let hiddenClientsChanged = "com.apple.accessibility.api-usage.live-activity-hidden-clients.changed"

    static var universalAccessFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.universalaccess.plist", isDirectory: false)
    }

    static var controlCenterFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.controlcenter/Library/Preferences",
                                    isDirectory: true)
    }

    static var controlCenterDomain: String {
        controlCenterFolder.appendingPathComponent("group.com.apple.controlcenter").path
    }
}

/// Raw access to the preferences, so the logic above it can be tested without
/// touching the Mac's own settings. Not for the main thread: the live version
/// starts processes and waits for them.
protocol OverridePreferences {
    /// The saved com.apple.universalaccess domain, or `nil` if it cannot be read.
    func universalAccess() -> [String: Any]?
    /// Asks macOS to hide or show the capsule of these clients. Whether that was
    /// saved has to be read back.
    func requestLiveActivity(hidden: Bool, clients: [String])
    /// Replaces the hidden-clients list; `nil` removes the preference.
    func writeHiddenClients(_ clients: [String]?) -> Bool

    func statusItemVisibility(_ scope: OverrideVisibilityScope) throws -> OverrideBackup.Visibility
    func setStatusItemVisibility(_ value: OverrideBackup.Visibility, _ scope: OverrideVisibilityScope) -> Bool

    /// `nil` if there is no list yet. Throws when it cannot be read.
    func trackedApplications() throws -> Data?
    func writeTrackedApplications(_ data: Data) -> Bool
}

struct SystemOverridePreferences: OverridePreferences {
    var universalAccessDomain = OverrideTarget.universalAccessDomain
    var agentDomain = OverrideTarget.agentID
    var controlCenterDomain = OverrideTarget.controlCenterDomain
    /// The executable that calls the private setter (see `LiveActivityHelper`).
    var helper: URL? = Bundle.main.executableURL

    // MARK: - Capsule

    /// Read by a separate `defaults` process on purpose. macOS can refuse a write
    /// to this domain while this process's own preferences cache still shows the
    /// new value; a fresh process sees what was really saved.
    func universalAccess() -> [String: Any]? {
        let result = Self.run("/usr/bin/defaults", ["export", universalAccessDomain, "-"])
        guard result.status == 0 else { return nil }
        return (try? PropertyListSerialization.propertyList(from: result.output, format: nil)) as? [String: Any]
    }

    func requestLiveActivity(hidden: Bool, clients: [String]) {
        guard let helper, !clients.isEmpty else { return }
        _ = Self.run(helper.path, LiveActivityHelper.arguments(hidden: hidden, clients: clients))
    }

    func writeHiddenClients(_ clients: [String]?) -> Bool {
        let arguments: [String]
        if let clients {
            arguments = ["write", universalAccessDomain, OverrideTarget.hiddenClientsKey, Self.arrayArgument(clients)]
        } else {
            arguments = ["delete", universalAccessDomain, OverrideTarget.hiddenClientsKey]
        }
        guard Self.run("/usr/bin/defaults", arguments).status == 0 else { return false }
        notify_post(OverrideTarget.hiddenClientsChanged)
        return true
    }

    /// `defaults` parses every value as a property list and refuses a plain string
    /// such as "/Applications/Some App (Beta).app", so hand it the list as XML.
    static func arrayArgument(_ strings: [String]) -> String {
        let items = strings.map { string -> String in
            let escaped = string.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            return "<string>\(escaped)</string>"
        }
        return "<array>\(items.joined())</array>"
    }

    // MARK: - Fallback icon

    func statusItemVisibility(_ scope: OverrideVisibilityScope) throws -> OverrideBackup.Visibility {
        let domain = agentDomain as CFString
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, scope.host) else {
            throw TrackedApplications.ListError.unavailable
        }
        guard let raw = CFPreferencesCopyValue(OverrideTarget.statusItemKey as CFString, domain,
                                               kCFPreferencesCurrentUser, scope.host) else { return .missing }
        guard let flag = raw as? Bool else { throw TrackedApplications.ListError.malformed }
        return .value(flag)
    }

    func setStatusItemVisibility(_ value: OverrideBackup.Visibility, _ scope: OverrideVisibilityScope) -> Bool {
        var stored: CFPropertyList?
        if case .value(let flag) = value { stored = flag ? kCFBooleanTrue : kCFBooleanFalse }
        return write(stored, key: OverrideTarget.statusItemKey, domain: agentDomain, host: scope.host)
    }

    func trackedApplications() throws -> Data? {
        let domain = controlCenterDomain as CFString
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw TrackedApplications.ListError.unavailable
        }
        guard let raw = CFPreferencesCopyValue(OverrideTarget.trackedApplicationsKey as CFString, domain,
                                               kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            // Without access every key looks missing. Never mistake that for an empty list.
            guard let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
                  CFArrayGetCount(keys) > 0 else { throw TrackedApplications.ListError.unavailable }
            return nil
        }
        guard let data = raw as? Data else { throw TrackedApplications.ListError.malformed }
        return data
    }

    func writeTrackedApplications(_ data: Data) -> Bool {
        guard write(data as CFData, key: OverrideTarget.trackedApplicationsKey, domain: controlCenterDomain,
                    host: kCFPreferencesAnyHost) else { return false }
        return (try? trackedApplications()) == data
    }

    private func write(_ value: CFPropertyList?, key: String, domain: String, host: CFString) -> Bool {
        CFPreferencesSetValue(key as CFString, value, domain as CFString, kCFPreferencesCurrentUser, host)
        return CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, host)
    }

    // MARK: - Processes

    static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, Data()) }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // A process that crashed did not succeed, whatever number it left.
        return (process.terminationReason == .exit ? process.terminationStatus : -1, output)
    }
}
