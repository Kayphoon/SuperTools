import AppKit
import SuperCapture
import SuperClipboard

@main
@MainActor
enum SuperToolsApp {
    static func main() {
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
final class CaptureAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var menuAppearanceObservation: NSKeyValueObservation?
    private var store: ClipboardStore?
    private var settingsStore: SettingsStore?
    private var monitor: PasteboardMonitor?
    private var overlay: OverlayWindowController?
    private var history: HistoryPanel?
    private var settingsPanel: SettingsPanel?
    private var updater: Updater?
    private let keys = GlobalHotKeys()
    private let menuKeyTap = MenuKeyTap()
    /// When the last capture was started, so the event tap and the Carbon hot
    /// key reporting the same key press start one capture, not two.
    private var lastCaptureTrigger: Date?
    private var delayedCaptureWork: DispatchWorkItem?
    private let ocr = OCRService()
    private let notice = CopyNotice()
    private var ocrTask: Task<Void, Never>?
    private var copyChain: Task<Result<String?, Error>, Never>?
    private var ocrSequence = 0
    private var pendingInput = Data()
    private var discardingInput = false
    private var settings = NativeSettings()
    private var captureItem: NSMenuItem?
    private var historyItem: NSMenuItem?
    private var updateItem: NSMenuItem?

    /// Hosted mode is driven by the external desktop host over stdin/stdout;
    /// the update pipeline belongs to standalone mode only — the host owns
    /// the app bundle's lifecycle there.
    private var isHosted: Bool { CommandLine.arguments.contains("--hosted") }
    private var persistenceItem: NSMenuItem?
    private var hideMenuItem: NSMenuItem?
    private var clearItem: NSMenuItem?
    private var resetClear: DispatchWorkItem?

    /// Posted by a second launch so a hidden status item can come back. A menu bar
    /// app without an icon has no other in-app way to reach its preferences.
    private static let showMenuBarRequest = Notification.Name("com.supertools.app.showMenuBar")

    func applicationDidFinishLaunching(_ notification: Notification) {
        Diagnostics.log("launch: pid \(ProcessInfo.processInfo.processIdentifier) bundle=\(Bundle.main.bundleIdentifier ?? "nil")")
        Diagnostics.log("launch: screens=\(NSScreen.screens.count) screenAccess=\(CGPreflightScreenCaptureAccess())")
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
            self.settingsStore = settingsStore
            let hasPersistedSettings = FileManager.default.fileExists(atPath: settingsStore.fileURL.path)
            if hasPersistedSettings, let loaded = try? settingsStore.load() {
                settings = loaded
            }
            let caches = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: false)
            // macOS puts Vision's compiled-model cache in the bundle-id cache directory
            // (`com.supertools.app/com.apple.e5rt.e5bundlecache`), so the clipboard store
            // keeps its own subdirectory. The store deletes everything it does not own
            // when it reconciles; pointed at the parent, that used to remove the model
            // cache on every launch and make each one pay the ~13 s recogniser load.
            let cacheRoot = caches.appendingPathComponent("com.supertools.app", isDirectory: true)
            let storeDirectory = cacheRoot.appendingPathComponent("clipboard", isDirectory: true)
            Self.migrateLegacyCache(from: cacheRoot, into: storeDirectory)
            let store = try ClipboardStore(directory: storeDirectory,
                                           historyLimit: settings.clipboardHistoryLimit)
            self.store = store
            if hasPersistedSettings {
                try store.setImagePersistenceEnabled(settings.imagePersistenceEnabled)
            } else {
                settings.imagePersistenceEnabled = store.imagePersistenceEnabled
            }
            monitor = PasteboardMonitor(store: store)
            store.onError = { [weak self] error in self?.show(error) }
            monitor?.onError = { [weak self] error in self?.show(error) }
            let overlay = OverlayWindowController()
            overlay.onCapture = { [weak self] image, textOnly in self?.captured(image, textOnly: textOnly) }
            overlay.onError = { [weak self] error in self?.show(error) }
            overlay.imageKey = settings.imageKey
            overlay.textKey = settings.textKey
            self.overlay = overlay
            let history = HistoryPanel(store: store)
            history.onError = { [weak self] error in self?.show(error) }
            history.onCopied = { [weak self] kind in self?.announce(kind == .image ? "图片已复制" : "已复制") }
            history.pasteOnSelect = settings.pasteOnSelect
            history.onAutoPaste = { [weak self] target in self?.autoPaste(into: target) }
            self.history = history
            let settingsPanel = SettingsPanel(settings: settings)
            settingsPanel.onApply = { [weak self] updated in
                guard let self else { return }
                try self.applySettings(updated)
                self.emit("SUPERIU_NATIVE_SETTINGS ", self.settings)
            }
            self.settingsPanel = settingsPanel
            if !isHosted {
                let updater = Updater()
                updater.onStateChange = { [weak self] state in self?.updateStateChanged(state) }
                // Updates install themselves once verified; the gate keeps an
                // install from replacing the app mid-capture.
                updater.installGate = { [weak self] in !(self?.overlay?.isCaptureActive ?? false) }
                updater.onUpToDate = { [weak self] in self?.announce("已是最新版本") }
                updater.onCheckFailed = { [weak self] message in self?.announce(message) }
                self.updater = updater
            }
            settingsPanel.onCheckUpdates = { [weak self] in self?.updater?.checkNow(userInitiated: true) }
            settingsPanel.storageProvider = { [weak store] in store?.storageUsage() }
            installMenu()
            observeShowMenuBarRequest()
            keys.capture = { [weak self] in self?.triggerCapture() }
            menuKeyTap.onCapture = { [weak self] in self?.triggerCapture() }
            keys.history = { [weak self] in self?.showHistory() }
            let hosted = CommandLine.arguments.contains("--hosted")
            if !hosted {
                do {
                    try keys.start(capture: settings.captureShortcut, history: settings.historyShortcut)
                    // No permission prompt here: the tap only installs when the
                    // user enabled it and Accessibility is already granted.
                    menuKeyTap.update(enabled: settings.keepMenusOpen, shortcut: settings.captureShortcut)
                } catch {
                    fputs("SuperTools: \(error.localizedDescription)\n", stderr)
                    announce(error.localizedDescription)
                }
            }
            monitor?.start()
            updater?.start(autoCheck: settings.autoCheckUpdates, autoDownload: settings.autoDownloadUpdates)
            if hosted {
                FileHandle.standardInput.readabilityHandler = { [weak self] handle in
                    let data: Data
                    do { data = try handle.read(upToCount: 4096) ?? Data() } catch {
                        fputs("SuperTools stdin: \(error.localizedDescription)\n", stderr)
                        DispatchQueue.main.async { NSApp.terminate(nil) }
                        return
                    }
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
            NSApp.terminate(nil)
        }
    }

    private func applySettings(_ configuration: NativeSettings) throws {
        guard let store else { throw NativeSettingsError.unavailable }
        try configuration.validate()
        let menuTapTurnedOn = configuration.keepMenusOpen && !settings.keepMenusOpen
        try keys.configure(capture: configuration.captureShortcut, history: configuration.historyShortcut) {
            try store.setLimit(configuration.clipboardHistoryLimit)
            try store.setImagePersistenceEnabled(configuration.imagePersistenceEnabled)
        }
        settings = configuration
        settings.imagePersistenceEnabled = store.imagePersistenceEnabled
        overlay?.imageKey = settings.imageKey
        overlay?.textKey = settings.textKey
        history?.pasteOnSelect = settings.pasteOnSelect
        if !isHosted {
            menuKeyTap.update(enabled: settings.keepMenusOpen, shortcut: settings.captureShortcut)
        }
        try settingsStore?.save(settings)
        // Turning auto-paste on is the moment to ask: the user just expressed intent,
        // and the prompt is what puts the app into the Accessibility list at all.
        if settings.pasteOnSelect, !PasteSynthesizer.isTrusted {
            PasteSynthesizer.requestPermission()
            PasteSynthesizer.openAccessibilitySettings()
        } else if menuTapTurnedOn, !PasteSynthesizer.isTrusted {
            // Same moment for the menu tap: the user just turned it on.
            PasteSynthesizer.requestPermission()
            PasteSynthesizer.openAccessibilitySettings()
        }
        updateMenu()
        applyMenuBarVisibility()
        updater?.preferencesChanged(check: settings.autoCheckUpdates, download: settings.autoDownloadUpdates)
        settingsPanel?.update(settings: settings)
        history?.reload()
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
                resetClear?.cancel()
                clearItem?.title = "清空历史"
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
        let menu = NSMenu()
        let capture = action("截图", #selector(capture))
        menu.addItem(capture)
        captureItem = capture
        menu.addItem(action("3 秒后截图（可先打开菜单）", #selector(delayedCapture)))
        let history = action("剪贴板历史", #selector(showHistory))
        menu.addItem(history)
        historyItem = history
        menu.addItem(.separator())
        let persistence = action("保存图片历史到缓存（最多 25 张 / 50 MB）", #selector(togglePersistence))
        persistence.state = store?.imagePersistenceEnabled == true ? .on : .off
        menu.addItem(persistence)
        persistenceItem = persistence
        let clear = action("清空历史", #selector(clearHistory))
        menu.addItem(clear)
        clearItem = clear
        menu.addItem(.separator())
        menu.addItem(action("打开屏幕录制权限设置…", #selector(openScreenRecordingSettings)))
        menu.addItem(.separator())
        let preferences = action("设置…", #selector(showSettings))
        preferences.keyEquivalent = ","
        menu.addItem(preferences)
        if !isHosted {
            let update = action("检查更新…", #selector(updateMenuClicked))
            menu.addItem(update)
            updateItem = update
        }
        menu.addItem(.separator())
        let hideIcon = action("隐藏菜单栏图标", #selector(toggleMenuBarIcon))
        hideIcon.state = settings.hideMenuBarIcon ? .on : .off
        menu.addItem(hideIcon)
        hideMenuItem = hideIcon
        menu.addItem(.separator())
        menu.addItem(action("退出 SuperTools", #selector(quit)))
        item.menu = menu
        statusItem = item
        updateMenu()
        applyMenuBarVisibility()
    }

    private func updateMenu() {
        captureItem?.keyEquivalent = settings.captureShortcut.keyEquivalent
        captureItem?.keyEquivalentModifierMask = settings.captureShortcut.menuModifiers
        historyItem?.keyEquivalent = settings.historyShortcut.keyEquivalent
        historyItem?.keyEquivalentModifierMask = settings.historyShortcut.menuModifiers
        persistenceItem?.state = settings.imagePersistenceEnabled ? .on : .off
        hideMenuItem?.state = settings.hideMenuBarIcon ? .on : .off
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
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

    @objc private func toggleMenuBarIcon() {
        var updated = settings
        updated.hideMenuBarIcon.toggle()
        do {
            try applySettings(updated)
            if updated.hideMenuBarIcon {
                announce("菜单栏图标已隐藏。快捷键照常可用，再次打开 SuperTools 即可恢复。")
            } else {
                announce("菜单栏图标已恢复")
            }
        } catch { show(error) }
    }

    private func observeShowMenuBarRequest() {
        DistributedNotificationCenter.default().addObserver(
            forName: Self.showMenuBarRequest, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.revealMenuBar() }
        }
    }

    /// A second launch means the icon is hidden and the user wants it back.
    private func revealMenuBar() {
        Diagnostics.log("menu: reveal requested by a second launch")
        settings.hideMenuBarIcon = false
        try? settingsStore?.save(settings)
        updateMenu()
        applyMenuBarVisibility()
        settingsPanel?.update(settings: settings)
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

    /// Self-timer capture: the way to get a menu into the picture without the
    /// Accessibility permission. The user starts the timer, opens the menu, and
    /// the grab happens with no key press that could close it.
    @objc private func delayedCapture() {
        delayedCaptureWork?.cancel()
        announce("3 秒后截图，现在可以打开要截的菜单")
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            delayedCaptureWork = nil
            lastCaptureTrigger = Date()
            capture()
        }
        delayedCaptureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    @objc private func capture() {
        Diagnostics.log("menu: capture")
        delayedCaptureWork?.cancel()
        delayedCaptureWork = nil
        notice.close()
        history?.window?.orderOut(nil)
        settingsPanel?.window?.orderOut(nil)
        // A hotkey can also fire while this status menu is being tracked. Dismiss
        // the menu before grabbing, or it ends up in the screenshot.
        // Deliberately no NSApp.deactivate() here: deactivating and then
        // re-activating around the grab swapped the menu bar (and, on notched
        // displays, the safe area) twice per trigger, which read as a
        // whole-screen shake. Cancelling the menu tracking is enough; the
        // overlay's key-settling loop acquires the keyboard on its own.
        statusItem?.menu?.cancelTrackingWithoutAnimation()
        guard ensureScreenRecordingPermission() else { return }
        overlay?.present()
    }

    /// Warm the capture path before the hotkey path.
    ///
    /// Screen recording is a modal TCC prompt the first time, and it is granted to
    /// the calling bundle while the app is frontmost. Requesting it lazily inside a
    /// hotkey callback (a background app) can leave the prompt unanswerable, so the
    /// menu item asks for it explicitly and points at System Settings on refusal.
    private func ensureScreenRecordingPermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        Diagnostics.log("permission: requesting screen recording access")
        NSApp.activate(ignoringOtherApps: true)
        if CGRequestScreenCaptureAccess() {
            Diagnostics.log("permission: granted")
            return true
        }
        Diagnostics.log("permission: denied")
        announce("需要屏幕录制权限。请在系统设置 → 隐私与安全性 → 屏幕与系统录音中允许 SuperTools，然后重试。")
        openScreenRecordingSettings()
        return false
    }

    @objc private func showHistory() {
        overlay?.cancel()
        // Checked before the panel takes focus, so the prompt lands on a window that
        // is actually frontmost; the panel still opens either way.
        if settings.pasteOnSelect, !PasteSynthesizer.isTrusted {
            PasteSynthesizer.requestPermission()
        }
        history?.present()
    }

    /// Shared by the history panel's auto-paste and any future caller.
    private func autoPaste(into target: NSRunningApplication?) {
        Task { @MainActor in
            switch await PasteSynthesizer.paste(into: target) {
            case .pasted:
                Diagnostics.log("paster: done")
            case .permissionRequired:
                announce("已复制。开启「辅助功能」权限后可自动粘贴，正在打开设置…")
                PasteSynthesizer.openAccessibilitySettings()
            case .failed:
                show(PasteSynthesizerError.failed)
            }
        }
    }

    @objc private func showSettings() {
        overlay?.cancel()
        settingsPanel?.present(with: settings)
    }

    // MARK: - Updates

    private func updateStateChanged(_ state: UpdateState) {
        Diagnostics.log("update: state=\(state)")
        guard let updateItem else { return }
        switch state {
        case .idle, .upToDate, .failed:
            updateItem.title = "检查更新…"
            updateItem.isEnabled = true
        case .checking:
            updateItem.title = "正在检查更新…"
            updateItem.isEnabled = false
        case .available(let version):
            updateItem.title = "下载新版本 \(version)…"
            updateItem.isEnabled = true
        case .downloading(let version):
            updateItem.title = "正在下载 \(version)…"
            updateItem.isEnabled = false
        case .ready(let version):
            updateItem.title = "新版本 \(version) 将自动安装"
            updateItem.isEnabled = false
        case .installing:
            updateItem.title = "正在安装…"
            updateItem.isEnabled = false
        }
    }

    @objc private func updateMenuClicked() {
        guard let updater else { return }
        switch updater.state {
        case .available:
            updater.downloadNow()
        default:
            updater.checkNow(userInitiated: true)
        }
    }

    private func captured(_ image: CGImage, textOnly: Bool) {
        guard let monitor, let store else { return }
        let initialChange = NSPasteboard.general.changeCount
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
        // One job at a time, newest wins. A screenshot taken while a previous
        // recognition was still running used to be refused outright ("正在识别文字"),
        // which read as the hotkey being dead. Cancel the older job instead: its
        // only remaining work is filling in history text, and a stale result would
        // be attached to an entry the user has already scrolled past.
        ocrTask?.cancel()
        ocrSequence += 1
        let sequence = ocrSequence
        ocrTask = Task { [weak self] in
            guard let self else { return }
            // Only the newest job owns the slot; a cancelled predecessor finishing
            // later must not clear a task that is already running.
            defer { if sequence == ocrSequence { ocrTask = nil } }
            var id: String?
            if let copy {
                let result = await copy.value
                guard !Task.isCancelled else { return }
                switch result {
                case .success(nil):
                    announce("图片已复制，未加入历史")
                    return
                case .success(let copied):
                    id = copied
                    announce("图片已复制")
                case .failure(let error):
                    show(error)
                    return
                }
            }
            if textOnly {
                // The first request in a process pays the whole recogniser load. Say so
                // instead of leaving the user staring at the same hint for 13 s.
                let prepared = await ocr.isPrepared
                announce(prepared ? "正在识别文字…" : "首次识别需加载模型，可能要十几秒…")
            }
            do {
                try Task.checkCancellation()
                let text = try await ocr.recognize(image)
                try Task.checkCancellation()
                if textOnly {
                    guard !text.isEmpty else { throw OCRFailure.empty }
                    // Never clobber a newer copy made while Vision was running.
                    guard NSPasteboard.general.changeCount == initialChange else {
                        announce("剪贴板已改变，识别结果未覆盖新内容。")
                        return
                    }
                    try monitor.copyText(text)
                    announce("文字已复制")
                } else if let id {
                    store.attachOCR(text, to: id)
                    history?.reload()
                }
            } catch is CancellationError {
                // Superseded by a newer capture, or the app is terminating.
            } catch {
                // Indexing an image is best-effort: a picture with no text simply has
                // nothing to index, so it must not raise a visible error. Only the
                // explicit text action reports back to the user.
                if textOnly { show(error) }
            }
        }
    }

    @objc private func togglePersistence() {
        guard let store else { return }
        do {
            try store.setImagePersistenceEnabled(!store.imagePersistenceEnabled)
            settings.imagePersistenceEnabled = store.imagePersistenceEnabled
            try settingsStore?.save(settings)
            updateMenu()
            settingsPanel?.update(settings: settings)
            history?.reload()
            emit("SUPERIU_NATIVE_SETTINGS ", settings)
        } catch { show(error) }
    }

    @objc private func clearHistory() {
        guard let clearItem else { return }
        if clearItem.title != "确认清空历史" {
            clearItem.title = "确认清空历史"
            resetClear?.cancel()
            let reset = DispatchWorkItem { [weak self] in self?.clearItem?.title = "清空历史" }
            resetClear = reset
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: reset)
            statusItem?.menu?.cancelTrackingWithoutAnimation()
            statusItem?.button?.performClick(nil)
            return
        }
        resetClear?.cancel()
        clearItem.title = "清空历史"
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
        resetClear?.cancel()
        ocrTask?.cancel()
        ocrTask = nil
        overlay?.stop()
        monitor?.stop()
        keys.stop()
        menuKeyTap.update(enabled: false, shortcut: settings.captureShortcut)
        delayedCaptureWork?.cancel()
        updater?.stop()
        history?.close()
        settingsPanel?.close()
        notice.close()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        Diagnostics.flush()
    }
}
