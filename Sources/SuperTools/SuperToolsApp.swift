import AppKit
import SuperCapture
import SuperClipboard
import UniformTypeIdentifiers

@main
@MainActor
enum SuperToolsApp {
    static func main() {
        // The OCR helper process runs from this same executable and never touches AppKit's run loop.
        if CommandLine.arguments.contains(OCRWorker.argument) {
            OCRWorker.run()
        }
        if CommandLine.arguments.contains(LiveActivityHelper.argument) {
            LiveActivityHelper.run()
        }
        if CommandLine.arguments.contains("--self-test") {
            SelfTest.run()
            return
        }
        let app = NSApplication.shared
        let delegate = CaptureAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class CaptureAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private final class ClearHistoryPanel: NSPanel {
        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown, event.charactersIgnoringModifiers == "\u{1b}" {
                orderOut(nil)
                return
            }
            super.sendEvent(event)
        }
    }

    private var statusItem: NSStatusItem?
    private var menuAppearanceObservation: NSKeyValueObservation?
    private var store: ClipboardStore?
    private var settingsStore: SettingsStore?
    private var monitor: PasteboardMonitor?
    private var overlay: OverlayWindowController?
    private var history: HistoryPanel?
    var settingsPanel: SettingsPanel?
    private var updater: Updater?
    private var keystrokes: KeystrokeCounter?
    private var protection: ProtectionOverrideController?
    private var updateItem: NSMenuItem?
    private let launchAtLogin = LaunchAtLoginController.live
    private let keys = GlobalHotKeys()
    private var hotKeysRegistered = false
    private let menuKeyTap = MenuKeyTap()
    private(set) var isStatusMenuOpen = false
    /// When the last capture was started, so the event tap and the Carbon hot
    /// key reporting the same key press start one capture, not two.
    private var lastCaptureTrigger: Date?
    private let ocr = CaptureAppDelegate.makeOCRService()
    private let notice = CopyNotice()
    private var ocrTask: Task<Void, Never>?
    private var copyChain: Task<Result<String?, Error>, Never>?
    private var ocrSequence = 0
    private var offeredPastePermission = false
    private var pendingInput = Data()
    private var discardingInput = false
    var settings = NativeSettings()
    private var clearConfirmation: NSPanel?

    /// Hosted mode is driven by the external desktop host over stdin/stdout;
    /// the update pipeline belongs to standalone mode only — the host owns
    /// the app bundle's lifecycle there.
    private var isHosted: Bool { CommandLine.arguments.contains("--hosted") }

    /// Posted by a second launch so a hidden status item can come back. A menu bar
    /// app without an icon has no other in-app way to reach its preferences.
    private static let showMenuBarRequest = Notification.Name("com.supertools.app.showMenuBar")

