import AppKit
import Testing
@testable import SuperTools

struct ZZRenderProbe {
    @Test @MainActor func render() throws {
        let apps: [ProtectionOverrideState.App] = ["Raycast", "Karabiner-Elements", "BetterTouchTool", "Hammerspoon", "Rectangle", "陌生的 App"]
            .map { .init(id: "com.example.\($0)", name: $0, isTrusted: true) }
        let trusted = apps.dropLast().map(\.id)
        for (name, appearance, on, all, phase, availability) in [
            ("on-light", NSAppearance.Name.aqua, true, false, ProtectionOverrideState.Phase.active, OverrideAvailability.available),
            ("on-dark", .darkAqua, true, false, .active, .available),
            ("all", .aqua, true, true, .needsAccess, .available),
            ("off", .aqua, false, false, .off, .unsupportedSystem)] {
            let panel = SettingsPanel(settings: NativeSettings(hideProtectionOverride: on, hideProtectionOverrideForAllApps: all,
                                                               trustedOverrideApps: Array(trusted)))
            panel.protectionState = ProtectionOverrideState(availability: availability, phase: phase, isIconGone: true, apps: apps)
            let window = try #require(panel.window)
            window.appearance = NSAppearance(named: appearance)
            panel.selectProtectionSection()
            window.orderFrontRegardless()
            let root = try #require(window.contentView)
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/render-\(name).png"))
            window.orderOut(nil)
        }
        print("PROBE version=\(ProcessInfo.processInfo.operatingSystemVersionString) availability=\(OverrideAvailability.current)")
    }
}
