import AppKit
import Testing
@testable import SuperTools

struct ZZProbeTests {
    @Test func probe() async throws {
        func both() -> String {
            "hid=\(CGEventSource.counterForEventType(.hidSystemState, eventType: .keyDown)) combined=\(CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown))"
        }
        func post(_ state: CGEventSourceStateID, _ tap: CGEventTapLocation, repeats: Bool = false) async throws {
            let source = CGEventSource(stateID: state)
            for index in 0..<5 {
                let down = CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: true)
                if repeats, index > 0 { down?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
                down?.post(tap: tap)
                if !repeats { CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: false)?.post(tap: tap) }
            }
            CGEvent(keyboardEventSource: source, virtualKey: 90, keyDown: false)?.post(tap: tap)
            try await Task.sleep(for: .milliseconds(500))
        }
        print("PROBE listen=\(CGPreflightListenEventAccess()) post=\(CGPreflightPostEventAccess()) ax=\(AXIsProcessTrusted()) os=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("PROBE windowServer=\(String(describing: KeystrokeCounter.windowServerStart)) uptime=\(ProcessInfo.processInfo.systemUptime) now=\(Date())")
        print("PROBE start \(both())")
        try await post(.combinedSessionState, .cgSessionEventTap); print("PROBE paste-like x5 \(both())")
        try await post(.hidSystemState, .cghidEventTap); print("PROBE hid tap x5 \(both())")
        try await post(.hidSystemState, .cghidEventTap, repeats: true); print("PROBE hid tap 1 + 4 repeats \(both())")
        print("PROBE listen after=\(CGPreflightListenEventAccess())")
    }

    @Test @MainActor func render() throws {
        let calendar = KeystrokeCounter.calendar
        var tally = KeystrokeTally()
        var seed: UInt64 = 7
        for back in 0..<75 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let value = Int(seed >> 33) % 21_000
            let date = calendar.date(byAdding: .day, value: -back, to: Date())!
            if back % 17 == 9 { continue }
            tally.days[KeystrokeTally.dayKey(date, calendar)] = .init(count: back % 13 == 5 ? 0 : value, incomplete: back % 19 == 0)
        }
        for (name, appearance, data, on) in [("light", NSAppearance.Name.aqua, tally, true), ("dark", .darkAqua, tally, true),
                                             ("off", .aqua, KeystrokeTally(), false)] {
            let panel = SettingsPanel(settings: NativeSettings(keystrokeStatsEnabled: on))
            panel.keystrokeProvider = { data }
            let window = try #require(panel.window)
            window.appearance = NSAppearance(named: appearance)
            panel.selectKeystrokesSection()
            window.orderFrontRegardless()
            let root = try #require(window.contentView)
            root.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: rep)
            let url = URL(fileURLWithPath: "/tmp/render-\(name).png")
            try rep.representation(using: .png, properties: [:])?.write(to: url)
            window.orderOut(nil)
        }
    }
}
