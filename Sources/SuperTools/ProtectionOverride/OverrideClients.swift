// Adapted from Disbar (https://github.com/stuible/disbar), MIT License,
// Copyright (c) 2026 Josh Stuible. Full notice in THIRD_PARTY_NOTICES.md.

import AppKit
import CoreGraphics
import Foundation
import SuperCapture
import notify

/// An app (or a bare executable) macOS lists as using Protection Override.
struct OverrideClient: Equatable {
    /// Bundle id, or the path of an executable without one.
    let id: String
    let name: String
}

enum OverrideClients {
    /// Apps macOS currently lists in `DisplayInUseState`. `nil` when the value is
    /// there but cannot be understood.
    static func active(in state: Data?) -> [OverrideClient]? {
        guard let state else { return [] }
        guard let root = (try? PropertyListSerialization.propertyList(from: state, format: nil)) as? [String: Any],
              let entries = root["clients"] as? [[String: Any]] else { return nil }
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard let client = entry["client"] as? [String: Any],
                  let key = client["identityKey"] as? String else { return nil }
            let id = normalized(key)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            return OverrideClient(id: id, name: client["displayName"] as? String ?? id)
        }
    }

    /// The saved hidden list. `nil` when it holds something unexpected: writing it
    /// back then would drop other apps' entries.
    static func hidden(in domain: [String: Any]) -> [String]? {
        guard let value = domain[OverrideTarget.hiddenClientsKey] else { return [] }
        return value as? [String]
    }

    static func normalized(_ identityKey: String) -> String {
        for prefix in ["bundle:", "path:"] where identityKey.hasPrefix(prefix) {
            return String(identityKey.dropFirst(prefix.count))
        }
        return identityKey
    }

    static func displayName(for id: String) -> String {
        if id.hasPrefix("/") { return URL(fileURLWithPath: id).lastPathComponent }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return id }
        return url.deletingPathExtension().lastPathComponent
    }

    /// Bundle ids of other apps with an active event tap that can change input.
    /// macOS can list a new client several seconds after its capsule appears; its
    /// tap shows up right away. This only reads who registered a tap, no input.
    static func tapOwners() -> [String] {
        var taps = [CGEventTapInformation](repeating: CGEventTapInformation(), count: 128)
        var count: UInt32 = 0
        guard CGGetEventTapList(UInt32(taps.count), &taps, &count) == .success else { return [] }
        let owners = taps.prefix(Int(min(count, UInt32(taps.count))))
            .filter { $0.enabled && $0.options == .defaultTap && $0.tappingProcess > 0 }
            .compactMap { NSRunningApplication(processIdentifier: $0.tappingProcess)?.bundleIdentifier }
        return Array(Set(owners)).filter { !$0.isEmpty && !$0.hasPrefix("com.apple.") }.sorted()
    }
}

/// Reports changes to the set of apps using Protection Override, and new event
/// taps, without polling.
final class OverrideClientObserver: NSObject {
    private let onChange: () -> Void
    private var defaults: UserDefaults?
    private var lastIDs: Set<String>?
    private var tapToken: Int32 = NOTIFY_TOKEN_INVALID

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        super.init()
    }

    /// Both ends are called on the main thread.
    func start() {
        guard defaults == nil else { return }
        let defaults = UserDefaults(suiteName: OverrideTarget.universalAccessDomain)
        self.defaults = defaults
        lastIDs = Self.ids(defaults?.data(forKey: OverrideTarget.displayStateKey))
        defaults?.addObserver(self, forKeyPath: OverrideTarget.displayStateKey, options: [.new], context: nil)
        let status = notify_register_dispatch("com.apple.coregraphics.eventTapAdded", &tapToken, .main) { [weak self] _ in
            self?.onChange()
        }
        if status != UInt32(NOTIFY_STATUS_OK) {
            tapToken = NOTIFY_TOKEN_INVALID
            Diagnostics.log("override: event tap notification unavailable (\(status))")
        }
    }

    func stop() {
        defaults?.removeObserver(self, forKeyPath: OverrideTarget.displayStateKey)
        defaults = nil
        if tapToken != NOTIFY_TOKEN_INVALID { notify_cancel(tapToken) }
        tapToken = NOTIFY_TOKEN_INVALID
    }

    deinit { stop() }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let ids = Self.ids(change?[.newKey] as? Data)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.defaults != nil else { return }
            // macOS rewrites the timestamps every few seconds while an app is active.
            if let ids, ids == self.lastIDs { return }
            self.lastIDs = ids
            self.onChange()
        }
    }

    private static func ids(_ state: Data?) -> Set<String>? {
        OverrideClients.active(in: state).map { Set($0.map(\.id)) }
    }
}
