// Adapted from Disbar (https://github.com/stuible/disbar), MIT License,
// Copyright (c) 2026 Josh Stuible. Full notice in THIRD_PARTY_NOTICES.md.

import AppKit
import Foundation
import SuperCapture

/// Access to the two protected preference locations, without Full Disk Access:
/// the user picks each one in an Open panel, which lets SuperTools use just that
/// file or folder. macOS remembers the choice; a security-scoped bookmark is kept
/// as well and reapplied at launch.
///
/// Nothing here runs unless the user turned the feature on. Even looking into
/// Control Center's folder makes macOS ask about data from other apps.
enum OverrideFileAccess {
    enum Location: String, CaseIterable {
        case controlCenter, universalAccess

        var url: URL {
            switch self {
            case .controlCenter: return OverrideTarget.controlCenterFolder
            case .universalAccess: return OverrideTarget.universalAccessFile
            }
        }

        var bookmarkKey: String { "protectionOverrideBookmark.\(rawValue)" }

        var panelMessage: String {
            switch self {
            case .controlCenter:
                return "1/2 请直接点「允许」，选中这个 Preferences 文件夹。SuperTools 只改其中保护覆盖图标的那一项。"
            case .universalAccess:
                return "2/2 请选中 com.apple.universalaccess.plist，再点「允许」。SuperTools 只改隐藏胶囊的名单。"
            }
        }
    }

    private static let probeKey = "SuperToolsAccessCheck"

    /// Not for the main thread: macOS may hold the call while it asks the user.
    static func isUsable(_ location: Location) -> Bool {
        switch location {
        case .controlCenter:
            return (try? FileManager.default.contentsOfDirectory(atPath: location.url.path)) != nil
        case .universalAccess:
            // Everyone can read this file but macOS refuses writes without access, so
            // write a key of our own and take it out again.
            let domain = OverrideTarget.universalAccessDomain
            guard SystemOverridePreferences.run("/usr/bin/defaults", ["write", domain, probeKey, "-bool", "true"]).status == 0,
                  let saved = SystemOverridePreferences().universalAccess(), saved[probeKey] != nil else { return false }
            _ = SystemOverridePreferences.run("/usr/bin/defaults", ["delete", domain, probeKey])
            return true
        }
    }

    /// Reapplies the saved bookmarks. Access lasts until SuperTools quits.
    static func restoreBookmarks(defaults: UserDefaults = .standard) {
        for location in Location.allCases {
            guard let data = defaults.data(forKey: location.bookmarkKey) else { continue }
            var isStale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope,
                                     bookmarkDataIsStale: &isStale) else {
                Diagnostics.log("override: bookmark for \(location.rawValue) no longer resolves")
                continue
            }
            _ = url.startAccessingSecurityScopedResource()
            if isStale { saveBookmark(of: url, for: location, defaults: defaults) }
        }
    }

    private static func saveBookmark(of url: URL, for location: Location, defaults: UserDefaults = .standard) {
        do {
            let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            defaults.set(data, forKey: location.bookmarkKey)
        } catch {
            Diagnostics.log("override: no bookmark for \(location.rawValue) (\(error.localizedDescription))")
        }
    }

    /// Shows the Open panel for one location. False if the user cancelled.
    @MainActor
    static func ask(for location: Location) async -> Bool {
        let target = location.url.standardizedFileURL
        let filter = OnlyTarget(path: target.path)
        let panel = NSOpenPanel()
        panel.delegate = filter
        panel.canChooseFiles = location == .universalAccess
        panel.canChooseDirectories = location == .controlCenter
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        // A folder opens inside itself, so the button chooses it; a file is preselected.
        panel.directoryURL = target
        panel.message = location.panelMessage
        panel.prompt = "允许"
        NSApp.activate(ignoringOtherApps: true)
        // Not `runModal`: a nested run loop can hang a menu bar app.
        let response = await withCheckedContinuation { continuation in
            panel.begin { continuation.resume(returning: $0) }
        }
        return withExtendedLifetime(filter) {
            guard response == .OK, let picked = panel.url?.standardizedFileURL, picked.path == target.path else { return false }
            saveBookmark(of: picked, for: location)
            _ = picked.startAccessingSecurityScopedResource()
            return true
        }
    }

    /// Lets the panel choose the one expected item and nothing else.
    private final class OnlyTarget: NSObject, NSOpenSavePanelDelegate {
        private let path: String
        init(path: String) { self.path = path }

        func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
            url.standardizedFileURL.path == path
        }
    }
}
