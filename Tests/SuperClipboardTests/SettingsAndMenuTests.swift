import AppKit
import Testing
import SuperClipboard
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

    @Test @MainActor func statusMenuUpdatesPermissionAndRetainsActions() {
        let delegate = CaptureAppDelegate()
        let menu = delegate.makeStatusMenu(includeUpdates: true)
        let titles = ["框选 / 窗口截图", "剪贴板历史", "清空历史…", "偏好设置…", "检查更新…", "退出 SuperTools"]
        let permission = "打开屏幕录制权限设置…"
        var settings = NativeSettings()

        #expect(!menu.autoenablesItems)
        delegate.refreshStatusMenu(menu, settings: settings, hasScreenAccess: true)
        #expect(menu.items.map(\.title) == titles)
        #expect(menu.items.allSatisfy { $0.target === delegate && $0.action != nil })
        #expect(menu.item(withTitle: titles[0])?.keyEquivalent.isEmpty == false)
        #expect(menu.item(withTitle: titles[1])?.keyEquivalent.isEmpty == false)
        #expect(menu.item(withTitle: titles[0])?.keyEquivalentModifierMask == [.command, .shift])
        #expect(menu.item(withTitle: titles[1])?.keyEquivalentModifierMask == [.command, .shift])
        #expect(menu.item(withTitle: titles[3])?.keyEquivalent == ",")
        #expect(menu.item(withTitle: titles[5])?.keyEquivalent == "q")
        #expect(menu.item(withTitle: titles[3])?.keyEquivalentModifierMask == .command)
        #expect(menu.item(withTitle: titles[5])?.keyEquivalentModifierMask == .command)

        let updateItem = menu.items[4]
        delegate.applyUpdateState(.checking)
        #expect(updateItem.title == "正在检查更新…")
        #expect(!updateItem.isEnabled)
        delegate.applyUpdateState(.available("0.2.0"))
        #expect(updateItem.title == "下载新版本 0.2.0…")
        #expect(updateItem.isEnabled)
        delegate.applyUpdateState(.ready("0.2.0"))
        #expect(updateItem.title == "新版本 0.2.0 将自动安装")
        #expect(!updateItem.isEnabled)
        delegate.applyUpdateState(.idle)
        #expect(updateItem.title == "检查更新…")
        #expect(updateItem.isEnabled)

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

        let hostedMenu = delegate.makeStatusMenu(includeUpdates: false)
        #expect(hostedMenu.items.map(\.title) == ["框选 / 窗口截图", "剪贴板历史", "清空历史…", "偏好设置…", "退出 SuperTools"])
    }

    @Test @MainActor func menuTapRequiresStandaloneRegisteredKeys() {
        #expect(CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: true))
        #expect(!CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: false, hotKeysRegistered: false))
        #expect(!CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: true, hotKeysRegistered: true))
        #expect(!CaptureAppDelegate.shouldEnableMenuKeyTap(isHosted: true, hotKeysRegistered: false))
    }

    @Test @MainActor func statusMenuDelegateTracksOpenState() {
        let delegate = CaptureAppDelegate()
        let menu = delegate.makeStatusMenu()
        #expect(!delegate.isStatusMenuOpen)
        delegate.menuWillOpen(menu)
        #expect(delegate.isStatusMenuOpen)
        delegate.menuDidClose(menu)
        #expect(!delegate.isStatusMenuOpen)
    }

    @MainActor
    private func findView<T: NSView>(id: String, as type: T.Type, in view: NSView) -> T? {
        if let match = view as? T, match.accessibilityIdentifier() == id { return match }
        for subview in view.subviews {
            if let match = findView(id: id, as: type, in: subview) { return match }
        }
        return nil
    }

    @Test @MainActor func permissionsSectionManagesScreenRecordingAccessibilityAndLaunchAtLogin() throws {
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

        var screenGranted = false
        var axTrusted = false
        var loginStatus: LaunchAtLoginStatus = .disabled
        var screenRequests = 0
        var axRequests = 0
        var loginToggles: [Bool] = []
        var loginSettingsOpened = 0

        let standalone = SettingsPanel(settings: NativeSettings(), isHosted: false)
        standalone.screenRecordingStatusProvider = { screenGranted }
        standalone.accessibilityStatusProvider = { axTrusted }
        standalone.launchAtLoginStatus = { loginStatus }
        standalone.onRequestScreenRecordingPermission = { screenRequests += 1 }
        standalone.onRequestAccessibilityPermission = { axRequests += 1 }
        standalone.onToggleLaunchAtLogin = { enabled in
            loginToggles.append(enabled)
            loginStatus = enabled ? .enabled : .disabled
        }
        standalone.onOpenLoginItemsSettings = { loginSettingsOpened += 1 }
        standalone.selectPermissionsSection()

        let root = try #require(standalone.window?.contentView)
        let screenButton = try #require(findView(id: "permission.screenRecording.action", as: NSButton.self, in: root))
        let axButton = try #require(findView(id: "permission.accessibility.action", as: NSButton.self, in: root))
        let loginSettingsButton = try #require(findView(id: "permission.launchAtLogin.settings", as: NSButton.self, in: root))
        let loginSwitch = try #require(findView(id: "permission.launchAtLogin.switch", as: NSSwitch.self, in: root))

        #expect(!screenButton.isHidden)
        #expect(!axButton.isHidden)
        #expect(loginSettingsButton.isHidden)
        #expect(loginSwitch.state == .off)

        screenButton.performClick(nil)
        axButton.performClick(nil)
        #expect(screenRequests == 1)
        #expect(axRequests == 1)

        screenGranted = true
        axTrusted = true
        loginStatus = .enabled
        standalone.refreshPermissions()
        #expect(screenButton.isHidden)
        #expect(axButton.isHidden)
        #expect(loginSettingsButton.isHidden)
        #expect(loginSwitch.state == .on)

        loginStatus = .requiresApproval
        standalone.refreshLaunchAtLogin()
        #expect(!loginSettingsButton.isHidden)
        #expect(loginSwitch.state == .off)
        #expect(collectLabels(in: root).contains { $0.contains("等待系统批准") })
        loginSettingsButton.performClick(nil)
        #expect(loginSettingsOpened == 1)

        loginSwitch.performClick(nil)
        #expect(loginToggles == [true])
        #expect(loginStatus == .enabled)
        #expect(loginSwitch.state == .on)

        let hosted = SettingsPanel(settings: NativeSettings(), isHosted: true)
        hosted.selectPermissionsSection()
        let hostedRoot = try #require(hosted.window?.contentView)
        let hostedAxButton = try #require(findView(id: "permission.accessibility.action", as: NSButton.self, in: hostedRoot))
        hosted.refreshAccessibilityPermission(isTrusted: {
            Issue.record("托管模式不应查询辅助功能权限")
            return false
        }())
        #expect(hostedAxButton.isHidden)
        #expect(findView(id: "permission.launchAtLogin.switch", as: NSSwitch.self, in: hostedRoot) == nil)
        let hostedLabels = collectLabels(in: hostedRoot)
        #expect(hostedLabels.filter { $0 == "由宿主管理" }.count >= 2)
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

    @Test func releaseTagParsesOnlyExpectedGitHubReleaseURLs() throws {
        let valid = try #require(URL(string: "https://github.com/Kayphoon/SuperTools/releases/tag/v0.1.26"))
        #expect(Updater.releaseTag(from: valid) == "v0.1.26")
        let mixedCase = try #require(URL(string: "https://GitHub.com/kayphoon/supertools/releases/tag/v1.2.3"))
        #expect(Updater.releaseTag(from: mixedCase) == "v1.2.3")
        #expect(Updater.assetURL(tag: "v0.1.26", name: "SuperTools-macos-arm64.zip")
                == "https://github.com/Kayphoon/SuperTools/releases/download/v0.1.26/SuperTools-macos-arm64.zip")

        for bad in [
            "http://github.com/Kayphoon/SuperTools/releases/tag/v0.1.26",
            "https://evil.example/Kayphoon/SuperTools/releases/tag/v0.1.26",
            "https://github.com/Other/SuperTools/releases/tag/v0.1.26",
            "https://github.com/Kayphoon/SuperTools/releases",
            "https://github.com/Kayphoon/SuperTools/releases/tag/",
            "https://github.com/Kayphoon/SuperTools/releases/tag/v0.1.26/extra"
        ] {
            let url = try #require(URL(string: bad))
            #expect(Updater.releaseTag(from: url) == nil)
        }
    }

    @Test @MainActor func updaterResolvesLatestReleaseViaRedirectWithoutGitHubAPI() async throws {
        final class StubProtocol: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String]))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                guard let url = request.url, let handler = Self.handler else {
                    client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                    return
                }
                let (status, headers) = handler(request)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: config)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            StubProtocol.handler = nil
            try? FileManager.default.removeItem(at: root)
        }

        var seenRequests: [URLRequest] = []
        StubProtocol.handler = { request in
            seenRequests.append(request)
            if request.url?.path.hasSuffix("/releases/latest") == true {
                return (302, ["Location": "https://github.com/Kayphoon/SuperTools/releases/tag/v0.1.26"])
            }
            return (404, [:])
        }

        let upToDate = Updater(currentVersion: "0.1.26", stagingRoot: root, session: session)
        defer { upToDate.stop() }
        var reportedUpToDate = false
        upToDate.onUpToDate = { reportedUpToDate = true }
        upToDate.checkNow(userInitiated: true)
        for _ in 0..<100 where upToDate.state == .idle || upToDate.state == .checking {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(upToDate.state == .upToDate)
        #expect(reportedUpToDate)
        #expect(seenRequests.first?.httpMethod == "HEAD")
        #expect(seenRequests.first?.url?.absoluteString == "https://github.com/Kayphoon/SuperTools/releases/latest")

        let available = Updater(currentVersion: "0.1.25", stagingRoot: root, session: session)
        defer { available.stop() }
        available.start(autoCheck: false, autoDownload: false)
        available.checkNow(userInitiated: false)
        for _ in 0..<100 where available.state == .idle || available.state == .checking {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(available.state == .available("0.1.26"))

        // Missing asset on download surfaces missingAssets rather than a generic failure.
        available.downloadNow()
        for _ in 0..<100 where available.state == .available("0.1.26") || available.state == .downloading("0.1.26") {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(available.state == .failed(UpdateError.missingAssets.localizedDescription))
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
        #expect(labels.contains("权限"))
        #expect(labels.contains("屏幕录制"))
        #expect(labels.contains("辅助功能"))
        #expect(labels.contains("开机自启动"))
    }

    @Test @MainActor func reopenOpensSettingsAndRestoresHiddenMenuBarIcon() throws {
        let delegate = CaptureAppDelegate()
        #expect(!delegate.handleReopen(isHosted: false))

        let panel = SettingsPanel(settings: NativeSettings(hideMenuBarIcon: true))
        defer { panel.close() }
        delegate.settings = NativeSettings(hideMenuBarIcon: true)
        delegate.settingsPanel = panel

        #expect(!delegate.handleReopen(isHosted: true))
        #expect(delegate.settings.hideMenuBarIcon)
        #expect(panel.window?.isVisible == false)

        #expect(delegate.handleReopen(isHosted: false))
        #expect(!delegate.settings.hideMenuBarIcon)
        #expect(panel.window?.isVisible == true)
    }

    @Test @MainActor func startingACaptureKeepsTheSettingsWindowOnScreen() throws {
        let delegate = CaptureAppDelegate()
        let panel = SettingsPanel(settings: NativeSettings())
        delegate.settingsPanel = panel
        defer { panel.close() }
        let window = try #require(panel.window)
        window.orderFrontRegardless()
        #expect(window.isVisible)

        delegate.dismissTransientPanels()
        #expect(window.isVisible)
    }

    @Test func launchAtLoginControllerHandlesBundleApprovalAndToggle() throws {
        var registerCalls = 0
        var unregisterCalls = 0
        var openSettingsCalls = 0

        let nonBundle = LaunchAtLoginController(
            isAppBundle: { false },
            readStatus: { .disabled },
            register: { registerCalls += 1 },
            unregister: { unregisterCalls += 1 },
            openSettings: { openSettingsCalls += 1 }
        )
        #expect(nonBundle.status == .unavailable)
        #expect(throws: LaunchAtLoginError.appBundleRequired) {
            try nonBundle.setEnabled(true)
        }
        #expect(registerCalls == 0)

        var current: LaunchAtLoginStatus = .disabled
        let controller = LaunchAtLoginController(
            isAppBundle: { true },
            readStatus: { current },
            register: {
                registerCalls += 1
                current = .enabled
            },
            unregister: {
                unregisterCalls += 1
                current = .disabled
            },
            openSettings: { openSettingsCalls += 1 }
        )

        let disabledAgain = try controller.setEnabled(false)
        #expect(disabledAgain == .disabled)
        #expect(unregisterCalls == 0)
        let enabled = try controller.setEnabled(true)
        #expect(enabled == .enabled)
        #expect(registerCalls == 1)
        let disabled = try controller.setEnabled(false)
        #expect(disabled == .disabled)
        #expect(unregisterCalls == 1)

        var approvalState: LaunchAtLoginStatus = .disabled
        let approvalController = LaunchAtLoginController(
            isAppBundle: { true },
            readStatus: { approvalState },
            register: {
                approvalState = .requiresApproval
                throw NSError(domain: "SMAppServiceErrorDomain", code: 1)
            },
            unregister: { approvalState = .disabled },
            openSettings: { openSettingsCalls += 1 }
        )
        #expect(throws: LaunchAtLoginError.requiresApproval) {
            try approvalController.setEnabled(true)
        }
        #expect(openSettingsCalls == 1)
        #expect(throws: LaunchAtLoginError.requiresApproval) {
            try approvalController.setEnabled(true)
        }
        #expect(openSettingsCalls == 2)
    }

    @Test @MainActor func initialPermissionsSetupRunsOnceAndRequestsMissingPermissions() {
        var events: [String] = []
        var completed = false

        let setup = InitialPermissionsSetup(
            isHosted: { false },
            isRunningTests: { false },
            isAppBundle: { true },
            isCompleted: { completed },
            markCompleted: {
                completed = true
                events.append("markCompleted")
            },
            activateApp: { events.append("activate") },
            hasScreenRecordingAccess: { false },
            requestScreenRecordingAccess: {
                events.append("screenRecording")
                return false
            },
            hasAccessibilityAccess: { false },
            requestAccessibilityAccess: { events.append("accessibility") },
            enableLaunchAtLogin: {
                events.append("launchAtLogin")
                return .enabled
            },
            onFinish: { events.append("finish") }
        )

        let first = setup.runIfNeeded()
        #expect(first == .init(skipped: false, attemptedLaunchAtLogin: true,
                               requestedScreenRecording: true, requestedAccessibility: true))
        #expect(events == ["markCompleted", "launchAtLogin", "activate", "screenRecording", "accessibility", "finish"])

        let second = setup.runIfNeeded()
        #expect(second == .init(skipped: true, attemptedLaunchAtLogin: false,
                                requestedScreenRecording: false, requestedAccessibility: false))
        #expect(events.count == 6)
    }

    @Test @MainActor func initialPermissionsSetupSkipsGrantedPromptsAndContinuesAfterLoginItemFailure() {
        var activated = 0
        var screenRequests = 0
        var axRequests = 0
        var completed = false

        let alreadyGranted = InitialPermissionsSetup(
            isHosted: { false },
            isRunningTests: { false },
            isAppBundle: { true },
            isCompleted: { completed },
            markCompleted: { completed = true },
            activateApp: { activated += 1 },
            hasScreenRecordingAccess: { true },
            requestScreenRecordingAccess: { screenRequests += 1; return true },
            hasAccessibilityAccess: { true },
            requestAccessibilityAccess: { axRequests += 1 },
            enableLaunchAtLogin: { .enabled },
            onFinish: {}
        )
        let grantedResult = alreadyGranted.runIfNeeded()
        #expect(grantedResult == .init(skipped: false, attemptedLaunchAtLogin: true,
                                       requestedScreenRecording: false, requestedAccessibility: false))
        #expect(activated == 0)
        #expect(screenRequests == 0)
        #expect(axRequests == 0)

        completed = false
        let loginFails = InitialPermissionsSetup(
            isHosted: { false },
            isRunningTests: { false },
            isAppBundle: { true },
            isCompleted: { completed },
            markCompleted: { completed = true },
            activateApp: { activated += 1 },
            hasScreenRecordingAccess: { false },
            requestScreenRecordingAccess: { screenRequests += 1; return false },
            hasAccessibilityAccess: { false },
            requestAccessibilityAccess: { axRequests += 1 },
            enableLaunchAtLogin: { throw LaunchAtLoginError.requiresApproval },
            onFinish: {}
        )
        let failedLoginResult = loginFails.runIfNeeded()
        #expect(failedLoginResult == .init(skipped: false, attemptedLaunchAtLogin: true,
                                           requestedScreenRecording: true, requestedAccessibility: true))
        #expect(activated == 1)
        #expect(screenRequests == 1)
        #expect(axRequests == 1)
        #expect(completed)
    }

    @Test @MainActor func initialPermissionsSetupSkipsHostedTestsAndNonBundleRuns() {
        let cases: [(hosted: Bool, tests: Bool, bundle: Bool)] = [
            (true, false, true),
            (false, true, true),
            (false, false, false)
        ]
        for guardCase in cases {
            var sideEffects = 0
            let setup = InitialPermissionsSetup(
                isHosted: { guardCase.hosted },
                isRunningTests: { guardCase.tests },
                isAppBundle: { guardCase.bundle },
                isCompleted: { false },
                markCompleted: { sideEffects += 1 },
                activateApp: { sideEffects += 1 },
                hasScreenRecordingAccess: { sideEffects += 1; return false },
                requestScreenRecordingAccess: { sideEffects += 1; return false },
                hasAccessibilityAccess: { sideEffects += 1; return false },
                requestAccessibilityAccess: { sideEffects += 1 },
                enableLaunchAtLogin: { sideEffects += 1; return .enabled },
                onFinish: { sideEffects += 1 }
            )
            #expect(setup.runIfNeeded().skipped)
            #expect(sideEffects == 0)
        }

        // Verify the live configuration also skips inside `swift test`.
        let suiteName = "com.supertools.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let live = InitialPermissionsSetup.live(isHosted: { false }, launchAtLogin: .live, defaults: defaults)
        #expect(live.runIfNeeded().skipped)
        #expect(!defaults.bool(forKey: InitialPermissionsSetup.completedKey))
    }

    @Test @MainActor func kindSwitchWaitsForConfirmationAndKeepsDraftsSeparate() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ClipboardStore(directory: directory, limitMode: .space)
        for index in 0..<800 { store.recordText("row \(index)") }
        let original = store.entries.map(\.id)
        let panel = SettingsPanel()
        panel.storageProvider = { store.storageUsage() }
        var applied: [NativeSettings] = []
        panel.onApply = { settings in
            applied.append(settings)
            try store.setLimits(mode: settings.clipboardLimitMode, historyLimit: settings.clipboardHistoryLimit,
                                storageLimitMB: settings.clipboardStorageLimitMB,
                                textLimit: settings.clipboardTextLimit, imageLimit: settings.clipboardImageLimit)
        }
        panel.selectClipboardSection()
        let root = try #require(panel.window?.contentView)
        let text = try #require(findView(id: "clipboard.text.count", as: NSTextField.self, in: root))
        let textSwitch = try #require(findView(id: "clipboard.text.switch", as: NSSwitch.self, in: root))
        let textApply = try #require(findView(id: "clipboard.text.apply", as: NSButton.self, in: root))
        let image = try #require(findView(id: "clipboard.image.count", as: NSTextField.self, in: root))
        let imageSwitch = try #require(findView(id: "clipboard.image.switch", as: NSSwitch.self, in: root))
        let imageApply = try #require(findView(id: "clipboard.image.apply", as: NSButton.self, in: root))

        #expect(text.isEnabled && text.isEditable && image.isEnabled && image.isEditable)
        #expect(textSwitch.state == .off && !textApply.isEnabled)
        textSwitch.performClick(nil)
        #expect(text.integerValue >= 800)
        #expect(textApply.isEnabled)
        #expect(applied.isEmpty)
        #expect(store.entries.map(\.id) == original)

        // Cancel, then enter a larger target before switching on again.
        textSwitch.performClick(nil)
        text.stringValue = "1000"
        panel.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: text))
        textSwitch.performClick(nil)
        #expect(text.stringValue == "1000")
        #expect(applied.isEmpty)

        image.stringValue = "50"
        imageSwitch.performClick(nil)
        imageApply.performClick(nil)
        #expect(applied.count == 1)
        #expect(applied.last?.clipboardTextLimit.isEnabled == false)
        #expect(applied.last?.clipboardImageLimit == ClipboardKindLimit(isEnabled: true, count: 50))
        #expect(textSwitch.state == .on && text.stringValue == "1000")
        textApply.performClick(nil)
        #expect(applied.last?.clipboardTextLimit == ClipboardKindLimit(isEnabled: true, count: 1000))
        #expect(store.entries.map(\.id) == original)

        text.stringValue = "200"
        panel.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: text))
        #expect(applied.count == 2)
        #expect(store.entries.map(\.id) == original)
        let handled = panel.control(text, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(handled)
        #expect(store.entries.map(\.id) == Array(original.prefix(200)))
        #expect(applied.last?.clipboardImageLimit == ClipboardKindLimit(isEnabled: true, count: 50))
    }

    @Test @MainActor func settingsPanelSwitchesLimitModesAndClampsDirectNumericEdits() throws {
        var applied: [NativeSettings] = []
        let initial = NativeSettings(
            imagePersistenceEnabled: true,
            clipboardLimitMode: .space,
            clipboardStorageLimitMB: 200,
            clipboardHistoryLimit: 200
        )
        let panel = SettingsPanel(settings: initial)
        panel.onApply = { updated in applied.append(updated) }
        panel.selectClipboardSection()

        panel.commitLimitText("350")
        #expect(applied.last?.clipboardLimitMode == .space)
        #expect(applied.last?.clipboardStorageLimitMB == 350)

        panel.commitLimitText("99999999999999999999999")
        #expect(applied.last?.clipboardStorageLimitMB == 4096)

        let countBeforeInvalid = applied.count
        panel.commitLimitText("abc")
        #expect(applied.count == countBeforeInvalid)

        panel.applyLimitMode(.count)
        #expect(applied.last?.clipboardLimitMode == .count)
        #expect(applied.last?.clipboardStorageLimitMB == 4096)

        panel.commitLimitText("1500")
        #expect(applied.last?.clipboardHistoryLimit == 1500)

        panel.commitLimitText("5")
        #expect(applied.last?.clipboardHistoryLimit == 20)
    }

    @Test @MainActor func functionKeysWorkWithoutModifiersWhileRegularKeysStillRequireOne() throws {
        let f1 = NativeShortcut(keyCode: 122, modifierFlags: [.function])
        #expect(f1.modifiers == 0)
        #expect(f1.isFunctionKey)
        #expect(f1.displayString == "F1")
        #expect(f1.menuModifiers.isEmpty)
        #expect(f1.keyEquivalent == String(UnicodeScalar(NSF1FunctionKey)!))
        #expect(!f1.conflictsWithMenu)
        try f1.validate()

        // Every F1–F20 key is valid bare or with Shift alone.
        for code in NativeShortcut.functionKeyCodes {
            try NativeShortcut(keyCode: code, modifiers: 0).validate()
            try NativeShortcut(keyCode: code, modifiers: 512).validate()
        }
        #expect(NativeShortcut(keyCode: 122, modifiers: 512).displayString == "⇧F1")

        // Invalid modifier bits on a function key are still rejected.
        #expect(throws: NativeSettingsError.self) {
            try NativeShortcut(keyCode: 122, modifiers: 1).validate()
        }
        #expect(throws: NativeSettingsError.self) {
            try NativeShortcut(keyCode: 122, modifiers: -1).validate()
        }

        // Ordinary keys still require Command, Option, or Control.
        for shortcut in [
            NativeShortcut(keyCode: 0, modifiers: 0),    // bare A
            NativeShortcut(keyCode: 0, modifiers: 512),  // Shift+A
            NativeShortcut(keyCode: 49, modifiers: 0),   // bare Space
            NativeShortcut(keyCode: 19, modifiers: 0)    // bare 2
        ] {
            #expect(throws: NativeSettingsError.self) {
                try shortcut.validate()
            }
        }

        // Persistence round-trip and status menu rendering for bare F1.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(directory: directory)
        let custom = NativeSettings(captureShortcut: f1, historyShortcut: .history)
        try store.save(custom)
        #expect(try store.load().captureShortcut == f1)

        let delegate = CaptureAppDelegate()
        let menu = delegate.makeStatusMenu(includeUpdates: false)
        delegate.refreshStatusMenu(menu, settings: custom, hasScreenAccess: true)
        let captureItem = menu.item(withTitle: "框选 / 窗口截图")
        #expect(captureItem?.keyEquivalent == String(UnicodeScalar(NSF1FunctionKey)!))
        #expect(captureItem?.keyEquivalentModifierMask == [])
    }
}
