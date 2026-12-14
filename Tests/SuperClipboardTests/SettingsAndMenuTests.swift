import AppKit
import Testing
@testable import SuperTools

struct SettingsAndMenuTests {
    @Test(arguments: [
        (NativeSettingsError.invalidRequest, "正整数"),
        (.invalidShortcut, "0 到 127"),
        (.duplicateShortcuts, "截图和剪贴板历史不能使用同一组快捷键"),
        (.duplicateActionKeys, "不能是同一个键"),
        (.lineTooLong, "8192 字节"),
        (.unavailable, "剪贴板历史暂不可用")
    ])
    func nativeSettingsErrorsExplainTheProblemInChinese(error: NativeSettingsError, detail: String) {
        let message = error.localizedDescription
        #expect(message.contains(detail))
        #expect(message.hasSuffix("。"))
    }

    @Test @MainActor func statusMenuUpdatesPermissionAndRetainsTheFiveActions() {
        let delegate = CaptureAppDelegate()
        let menu = delegate.makeStatusMenu()
        let titles = ["框选 / 窗口截图", "剪贴板历史", "清空历史…", "偏好设置…", "退出 SuperTools"]
        let permission = "打开屏幕录制权限设置…"
        var settings = NativeSettings()

        delegate.refreshStatusMenu(menu, settings: settings, hasScreenAccess: true)
        #expect(menu.items.map(\.title) == titles)
        #expect(menu.items.allSatisfy { $0.target === delegate && $0.action != nil })
        #expect(menu.item(withTitle: titles[0])?.keyEquivalent.isEmpty == false)
        #expect(menu.item(withTitle: titles[1])?.keyEquivalent.isEmpty == false)
        #expect(menu.item(withTitle: titles[0])?.keyEquivalentModifierMask == [.command, .shift])
        #expect(menu.item(withTitle: titles[1])?.keyEquivalentModifierMask == [.command, .shift])
        #expect(menu.item(withTitle: titles[3])?.keyEquivalent == ",")
        #expect(menu.item(withTitle: titles[4])?.keyEquivalent == "q")
        #expect(menu.item(withTitle: titles[3])?.keyEquivalentModifierMask == .command)
        #expect(menu.item(withTitle: titles[4])?.keyEquivalentModifierMask == .command)

        settings.captureShortcut = NativeShortcut(keyCode: 48, modifierFlags: [.control, .option])
        settings.historyShortcut = NativeShortcut(keyCode: 49, modifierFlags: [.control, .shift])
        delegate.refreshStatusMenu(menu, settings: settings, hasScreenAccess: false)
        delegate.refreshStatusMenu(menu, settings: settings, hasScreenAccess: false)
        #expect(menu.items.map(\.title) == [permission] + titles)
        #expect(menu.items.first?.target === delegate)
        #expect(menu.item(withTitle: titles[0])?.keyEquivalent == "\t")
        #expect(menu.item(withTitle: titles[0])?.keyEquivalentModifierMask == [.control, .option])
        #expect(menu.item(withTitle: titles[1])?.keyEquivalent == " ")
        #expect(menu.item(withTitle: titles[1])?.keyEquivalentModifierMask == [.control, .shift])

        delegate.refreshStatusMenu(menu, settings: settings, hasScreenAccess: true)
        #expect(menu.items.map(\.title) == titles)
    }

    @Test @MainActor func menuTapRequiresRegisteredKeysAndTrust() {
        #expect(CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: true,
                                                         isTrusted: true))
        #expect(!CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: true,
                                                          isTrusted: false))
        #expect(!CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: false,
                                                          isTrusted: true))
    }

    @Test @MainActor func hostedModeLeavesTheTapOffWithoutCheckingTrust() {
        func trustLookup() -> Bool {
            Issue.record("托管模式不应查询事件监听权限")
            return true
        }

        let defaults = CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: true, hotKeysRegistered: false,
                                                                isTrusted: trustLookup())
        let requested = CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: true, hotKeysRegistered: true,
                                                                 isTrusted: trustLookup())
        #expect(!defaults)
        #expect(!requested)
    }

    @Test @MainActor func reservedShortcutsPreserveOtherSettings() throws {
        for key in ["q", ","] {
            let reserved = try #require((0...50).map { NativeShortcut(keyCode: $0, modifierFlags: .command) }
                .first { $0.keyEquivalent == key })
            var loaded = NativeSettings(captureShortcut: reserved, historyShortcut: .capture, hideMenuBarIcon: true)
            loaded.resolveMenuConflicts()
            #expect(loaded.captureShortcut == .history)
            #expect(loaded.historyShortcut == .capture)
            #expect(loaded.hideMenuBarIcon)
            #expect(!NativeShortcut(keyCode: reserved.keyCode, modifierFlags: [.command, .shift]).conflictsWithMenu)
        }
    }

    @Test func signingContinuityRejectsMissingOrChangedLeaf() throws {
        let signed = "Authority=SuperTools\nAuthority=Root"
        try Updater.verifyContinuity(current: signed, next: "Authority=SuperTools\nAuthority=New Root")
        try Updater.verifyContinuity(current: "Signature=adhoc", next: signed)
        for next in ["", "Signature=adhoc", "Authority=", "Authority=Other\nAuthority=SuperTools"] {
            #expect(throws: UpdateError.self) { try Updater.verifyContinuity(current: signed, next: next) }
        }
        #expect(throws: UpdateError.self) { try Updater.verifyContinuity(current: "", next: signed) }
    }

    @Test @MainActor func staleReadyMarkerCannotBypassVerification() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let staged = root.appendingPathComponent("2.0.0")
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: staged.appendingPathComponent("extracted/SuperTools.app"), withIntermediateDirectories: true)
        try Data().write(to: staged.appendingPathComponent("ready.json"))
        let updater = Updater(currentVersion: "1.0.0", stagingRoot: root)
        defer { updater.stop() }
        updater.installGate = { Issue.record("未通过校验的暂存包不能进入安装阶段"); return false }
        updater.start(autoCheck: false, autoDownload: false)
        for _ in 0..<100 where updater.state == .checking { try await Task.sleep(for: .milliseconds(10)) }
        #expect(updater.state == .failed(UpdateError.invalidBundle.localizedDescription))
        #expect(!files.fileExists(atPath: staged.path))
    }

    @Test @MainActor func settingsPanelOmitsDesignAttributionCopy() throws {
        let panel = SettingsPanel(settings: NativeSettings())
        let root = try #require(panel.window?.contentView)

        func collectLabels(in view: NSView) -> [String] {
            var texts: [String] = []
            if let field = view as? NSTextField, !field.stringValue.isEmpty {
                texts.append(field.stringValue)
            }
            for subview in view.subviews {
                texts.append(contentsOf: collectLabels(in: subview))
            }
            return texts
        }

        let labels = collectLabels(in: root)
        #expect(labels.contains { $0.contains("截图、标注、文字识别与剪贴板历史") })
        #expect(!labels.contains { $0.localizedCaseInsensitiveContains("Kami") || $0.contains("取自") })
    }
}
