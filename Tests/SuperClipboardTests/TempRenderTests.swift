import AppKit
import Testing
@testable import SuperTools

struct TempRenderTests {
    @Test @MainActor func render() throws {
        let calendar = KeystrokeCounter.calendar
        var tally = KeystrokeTally()
        var seed: UInt64 = 7
        for back in 0..<230 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let r = Int(seed >> 40) % 1000
            if back > 3 && r < 40 { continue }
            let date = calendar.date(byAdding: .day, value: -back, to: Date())!
            tally.days[KeystrokeTally.dayKey(date, calendar)] = .init(count: r < 110 ? 0 : r * r / 45 + 800)
        }
        try FileManager.default.createDirectory(atPath: "/tmp/render", withIntermediateDirectories: true)
        for (file, name, data) in [("dark", NSAppearance.Name.darkAqua, tally), ("light", .aqua, tally), ("empty", .darkAqua, KeystrokeTally())] {
            let panel = SettingsPanel(settings: NativeSettings(keystrokeStatsEnabled: file != "empty"))
            panel.keystrokeProvider = { data }
            let window = try #require(panel.window)
            window.appearance = NSAppearance(named: name)
            do {
                panel.selectKeystrokesSection()
                let view = try #require(window.contentView)
                view.layoutSubtreeIfNeeded()
                window.orderFrontRegardless()
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = view.bounds.size
                view.cacheDisplay(in: view.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/tmp/render/\(file).png"))
                print("RENDER", file, window.frame)
            }
            window.orderOut(nil)
        }
    }
}
