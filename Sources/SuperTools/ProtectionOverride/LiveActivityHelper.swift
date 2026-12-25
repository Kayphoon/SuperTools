// Adapted from Disbar (https://github.com/stuible/disbar), MIT License,
// Copyright (c) 2026 Josh Stuible. Full notice in THIRD_PARTY_NOTICES.md.

import CoreFoundation
import Darwin
import Foundation

/// The one private macOS function this feature calls:
/// `_AXAPIUsageSetLiveActivityHiddenForClient` in libAccessibility, which hides
/// one client's Protection Override capsule.
///
/// The app itself only checks that the function exists. The call is made in a
/// short-lived child process of the same executable, so a macOS update that
/// changes the function can crash that child but never SuperTools.
enum LiveActivityHelper {
    static let argument = "--live-activity-helper"

    private typealias SetHidden = @convention(c) (CFString, Bool) -> Bool

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let library = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY) else { return nil }
        return dlsym(library, name)
    }

    static var isSupported: Bool {
        symbol("_AXAPIUsageSetLiveActivityHiddenForClient") != nil
            && symbol("_AXAPIUsageLiveActivityHiddenForClient") != nil
    }

    static func arguments(hidden: Bool, clients: [String]) -> [String] {
        [argument, hidden ? "hide" : "show"] + clients
    }

    static func parse(_ arguments: [String]) -> (hidden: Bool, clients: [String])? {
        guard arguments.count >= 3, arguments[0] == argument else { return nil }
        switch arguments[1] {
        case "hide": return (true, Array(arguments.dropFirst(2)))
        case "show": return (false, Array(arguments.dropFirst(2)))
        default: return nil
        }
    }

    /// Entry point of the child process.
    static func run() -> Never {
        guard let request = parse(Array(CommandLine.arguments.dropFirst())),
              let pointer = symbol("_AXAPIUsageSetLiveActivityHiddenForClient") else { exit(2) }
        let setHidden = unsafeBitCast(pointer, to: SetHidden.self)
        for client in request.clients { _ = setHidden(client as CFString, request.hidden) }
        exit(0)
    }
}

/// Whether this Mac has the indicators at all. Everything else in this feature
/// stays untouched when it does not.
enum OverrideAvailability: Equatable {
    case available
    case unsupportedSystem
    /// The right macOS, but the private function is gone.
    case functionMissing

    /// The library is not even opened on an older macOS.
    static let current: OverrideAvailability = resolve(version: SystemVersion.real(),
                                                       hasFunction: LiveActivityHelper.isSupported)

    static func resolve(version: OperatingSystemVersion?, hasFunction: @autoclosure () -> Bool) -> OverrideAvailability {
        guard let version, (version.majorVersion, version.minorVersion) >= (27, 3) else { return .unsupportedSystem }
        return hasFunction() ? .available : .functionMissing
    }
}

enum SystemVersion {
    /// The real macOS version. An app built with an SDK older than macOS 26 (as CI
    /// builds SuperTools) is told "16.x" on every later macOS, so ask `sw_vers`,
    /// which is always told the truth, whenever that placeholder shows up.
    static func real(reported: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
                     ask: () -> String? = SystemVersion.askSwVers) -> OperatingSystemVersion? {
        guard (16..<26).contains(reported.majorVersion) else { return reported }
        return ask().flatMap(parse)
    }

    static func parse(_ text: String) -> OperatingSystemVersion? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").map { Int($0) }
        guard let first = parts.first, let major = first else { return nil }
        func part(_ index: Int) -> Int { index < parts.count ? parts[index] ?? 0 : 0 }
        return OperatingSystemVersion(majorVersion: major, minorVersion: part(1), patchVersion: part(2))
    }

    static func askSwVers() -> String? {
        let result = SystemOverridePreferences.run("/usr/bin/sw_vers", ["-productVersion"])
        return result.status == 0 ? String(decoding: result.output, as: UTF8.self) : nil
    }
}
