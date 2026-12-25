// Adapted from Disbar (https://github.com/stuible/disbar), MIT License,
// Copyright (c) 2026 Josh Stuible. Full notice in THIRD_PARTY_NOTICES.md.

import Foundation

/// Control Center's "Allow in the Menu Bar" list, stored as a property list
/// inside the `trackedApplications` preference: a flat array that alternates a
/// key (`{bundle: {_0: <bundle id>}}`) and that item's settings (`{isAllowed: …}`).
///
/// The list holds every app's entry. Everything here changes `isAllowed` for one
/// bundle id and leaves all other entries and unknown fields as they were. A
/// list in any other shape throws, so it is never written back.
enum TrackedApplications {
    enum ListError: Error { case unavailable, malformed }

    /// `nil` data means the preference does not exist yet.
    static func decode(_ data: Data?) throws -> [Any] {
        guard let data else { return [] }
        guard let entries = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [Any],
              entries.count.isMultiple(of: 2) else { throw ListError.malformed }
        return entries
    }

    static func encode(_ entries: [Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: entries, format: .binary, options: 0)
    }

    static func bundleID(ofKey key: Any) -> String? {
        ((key as? [String: Any])?["bundle"] as? [String: Any])?["_0"] as? String
    }

    /// Indices of the keys that belong to `target`. macOS can list an item twice.
    static func indices(of target: String, in entries: [Any]) -> [Int] {
        stride(from: 0, to: entries.count, by: 2).filter { bundleID(ofKey: entries[$0]) == target }
    }

    /// `nil` when there is no entry or its duplicates disagree.
    static func isAllowed(_ target: String, in entries: [Any]) -> Bool? {
        let flags = indices(of: target, in: entries).map { flag(entries[$0 + 1]) }
        guard let first = flags.first, let allowed = first, flags.allSatisfy({ $0 == allowed }) else { return nil }
        return allowed
    }

    /// The key/value pairs of `target`, for the backup.
    static func pairs(of target: String, in entries: [Any]) -> [[Any]] {
        indices(of: target, in: entries).map { [entries[$0], entries[$0 + 1]] }
    }

    static func setting(_ allowed: Bool, for target: String, in entries: [Any]) throws -> [Any] {
        var updated = entries
        let matches = indices(of: target, in: entries)
        for index in matches {
            guard var value = entries[index + 1] as? [String: Any] else { throw ListError.malformed }
            value["isAllowed"] = allowed
            updated[index + 1] = value
        }
        if matches.isEmpty {
            let key: [String: Any] = ["bundle": ["_0": target]]
            let value: [String: Any] = ["isAllowed": allowed, "location": key, "menuItemLocations": [key]]
            updated.insert(contentsOf: [key, value] as [Any], at: 0)
        }
        return updated
    }

    /// Puts `isAllowed` back to what `original` says, in the list as it is now, so
    /// changes macOS or the user made since to other entries and fields survive.
    /// An empty `original` means the entry was not there: SuperTools' own goes.
    static func restoring(_ original: [[Any]], for target: String, in entries: [Any]) throws -> [Any] {
        var updated = entries
        let matches = indices(of: target, in: entries)
        guard let last = original.last else {
            for index in matches.reversed() { updated.removeSubrange(index...(index + 1)) }
            return updated
        }
        for (position, index) in matches.enumerated() {
            guard var value = entries[index + 1] as? [String: Any] else { throw ListError.malformed }
            let source = position < original.count ? original[position] : last
            if source.count == 2, let allowed = flag(source[1]) {
                value["isAllowed"] = allowed
            } else {
                value.removeValue(forKey: "isAllowed")
            }
            updated[index + 1] = value
        }
        return updated
    }

    private static func flag(_ value: Any) -> Bool? {
        (value as? [String: Any])?["isAllowed"] as? Bool
    }
}