    /// Vision runs in a helper process (`SuperTools --ocr-worker`) started on the
    /// first request, so a recogniser broken by macOS purging its model cache can be
    /// replaced without restarting the app. The helper is not started at launch.
    nonisolated static func makeOCRService() -> OCRService {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.supertools.app", isDirectory: true)
        guard let executable = Bundle.main.executableURL else {
            Diagnostics.log("ocr: no executable URL; recognising in process")
            return OCRService(cacheDirectory: cacheRoot)
        }
        return OCRService(engine: OCRWorkerEngine(executableURL: executable), cacheDirectory: cacheRoot)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Diagnostics.log("launch: pid \(ProcessInfo.processInfo.processIdentifier) bundle=\(Bundle.main.bundleIdentifier ?? "nil")")
        Diagnostics.log("launch: screens=\(NSScreen.screens.count)")
        Diagnostics.log("launch: args=[\(CommandLine.arguments.dropFirst().joined(separator: " "))]")
        // A second launch is the only way back from a hidden menu bar icon, so it
        // asks the running instance to show the icon and exits. Starting a second copy
        // would instead collide on the same global hotkeys.
        if let id = Bundle.main.bundleIdentifier, !CommandLine.arguments.contains("--hosted") {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .map(\.processIdentifier)
                .filter { $0 != ProcessInfo.processInfo.processIdentifier }
            if !others.isEmpty {
                Diagnostics.log("launch: another instance running pid=\(others) — asking it to show the menu bar")
                DistributedNotificationCenter.default().postNotificationName(Self.showMenuBarRequest,
                                                                             object: id, userInfo: nil,
                                                                             deliverImmediately: true)
                fflush(stdout)
                Diagnostics.flush()
                exit(0)
            }
        }
        do {
            let settingsStore = try SettingsStore()
            let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: false)
            let cacheRoot = caches.appendingPathComponent("com.supertools.app", isDirectory: true)
            let (loaded, store) = try Self.loadClipboard(settingsStore: settingsStore, cacheRoot: cacheRoot)
            self.settingsStore = settingsStore
            settings = loaded
            if !isHosted { settings.resolveMenuConflicts() }
            self.store = store
            let monitor = PasteboardMonitor(store: store)
            self.monitor = monitor
            store.onError = { [weak self] error in self?.show(error) }
            monitor.onError = { [weak self] error in self?.show(error) }
            let overlay = OverlayWindowController()
            overlay.onSaveWithCompletion = { [weak self] image, didSave in
                self?.savePNG(image, didSave: didSave)
            }
            overlay.onCapture = { [weak self] image, textOnly in self?.captured(image, textOnly: textOnly) }
            overlay.onGrabCompleted = { [weak self] in
                // Dismiss the status menu only after the grab has frozen it into
                // the frames, ending the nested tracking loop so the overlay can
                // receive pointer and keyboard events cleanly.
                // Deliberately no NSApp.deactivate() here: deactivating and then
                // re-activating around the grab swapped the menu bar (and, on
                // notched displays, the safe area) twice per trigger, which read
                // as a whole-screen shake.
                self?.statusItem?.menu?.cancelTrackingWithoutAnimation()
            }
            overlay.onError = { [weak self] error in self?.show(error) }
            overlay.imageKey = settings.imageKey
            overlay.textKey = settings.textKey
            overlay.lastSelectionKey = settings.lastSelectionKey
            self.overlay = overlay
            let history = HistoryPanel(store: store, monitor: monitor)
            history.onNotice = { [weak self] message in self?.announce(message) }
            history.onError = { [weak self] error in self?.show(error) }
            history.onCopied = { [weak self] kind in self?.announce(kind == .image ? "图片已复制" : "已复制") }
            history.pasteOnSelect = settings.pasteOnSelect
            history.imageKey = settings.imageKey
            history.textKey = settings.textKey
            history.onRecognizeText = { [weak self] entry, completion in
                self?.recognizeHistoryEntry(entry, completion: completion)
            }
            history.onAutoPaste = { [weak self] target in self?.autoPaste(into: target) }
            self.history = history
            let settingsPanel = SettingsPanel(settings: settings, isHosted: isHosted)
            settingsPanel.onApply = { [weak self] updated in
                guard let self else { return }
                try self.applySettings(updated)
                self.emit("SUPERIU_NATIVE_SETTINGS ", self.settings)
            }
            self.settingsPanel = settingsPanel
            settingsPanel.onRequestScreenRecordingPermission = { [weak self] in
                guard let self else { return }
                NSApp.activate(ignoringOtherApps: true)
                if !CGRequestScreenCaptureAccess() {
                    self.openScreenRecordingSettings()
                }
                self.settingsPanel?.refreshScreenRecordingPermission()
                if let menu = self.statusItem?.menu {
                    self.refreshStatusMenu(menu, settings: self.settings,
                                           hasScreenAccess: CGPreflightScreenCaptureAccess())
                }
            }
            if !isHosted {
                let updater = Updater()
                updater.onStateChange = { [weak self] state in
                    self?.applyUpdateState(state)
                }
                // Updates install themselves once verified; the gate keeps an
                // install from replacing the app mid-capture.
                updater.installGate = { [weak self] in !(self?.overlay?.isCaptureActive ?? false) }
                updater.onUpToDate = { [weak self] in self?.announce("已是最新版本") }
                updater.onCheckFailed = { [weak self] message in self?.announce(message) }
                self.updater = updater
                settingsPanel.onCheckUpdates = { [weak self] in
                    self?.triggerManualUpdate()
                }
                settingsPanel.onRequestAccessibilityPermission = { [weak self] in
                    PasteSynthesizer.requestPermission()
                    PasteSynthesizer.openAccessibilitySettings()
                    self?.refreshMenuKeyTap()
                }
                settingsPanel.launchAtLoginStatus = { [weak self] in
                    self?.launchAtLogin.status ?? .unavailable
                }
                settingsPanel.onToggleLaunchAtLogin = { [weak self] enabled in
                    guard let self else { return }
                    let status = try self.launchAtLogin.setEnabled(enabled)
                    Diagnostics.log("launchAtLogin: enabled=\(enabled) status=\(status)")
                }
                settingsPanel.onOpenLoginItemsSettings = { [weak self] in
                    self?.launchAtLogin.openSettings()
                }
            }
            settingsPanel.storageProvider = { [weak store] in store?.storageUsage() }
            if !isHosted {
                let keystrokes = KeystrokeCounter(store: try KeystrokeStore())
                keystrokes.onChange = { [weak self] in
                    guard let panel = self?.settingsPanel, panel.window?.isVisible == true else { return }
                    panel.refreshKeystrokes()
                }
                settingsPanel.keystrokeProvider = { [weak keystrokes] in keystrokes?.current() ?? KeystrokeTally() }
                self.keystrokes = keystrokes
                keystrokes.setEnabled(settings.keystrokeStatsEnabled)
                let protection = try ProtectionOverrideController()
                protection.onChange = { [weak self] state in self?.settingsPanel?.protectionState = state }
                settingsPanel.protectionState = protection.state
                settingsPanel.onPrepareProtection = { [weak protection] in await protection?.prepare() ?? .cancelled }
                settingsPanel.onRetryProtection = { [weak protection] in protection?.retry() }
                self.protection = protection
            }
            installMenu()
            observeShowMenuBarRequest()
            keys.capture = { [weak self] in self?.triggerCapture() }
            menuKeyTap.onCapture = { [weak self] in self?.triggerCapture() }
            menuKeyTap.onTrustChange = { [weak self] _ in
                self?.settingsPanel?.refreshAccessibilityPermission()
            }
            menuKeyTap.allowsInterceptWhileActive = { [weak self] in
                guard let self else { return false }
                return self.isStatusMenuOpen && !(self.settingsPanel?.isRecordingShortcut ?? false)
            }
            keys.history = { [weak self] in self?.showHistory() }
            if !isHosted {
                do {
                    try keys.start(capture: settings.captureShortcut, history: settings.historyShortcut)
                    hotKeysRegistered = true
                    refreshMenuKeyTap()
                } catch {
                    fputs("SuperTools: \(error.localizedDescription)\n", stderr)
                    announce(error.localizedDescription)
                }
            }
            monitor.start()
            updater?.start(autoCheck: settings.autoCheckUpdates, autoDownload: settings.autoDownloadUpdates)
            protection?.setEnabled(settings.hideProtectionOverride)
            if !isHosted {
                DispatchQueue.main.async { [weak self] in
                    self?.runInitialPermissionsSetupIfNeeded()
                }
            }
            if isHosted {
                FileHandle.standardInput.readabilityHandler = { [weak self] handle in
                    // Foundation can wait for a full 4096 bytes on an open pipe.
                    // The host waits for our response before sending its next line.
                    var bytes = [UInt8](repeating: 0, count: 4096)
                    let count = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
                    guard count >= 0 else {
                        if errno == EINTR || errno == EAGAIN { return }
                        perror("SuperTools stdin")
                        DispatchQueue.main.async { NSApp.terminate(nil) }
                        return
                    }
                    let data = Data(bytes.prefix(count))
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if data.isEmpty {
                            NSApp.terminate(nil)
                            return
                        }
                        self.receiveInput(data)
                    }
                }
            }
            print("SUPERIU_NATIVE_READY")
            fflush(stdout)
            // No warm-up at launch: Vision loads its recogniser on the first image that
            // contains text, and every capture already runs a background OCR pass to
            // index the clipboard entry. Paying the load there keeps a ~30 MB model out
            // of the process for anyone who never captures a screenshot.
        } catch {
            fputs("SuperTools: \(error.localizedDescription)\n", stderr)
            if !isHosted, settingsStore == nil {
                let alert = NSAlert()
                alert.messageText = "无法载入设置或剪贴板历史，SuperTools 将退出"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "退出")
                alert.runModal()
            }
            NSApp.terminate(nil)
        }
    }

    private func runInitialPermissionsSetupIfNeeded() {
        let setup = InitialPermissionsSetup.live(
            isHosted: { [weak self] in self?.isHosted ?? true },
            launchAtLogin: launchAtLogin,
            onFinish: { [weak self] in
                guard let self else { return }
                self.refreshMenuKeyTap()
                self.settingsPanel?.refreshPermissions()
                if let menu = self.statusItem?.menu {
                    self.refreshStatusMenu(menu, settings: self.settings,
                                           hasScreenAccess: CGPreflightScreenCaptureAccess())
                }
            }
        )
        _ = setup.runIfNeeded()
    }

    private func refreshMenuKeyTap() {
        let enabled = Self.shouldEnableMenuKeyTap(isHosted: isHosted, hotKeysRegistered: hotKeysRegistered)
        menuKeyTap.update(enabled: enabled, shortcut: settings.captureShortcut)
    }

    static func shouldEnableMenuKeyTap(isHosted: Bool, hotKeysRegistered: Bool) -> Bool {
        // MenuKeyTap itself checks AXIsProcessTrusted() before installing and
        // quietly rechecks every 5 s so a grant made later takes effect without
        // relaunching or prompting.
        !isHosted && hotKeysRegistered
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard settingsPanel != nil else { return }
        refreshMenuKeyTap()
        settingsPanel?.refreshPermissions()
        if let menu = statusItem?.menu {
            refreshStatusMenu(menu, settings: settings, hasScreenAccess: CGPreflightScreenCaptureAccess())
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        handleReopen()
    }

    @discardableResult
    func handleReopen(isHosted hostedOverride: Bool? = nil) -> Bool {
        guard !(hostedOverride ?? isHosted), settingsPanel != nil else { return false }
        revealMenuBar(reason: "reopen")
        return true
    }

    private func applySettings(_ configuration: NativeSettings) throws {
        guard let store else { throw NativeSettingsError.unavailable }
        try configuration.validate()
        if !isHosted, configuration.captureShortcut.conflictsWithMenu || configuration.historyShortcut.conflictsWithMenu {
            throw NativeSettingsError.reservedMenuShortcut
        }
        let enablingPaste = configuration.pasteOnSelect && !settings.pasteOnSelect
        try keys.configure(capture: configuration.captureShortcut, history: configuration.historyShortcut) {
            try store.setLimits(mode: configuration.clipboardLimitMode,
                                historyLimit: configuration.clipboardHistoryLimit,
                                storageLimitMB: configuration.clipboardStorageLimitMB,
                                textLimit: configuration.clipboardTextLimit,
                                imageLimit: configuration.clipboardImageLimit)
            try store.setImagePersistenceEnabled(configuration.imagePersistenceEnabled)
        }
        hotKeysRegistered = true
        settings = configuration
        settings.imagePersistenceEnabled = store.imagePersistenceEnabled
        overlay?.imageKey = settings.imageKey
        overlay?.textKey = settings.textKey
        overlay?.lastSelectionKey = settings.lastSelectionKey
        history?.pasteOnSelect = settings.pasteOnSelect
        history?.imageKey = settings.imageKey
        history?.textKey = settings.textKey
        refreshMenuKeyTap()
        try settingsStore?.save(settings)
        keystrokes?.setEnabled(settings.keystrokeStatsEnabled)
        protection?.setEnabled(settings.hideProtectionOverride)
        // Turning auto-paste on is the moment to ask: the user just expressed intent,
        // and the prompt is what puts the app into the Accessibility list at all.
        if enablingPaste, !PasteSynthesizer.isTrusted {
            PasteSynthesizer.requestPermission()
            PasteSynthesizer.openAccessibilitySettings()
        }
        applyMenuBarVisibility()
        updater?.preferencesChanged(check: settings.autoCheckUpdates, download: settings.autoDownloadUpdates)
        settingsPanel?.update(settings: settings)
        history?.reload()
    }

    static func loadClipboard(settingsStore: SettingsStore, cacheRoot: URL) throws
        -> (settings: NativeSettings, store: ClipboardStore) {
        // Opening an index already reconciles limits and removes files. Fail before
        // touching the cache if settings are unreadable or invalid. Only a missing
        // settings file may inherit persistence from a pre-existing history index.
        let persisted = try settingsStore.loadIfPresent()
        var settings = persisted ?? NativeSettings()
        let restoreHistory = persisted?.imagePersistenceEnabled ?? true
        // Keep Vision's compiled models in the parent outside clipboard cleanup.
        let directory = cacheRoot.appendingPathComponent("clipboard", isDirectory: true)
        if restoreHistory { migrateLegacyCache(from: cacheRoot, into: directory) }
        let store = try ClipboardStore(directory: directory,
                                       limitMode: settings.clipboardLimitMode,
                                       historyLimit: settings.clipboardHistoryLimit,
                                       storageLimitMB: settings.clipboardStorageLimitMB,
                                       textLimit: settings.clipboardTextLimit,
                                       imageLimit: settings.clipboardImageLimit,
                                       restoreHistory: restoreHistory)
        if settings.imagePersistenceEnabled {
            try store.setImagePersistenceEnabled(true)
        }
        settings.imagePersistenceEnabled = store.imagePersistenceEnabled
        return (settings, store)
    }

    /// History used to live directly beside macOS's own caches in the bundle-id
    /// directory. Move it into `clipboard/` once, so the store's cleanup cannot
    /// reach the Vision model cache that shares the parent directory.
    private static func migrateLegacyCache(from root: URL, into directory: URL) {
        let fileManager = FileManager.default
        let legacyIndex = root.appendingPathComponent("history.json")
        let newIndex = directory.appendingPathComponent("history.json")
        guard fileManager.fileExists(atPath: legacyIndex.path),
              !fileManager.fileExists(atPath: newIndex.path) else { return }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
            for name in try fileManager.contentsOfDirectory(atPath: root.path) where isImageCacheName(name) {
                try fileManager.moveItem(at: root.appendingPathComponent(name),
                                         to: directory.appendingPathComponent(name))
            }
            try fileManager.moveItem(at: legacyIndex, to: newIndex)
            Diagnostics.log("store: migrated legacy cache into \(directory.lastPathComponent)")
        } catch {
            Diagnostics.log("store: legacy cache migration failed — \(error.localizedDescription)")
        }
    }

    private static func isImageCacheName(_ name: String) -> Bool {
        guard name.count == 68, name.hasSuffix(".png") else { return false }
        return name.dropLast(4).utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func receiveInput(_ data: Data) {
        for byte in data {
            if byte == 10 {
                if discardingInput {
                    discardingInput = false
                    continue
                }
                if pendingInput.last == 13 { pendingInput.removeLast() }
                let line = pendingInput
                pendingInput.removeAll(keepingCapacity: true)
                if line == Data("quit".utf8) {
                    NSApp.terminate(nil)
                    return
                }
                handleRequest(line)
            } else if !discardingInput {
                guard pendingInput.count < 8192 else {
                    pendingInput.removeAll(keepingCapacity: true)
                    discardingInput = true
                    emit("SUPERIU_NATIVE_RESPONSE ", NativeResponse(id: 0, ok: false,
                                                                   error: NativeSettingsError.lineTooLong.localizedDescription))
                    continue
                }
                pendingInput.append(byte)
            }
        }
    }

    private func handleRequest(_ data: Data) {
        let decoder = JSONDecoder()
        let id = (try? decoder.decode(NativeRequestID.self, from: data).id) ?? 0
        do {
            guard id > 0 else { throw NativeSettingsError.invalidRequest }
            let request = try decoder.decode(NativeRequest.self, from: data)
            guard let store else { throw NativeSettingsError.unavailable }
            switch request.action {
            case "getSettings":
                break
            case "configure":
                guard let configuration = request.settings else { throw NativeSettingsError.invalidRequest }
                try applySettings(configuration)
            case "clearHistory":
                try store.clear()
                dismissClearConfirmation()
                history?.reload()
            default:
                throw NativeSettingsError.invalidRequest
            }
            settings.imagePersistenceEnabled = store.imagePersistenceEnabled
            emit("SUPERIU_NATIVE_RESPONSE ", NativeResponse(id: id, ok: true, settings: settings))
        } catch {
            let message = error is DecodingError ? NativeSettingsError.invalidRequest.localizedDescription
                                                : error.localizedDescription
            emit("SUPERIU_NATIVE_RESPONSE ", NativeResponse(id: id > 0 ? id : 0, ok: false, error: message))
        }
    }

    private func emit<Value: Encodable>(_ prefix: String, _ value: Value) {
        do {
            let data = try JSONEncoder().encode(value)
            print(prefix + String(decoding: data, as: UTF8.self))
            fflush(stdout)
        } catch {
            fputs("SuperTools response: \(error.localizedDescription)\n", stderr)
        }
    }

    private static func menuBarImage(for appearance: NSAppearance) -> NSImage {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let name = dark ? "MenuBarIcon-Dark" : "MenuBarIcon"
        if let url = Bundle.main.url(forResource: name, withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            // Template tinting would turn the dark eyes and white face the same color.
            image.isTemplate = false
            image.size = NSSize(width: 18, height: 18)
            image.accessibilityDescription = "SuperTools"
            return image
        }
        return NSImage(systemSymbolName: "viewfinder", accessibilityDescription: "SuperTools") ?? NSImage()
    }

    private func installMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // The menu bar can differ from the app's appearance depending on the wallpaper.
        menuAppearanceObservation = item.button?.observe(\.effectiveAppearance, options: [.initial, .new]) { button, _ in
            MainActor.assumeIsolated {
                button.image = Self.menuBarImage(for: button.effectiveAppearance)
            }
        }
        item.menu = makeStatusMenu()
        statusItem = item
        applyMenuBarVisibility()
    }

    func makeStatusMenu(includeUpdates: Bool? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(action("框选 / 窗口截图", #selector(capture)))
        menu.addItem(action("剪贴板历史", #selector(showHistory)))
        menu.addItem(action("清空历史…", #selector(clearHistory)))
        menu.addItem(action("偏好设置…", #selector(showSettings), keyEquivalent: ","))
        if includeUpdates ?? !isHosted {
            let state = updater?.state ?? .idle
            let update = action(state.actionTitle, #selector(triggerManualUpdate))
            update.isEnabled = state.isActionEnabled
            menu.addItem(update)
            updateItem = update
        } else {
            updateItem = nil
        }
        menu.addItem(action("退出 SuperTools", #selector(quit), keyEquivalent: "q"))
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshStatusMenu(menu, settings: settings, hasScreenAccess: CGPreflightScreenCaptureAccess())
        let counter = keystrokes.flatMap { $0.isRunning ? $0 : nil }
        refreshKeystrokeItem(menu, title: counter?.current().todayText(Date(), calendar: KeystrokeCounter.calendar))
        refreshMenuKeyTap()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isStatusMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isStatusMenuOpen = false
    }

    func refreshStatusMenu(_ menu: NSMenu, settings: NativeSettings, hasScreenAccess: Bool) {
        let permissionAction = #selector(openScreenRecordingSettings)
        let permissionItem = menu.items.first { $0.action == permissionAction }
        if hasScreenAccess {
            if let permissionItem { menu.removeItem(permissionItem) }
        } else if permissionItem == nil {
            menu.insertItem(action("打开屏幕录制权限设置…", permissionAction), at: 0)
        }
        for (selector, shortcut) in [(#selector(capture), settings.captureShortcut),
                                     (#selector(showHistory), settings.historyShortcut)] {
            let item = menu.items.first { $0.action == selector }
            item?.keyEquivalent = shortcut.keyEquivalent
            item?.keyEquivalentModifierMask = shortcut.menuModifiers
        }
    }

    /// Today's total, above the preferences item; gone while counting is off.
    func refreshKeystrokeItem(_ menu: NSMenu, title: String?) {
        let selector = #selector(showKeystrokes)
        let existing = menu.items.first { $0.action == selector }
        guard let title else {
            if let existing { menu.removeItem(existing) }
            return
        }
        if let existing {
            existing.title = title
        } else {
            let index = menu.items.firstIndex { $0.action == #selector(showSettings) } ?? menu.items.count
            menu.insertItem(action(title, selector), at: index)
        }
    }

    private func action(_ title: String, _ selector: Selector, keyEquivalent: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: keyEquivalent)
        item.target = self
        return item
    }

    @objc private func openScreenRecordingSettings() {
        Diagnostics.log("openScreenRecordingSettings: preflight=\(CGPreflightScreenCaptureAccess())")
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }

    /// Distribute the visibility of the status item from the persisted setting. The
    /// item stays allocated while hidden so `announce` can still post accessibility
    /// announcements through its button.
    private func applyMenuBarVisibility() {
        guard let statusItem else { return }
        let visible = !settings.hideMenuBarIcon
        guard statusItem.isVisible != visible else { return }
        statusItem.isVisible = visible
        Diagnostics.log("menu: status item visible=\(visible)")
    }

    private func observeShowMenuBarRequest() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.showMenuBarRequest, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.revealMenuBar() }
        }
    }

    /// A reopen or second launch brings back a hidden status item and opens
    /// preferences so the user always has a direct entry point.
    private func revealMenuBar(reason: String = "second launch") {
        Diagnostics.log("menu: reveal requested by \(reason)")
        if settings.hideMenuBarIcon {
            settings.hideMenuBarIcon = false
            try? settingsStore?.save(settings)
            applyMenuBarVisibility()
            settingsPanel?.update(settings: settings)
        }
        showSettings()
    }

    /// Hot key and event tap entry point. Both can report the same key press
    /// (the tap catches it, and the Carbon hot key may still arrive once the
    /// key is released), so a second trigger within the window is dropped.
    private func triggerCapture() {
        let now = Date()
        if let last = lastCaptureTrigger, now.timeIntervalSince(last) < Self.duplicateTriggerWindow {
            Diagnostics.log("capture: duplicate trigger ignored")
            return
        }
        lastCaptureTrigger = now
        capture()
    }

    static let duplicateTriggerWindow: TimeInterval = 0.5

    @objc private func capture() {
        Diagnostics.log("menu: capture")
        cancelRecognition()
        dismissTransientPanels()
        guard ensureScreenRecordingPermission() else { return }
        overlay?.present()
    }

    /// Clears away what belongs to the moment before a capture. The settings
    /// window stays: the user opened it, so it is screenshot content like any
    /// other app's window (see `ScreenGrabber.capture`).
    func dismissTransientPanels() {
        dismissClearConfirmation()
        notice.close()
        history?.window?.orderOut(nil)
    }

    /// Warm the capture path before the hotkey path.
    ///
    /// Screen recording is a modal TCC prompt the first time, and it is granted to
    /// the calling bundle while the app is frontmost. Requesting it lazily inside a
    /// hotkey callback (a background app) can leave the prompt unanswerable, so the
    /// menu item asks for it explicitly and points at System Settings on refusal.
    private func ensureScreenRecordingPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        statusItem?.menu?.cancelTrackingWithoutAnimation()
        Diagnostics.log("permission: requesting screen recording access")
        NSApp.activate(ignoringOtherApps: true)
        if CGRequestScreenCaptureAccess() {
            Diagnostics.log("permission: granted")
            return true
        }
        Diagnostics.log("permission: denied")
        notice.showRecoverableNotice(title: "需要屏幕录制权限", message: "请允许 SuperTools 录制屏幕，然后重试。",
            action: .init(title: "打开设置", symbolName: "gearshape", isPrimary: true) { [weak self] in
                self?.openScreenRecordingSettings()
            })
        openScreenRecordingSettings()
        return false
    }

    @objc private func showHistory() {
        overlay?.cancel()
        // Checked before the panel takes focus, so the prompt lands on a window that
        // is actually frontmost; the panel still opens either way.
        // Pasting is on by default, so ask once per launch instead of nagging anyone
        // who prefers to press ⌘V themselves.
        if settings.pasteOnSelect, !PasteSynthesizer.isTrusted, !offeredPastePermission {
            offeredPastePermission = true
            PasteSynthesizer.requestPermission()
        }
        history?.present()
    }

    /// Text for a history image that was never indexed. The result is stored for
    /// search even if the panel has closed in the meantime.
    private func recognizeHistoryEntry(_ entry: ClipboardEntry,
                                       completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        guard let store, let url = entry.imageURL,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            completion(.failure(ClipboardError.missingEntry))
            return
        }
        cancelRecognition()
        // A capture still being recognised was just superseded; drop its progress HUD.
        notice.close()
        let sequence = ocrSequence
        ocrTask = Task { [weak self] in
            guard let self else { return }
            defer { if sequence == ocrSequence { ocrTask = nil } }
            do {
                let text = try await ocr.recognize(image, purpose: .interactive)
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw OCRFailure.empty }
                completion(.success(text))
                do { try store.attachOCR(text, to: entry.id) }
                catch { Diagnostics.log("ocr: index write failed") }
                history?.reload()
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Shared by the history panel's auto-paste and any future caller.
    private func autoPaste(into target: NSRunningApplication?) {
        Task { @MainActor in
            switch await PasteSynthesizer.paste(into: target) {
            case .pasted:
                Diagnostics.log("paster: done")
            case .permissionRequired:
                // The panel already closed; hand focus back so ⌘V lands where they were.
                target?.activate(options: [])
                announce("已复制，请按 ⌘V 粘贴；开启「辅助功能」权限后可自动粘贴")
            case .failed:
                show(PasteSynthesizerError.failed)
            }
        }
    }

    @objc private func showSettings() {
        overlay?.cancel()
        settingsPanel?.present(with: settings)
    }

    @objc private func showKeystrokes() {
        settingsPanel?.selectKeystrokesSection()
        showSettings()
    }

    func applyUpdateState(_ state: UpdateState) {
        Diagnostics.log("update: state=\(state)")
        updateItem?.title = state.actionTitle
        updateItem?.isEnabled = state.isActionEnabled
        settingsPanel?.updateUpdaterState(state)
    }

    @objc private func triggerManualUpdate() {
        guard let updater else { return }
        if case .available = updater.state {
            updater.downloadNow()
        } else {
            updater.checkNow(userInitiated: true)
        }
    }

    private func cancelRecognition() {
        ocrSequence += 1
        ocrTask?.cancel()
        ocrTask = nil
    }

    private func captured(_ image: CGImage, textOnly: Bool, historyID: String? = nil) {
        guard let monitor, let store else { return }
        cancelRecognition()
        let initialChange = monitor.changeCount
        // PNG-encoding and hashing a full-screen Retina capture takes a few hundred
        // milliseconds; doing it inline froze the UI right after the overlay closed.
        // It runs in the background now, chained so two quick captures still reach
        // the clipboard in the order they were taken.
        var copy: Task<Result<String?, Error>, Never>?
        if !textOnly {
            let previous = copyChain
            let job = Task { () -> Result<String?, Error> in
                _ = await previous?.value
                do { return .success(try await monitor.copyImageInBackground(image)) }
                catch { return .failure(error) }
            }
            copyChain = job
            copy = job
        }
        let sequence = ocrSequence
        ocrTask = Task { [weak self] in
            guard let self else { return }
            // Only the newest job owns the slot; a cancelled predecessor finishing
            // later must not clear a task that is already running.
            defer { if sequence == ocrSequence { ocrTask = nil } }
            var id = historyID
            if let copy {
                let result = await copy.value
                guard sequence == ocrSequence, !Task.isCancelled else { return }
                switch result {
                case .success(let copied):
                    id = copied
                    let thumb = store.entries.first { $0.id == copied }?.thumbnail
                    showCapture(image, thumbnail: thumb, id: copied, failure: nil)
                    guard copied != nil, OCRService.allows(image) else { return }
                case .failure(let error):
                    showCapture(image, thumbnail: nil, id: nil, failure: error)
                    return
                }
            }
            if textOnly {
                guard OCRService.allows(image) else {
                    notice.showRecoverableNotice(
                        title: "已跳过文字识别",
                        message: OCRFailure.imageTooTall.localizedDescription,
                        action: .init(title: "另存为 PNG", symbolName: "square.and.arrow.down") { [weak self] in
                            self?.savePNG(image)
                        }
                    )
                    return
                }
                // The first request in a process pays the whole recogniser load. Say so
                // instead of leaving the user staring at the same hint for 13 s.
                let prepared = await ocr.isPrepared
                guard sequence == ocrSequence, !Task.isCancelled else { return }
                notice.showOngoingOCR(title: "正在本地识别文字", detail: prepared ? "图片不会上传云端。" : "首次加载模型约需十几秒，图片不会上传云端。",
                                      compactRight: prepared ? "识别中…" : "首次加载约十几秒…") { [weak self] in
                    guard let self, self.ocrSequence == sequence else { return }
                    self.cancelRecognition()
                }
            }
            do {
                try Task.checkCancellation()
                let text = try await ocr.recognize(image, purpose: textOnly ? .interactive : .background)
                try Task.checkCancellation()
                guard sequence == ocrSequence else { return }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw OCRFailure.empty }
                if textOnly {
                    let copied = try monitor.copyText(text, ifUnchangedSince: initialChange)
                    notice.showOCRResult(text: text, copied: copied, onSave: { [weak self] in self?.savePNG(image) }) { [weak self] value in
                        do { try monitor.copyText(value) } catch { self?.show(error) }
                    }
                }
                if let id {
                    do { try store.attachOCR(text, to: id) }
                    catch { Diagnostics.log("ocr: index write failed") }
                    history?.reload()
                }
            } catch is CancellationError {
                // Superseded by a newer capture, or the app is terminating.
            } catch {
                // Indexing an image is best-effort: a picture with no text simply has
                // nothing to index, so it must not raise a visible error. Only the
                // explicit text action reports back to the user; a background failure
                // is still logged so a broken recogniser does not go unnoticed.
                if !textOnly, (error as? OCRFailure) != .empty {
                    Diagnostics.log("ocr: background index failed entry=\(id ?? "nil") \(error.localizedDescription)")
                }
                guard textOnly, sequence == ocrSequence, !Task.isCancelled else { return }
                notice.showRecoverableNotice(title: "取字未完成", message: error.localizedDescription,
                    action: .init(title: "另存为 PNG", symbolName: "square.and.arrow.down") { [weak self] in self?.savePNG(image) })
            }
        }
    }

    private func showCapture(_ image: CGImage, thumbnail: CGImage?, id: String?, failure: Error?) {
        let save: () -> Void = { [weak self] in self?.savePNG(image) }
        let allowsOCR = OCRService.allows(image)
        let recognize: (() -> Void)? = allowsOCR ? { [weak self] in self?.captured(image, textOnly: true, historyID: id) } : nil
        if id == nil {
            notice.showTallImageWarning(image: image, thumbnail: try? ImageDiskCache.thumbnail(image),
                                        heightPixels: image.height, failure: failure, ocrActionKey: settings.textKey,
                                        onSave: save, onOCR: recognize)
        } else {
            let metadata = allowsOCR ? "PNG" : "PNG · 超长已跳过 OCR"
            notice.showCapturePreview(image: image, thumbnail: thumbnail, dimensions: "\(image.width)×\(image.height)",
                                      metadata: metadata, ocrActionKey: settings.textKey, onSave: save, onOCR: recognize)
        }
    }

    private func savePNG(_ image: CGImage, didSave: (@MainActor () -> Void)? = nil) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let timestamp = DateFormatter()
        timestamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        panel.nameFieldStringValue = "SuperTools \(timestamp.string(from: Date())).png"
        let sequence = ocrSequence
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try ImageDiskCache.pngData(image).write(to: url, options: .atomic)
                    }.value
                    didSave?()
                    guard let self, self.ocrSequence == sequence else { return }
                    self.announce("PNG 已保存")
                } catch {
                    guard let self, self.ocrSequence == sequence else { return }
                    self.notice.showRecoverableNotice(title: "PNG 保存失败", message: error.localizedDescription, tone: .error,
                        action: .init(title: "重试", symbolName: "arrow.clockwise") { [weak self] in
                            self?.savePNG(image, didSave: didSave)
                        })
                }
            }
        }
    }

    @objc private func clearHistory() {
        // Present without a nested modal loop in the menu bar app.
        let panel = clearConfirmation ?? makeClearConfirmation()
        clearConfirmation = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    private func makeClearConfirmation() -> NSPanel {
        let panel = ClearHistoryPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 130),
                                      styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "清空剪贴板历史？"
        panel.isReleasedWhenClosed = false
        let message = NSTextField(wrappingLabelWithString: "历史条目和已缓存的图片将被删除。此操作无法撤销。")
        let cancel = NSButton(title: "取消", target: self, action: #selector(dismissClearConfirmation))
        cancel.keyEquivalent = "\r"
        let clear = NSButton(title: "清空历史", target: self, action: #selector(confirmClearHistory))
        clear.hasDestructiveAction = true
        clear.attributedTitle = NSAttributedString(string: clear.title, attributes: [.foregroundColor: NSColor.systemRed])
        let buttons = NSStackView(views: [cancel, clear])
        let stack = NSStackView(views: [message, buttons])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            message.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        panel.defaultButtonCell = cancel.cell as? NSButtonCell
        return panel
    }

    @objc private func dismissClearConfirmation() {
        clearConfirmation?.orderOut(nil)
    }

    @objc private func confirmClearHistory() {
        dismissClearConfirmation()
        do { try store?.clear(); history?.reload() } catch { show(error) }
    }

    private func announce(_ text: String, isError: Bool = false) {
        guard let button = statusItem?.button else { return }
        button.toolTip = text
        notice.show(text, isError: isError)
        NSAccessibility.post(element: button, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// Report an error without a blocking modal alert.
    ///
    /// A modal `NSAlert` runs a nested run loop, which deadlocks a menu bar app
    /// that has no key window: the alert can be drawn behind everything, the run
    /// loop never returns, and every later hotkey looks like it "did nothing".
    /// The HUD plus the runtime log keep the app responsive while still surfacing
    /// the failure.
    private func show(_ error: Error) {
        Diagnostics.log("error: \(error.localizedDescription)")
        announce(error.localizedDescription, isError: true)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    func applicationWillTerminate(_ notification: Notification) {
        FileHandle.standardInput.readabilityHandler = nil
        dismissClearConfirmation()
        ocrTask?.cancel()
        ocrTask = nil
        overlay?.stop()
        monitor?.stop()
        keys.stop()
        menuKeyTap.update(enabled: false, shortcut: settings.captureShortcut)
        updater?.stop()
        keystrokes?.suspend()
        protection?.stopForTermination()
        history?.close()
        settingsPanel?.close()
        notice.close()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        Diagnostics.flush()
    }
}
