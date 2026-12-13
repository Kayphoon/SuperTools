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

    @Test @MainActor func menuTapActivatesAutomaticallyOrWaitsForAnExplicitGrant() {
        #expect(CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: true,
                                                         requested: false, isTrusted: true))
        #expect(!CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: true,
                                                          requested: false, isTrusted: false))
        // The enabled tap still waits for macOS trust before installing.
        #expect(CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: true,
                                                         requested: true, isTrusted: false))
        #expect(!CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: false,
                                                          requested: true, isTrusted: true))
    }

    @Test @MainActor func hostedModeLeavesTheTapOffWithoutCheckingTrust() {
        func trustLookup() -> Bool {
            Issue.record("托管模式不应查询事件监听权限")
            return true
        }

        let defaults = CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: true, hotKeysRegistered: false,
                                                                requested: false, isTrusted: trustLookup())
        let requested = CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: true, hotKeysRegistered: true,
                                                                 requested: true, isTrusted: trustLookup())
        #expect(!defaults)
        #expect(!requested)
    }
}
