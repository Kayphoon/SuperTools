import AppKit
import CoreGraphics
import QuartzCore
import SuperCapture
import SuperClipboard

/// Native settings pages on warm paper, with monospaced type, hairline rules
/// and a terracotta accent. The dark appearance uses warm charcoal.
///
/// The controller keeps its original contract with the app delegate:
/// `present(with:)`, `update(settings:)`, `onApply`, `close()`. All settings
/// still live in `NativeSettings`; this file is presentation only.
@MainActor
final class SettingsPanel: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private enum Section: Int, CaseIterable {
        case general, shortcuts, clipboard, keystrokes, protection, permissions, about

        var title: String {
            switch self {
            case .general: return "通用"
            case .shortcuts: return "快捷键"
            case .clipboard: return "剪贴板"
            case .keystrokes: return "敲键统计"
            case .protection: return "保护覆盖"
            case .permissions: return "权限"
            case .about: return "关于"
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .shortcuts: return "keyboard"
            case .clipboard: return "doc.on.clipboard"
            case .keystrokes: return "square.grid.3x3"
            case .protection: return "eye.slash"
            case .permissions: return "lock.shield"
            case .about: return "info.circle"
            }
        }

        var subtitle: String {
            switch self {
            case .general: return "菜单栏图标、历史粘贴与自动更新。"
            case .shortcuts: return "全局快捷键，以及截图后和历史里共用的确认键，都可以重新录制。"
            case .clipboard: return "图片原图缓存与历史上限设置。"
            case .keystrokes: return "每天敲了多少次键盘，一天一格。"
            case .protection: return "macOS 27.3 起，App 使用「系统与 App 保护覆盖」时菜单栏里的提示。"
            case .permissions: return "屏幕录制、辅助功能与开机自启动。"
            case .about: return ""
            }
        }
    }

    private enum RecordingTarget {
        case capture
        case history
        case imageKey
        case textKey
        case lastSelectionKey
    }

    // MARK: - Kami palette

    private static func dynamicColor(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    private static func srgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    private static let paper = dynamicColor(light: srgb(0xF6F4ED), dark: srgb(0x221F19))
    /// Sidebar: one step deeper than the canvas.
    private static let sidebarPaper = dynamicColor(light: srgb(0xEDEAE0), dark: srgb(0x1C1A15))
    /// Card surface: near-white warm paper; a lifted warm gray when dark.
    private static let card = dynamicColor(light: srgb(0xFDFCF9), dark: srgb(0x2C2921))
    /// Warm hairline (yellow-brown undertone gray, per Kami).
    private static let hairline = dynamicColor(light: srgb(0xDCD6C6), dark: srgb(0x443F34))
    private static let accent = srgb(0xC96442)
    private static let accentForeground = srgb(0x171510)
    /// Keycap fill.
    private static let keycap = dynamicColor(light: srgb(0xEFECDF), dark: srgb(0x3A362B))

    /// Layer-backed view whose fill/stroke are re-resolved in `updateLayer`,
    /// so the dynamic Kami colors follow light/dark appearance changes
    /// instead of freezing at the value they had when first set.
    private class PaperView: NSView {
        var fill: NSColor = .clear { didSet { needsDisplay = true } }
        var stroke: NSColor? { didSet { needsDisplay = true } }
        var strokeWidth: CGFloat = 1 { didSet { needsDisplay = true } }
        var corner: CGFloat = 0 { didSet { needsDisplay = true } }
        var onAppearanceChange: (() -> Void)?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
        }

        required init?(coder: NSCoder) { nil }

        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = stroke?.cgColor
            layer?.borderWidth = stroke == nil ? 0 : strokeWidth
            layer?.cornerRadius = corner
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            onAppearanceChange?()
        }
    }

    /// Warm-paper segmented control for switching between space-based and
    /// count-based clipboard history limits.
    private final class ModeSegmentedControl: PaperView {
        private final class SegmentItem: NSView {
            let mode: ClipboardLimitMode
            var onSelect: ((ClipboardLimitMode) -> Void)?
            private let pill = PaperView()
            private let label: NSTextField

            init(mode: ClipboardLimitMode, title: String) {
                self.mode = mode
                self.label = NSTextField(labelWithString: title)
                super.init(frame: .zero)
                pill.corner = 5
                pill.translatesAutoresizingMaskIntoConstraints = false
                addSubview(pill)
                label.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
                label.alignment = .center
                label.translatesAutoresizingMaskIntoConstraints = false
                addSubview(label)
                NSLayoutConstraint.activate([
                    pill.topAnchor.constraint(equalTo: topAnchor),
                    pill.leadingAnchor.constraint(equalTo: leadingAnchor),
                    pill.trailingAnchor.constraint(equalTo: trailingAnchor),
                    pill.bottomAnchor.constraint(equalTo: bottomAnchor),
                    label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
                    label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                    label.centerYAnchor.constraint(equalTo: centerYAnchor),
                    heightAnchor.constraint(equalToConstant: 22)
                ])
                setAccessibilityElement(true)
                setAccessibilityRole(.radioButton)
                setAccessibilityLabel(title)
            }

            required init?(coder: NSCoder) { nil }

            func setSelected(_ selected: Bool) {
                pill.fill = selected ? SettingsPanel.accent : .clear
                label.textColor = selected ? SettingsPanel.accentForeground : .labelColor
                setAccessibilityValue(selected)
            }

            override func mouseDown(with event: NSEvent) {
                onSelect?(mode)
            }
        }

        var onChange: ((ClipboardLimitMode) -> Void)?
        private let spaceItem = SegmentItem(mode: .space, title: "按空间")
        private let countItem = SegmentItem(mode: .count, title: "按条数")
        private(set) var selectedMode: ClipboardLimitMode = .space

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            fill = SettingsPanel.keycap
            stroke = SettingsPanel.hairline
            corner = 7
            spaceItem.onSelect = { [weak self] in self?.select($0, notify: true) }
            countItem.onSelect = { [weak self] in self?.select($0, notify: true) }
            let stack = NSStackView(views: [spaceItem, countItem])
            stack.orientation = .horizontal
            stack.spacing = 2
            stack.alignment = .centerY
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
                stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
                stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2)
            ])
            select(.space, notify: false)
        }

        required init?(coder: NSCoder) { nil }

        func select(_ mode: ClipboardLimitMode, notify: Bool = false) {
            let changed = mode != selectedMode
            selectedMode = mode
            spaceItem.setSelected(mode == .space)
            countItem.setSelected(mode == .count)
            if notify && changed { onChange?(mode) }
        }
    }

    /// Editable numeric input paired with a quiet unit suffix inside a rounded capsule.
    private final class EditableLimitCapsule: PaperView {
        let field = NSTextField(string: "")
        let unitLabel = NSTextField(labelWithString: "MB")

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            fill = SettingsPanel.keycap
            stroke = SettingsPanel.hairline
            corner = 6

            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.alignment = .right
            field.font = .monospacedSystemFont(ofSize: 12.5, weight: .medium)
            field.textColor = .labelColor
            field.usesSingleLineMode = true
            field.lineBreakMode = .byClipping
            field.translatesAutoresizingMaskIntoConstraints = false

            unitLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            unitLabel.textColor = .secondaryLabelColor
            unitLabel.setContentHuggingPriority(.required, for: .horizontal)
            unitLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            unitLabel.translatesAutoresizingMaskIntoConstraints = false

            addSubview(field)
            addSubview(unitLabel)
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 26),
                widthAnchor.constraint(equalToConstant: 92),
                unitLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                unitLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
                field.trailingAnchor.constraint(equalTo: unitLabel.leadingAnchor, constant: -4),
                field.centerYAnchor.constraint(equalTo: centerYAnchor)
            ])
        }

        required init?(coder: NSCoder) { nil }

        func setFocused(_ focused: Bool) {
            stroke = focused ? SettingsPanel.accent : SettingsPanel.hairline
            strokeWidth = focused ? 1.5 : 1
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(field)
        }
    }

    @MainActor
    private final class KindLimitEditor {
        let key: WritableKeyPath<NativeSettings, ClipboardKindLimit>
        let capsule = EditableLimitCapsule()
        let toggle = NSSwitch()
        let apply = NSButton(title: "应用", target: nil, action: nil)
        // Drafts stay local even when another setting causes a full refresh.
        var draft: KindLimitDraft?

        init(_ key: WritableKeyPath<NativeSettings, ClipboardKindLimit>) {
            self.key = key
        }

        func refresh(_ saved: ClipboardKindLimit) {
            let enabled = draft?.isEnabled ?? saved.isEnabled
            toggle.state = enabled ? .on : .off
            apply.isEnabled = enabled && draft != nil
            if capsule.field.currentEditor() == nil {
                capsule.field.stringValue = draft?.text ?? String(saved.recentCount)
            }
        }
    }

    /// One figure on the key-press page: symbol and name, the number, a quiet note.
    private final class MetricTile: PaperView {
        private let name: String
        private let valueLabel = NSTextField(labelWithString: "")
        private let noteLabel = NSTextField(labelWithString: "")

        init(symbol: String, name: String) {
            self.name = name
            super.init(frame: .zero)
            fill = SettingsPanel.card
            stroke = SettingsPanel.hairline
            corner = 10

            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            icon.contentTintColor = .secondaryLabelColor
            let nameLabel = NSTextField(labelWithString: name)
            nameLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            nameLabel.textColor = .secondaryLabelColor
            valueLabel.font = .monospacedSystemFont(ofSize: 22, weight: .bold)
            noteLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            noteLabel.textColor = .secondaryLabelColor
            for label in [nameLabel, valueLabel, noteLabel] {
                label.lineBreakMode = .byTruncatingTail
                // Must never widen the window, not even from a hidden page.
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            }
            for view in [icon, nameLabel, valueLabel, noteLabel] {
                view.translatesAutoresizingMaskIntoConstraints = false
                addSubview(view)
            }
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
                icon.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16),
                icon.heightAnchor.constraint(equalToConstant: 16),
                nameLabel.topAnchor.constraint(equalTo: topAnchor, constant: 12),
                nameLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
                nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
                valueLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 7),
                valueLabel.leadingAnchor.constraint(equalTo: icon.leadingAnchor),
                valueLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
                noteLabel.topAnchor.constraint(equalTo: valueLabel.bottomAnchor, constant: 3),
                noteLabel.leadingAnchor.constraint(equalTo: icon.leadingAnchor),
                noteLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
                noteLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
        }

        required init?(coder: NSCoder) { nil }

        func show(_ value: String?, note: String) {
            valueLabel.stringValue = value ?? "—"
            valueLabel.textColor = value == nil ? .tertiaryLabelColor : .labelColor
            noteLabel.stringValue = note
            setAccessibilityValue("\(name)：\(value ?? "没有记录")，\(note)")
        }
    }

    /// Thin 4 pt horizontal bar showing disk cache usage relative to the space cap.
    private final class StorageBarView: PaperView {
        private let fillView = PaperView()
        private var fillWidthConstraint: NSLayoutConstraint?
        private var ratio: CGFloat = 0

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            fill = SettingsPanel.keycap
            corner = 2
            wantsLayer = true
            layer?.masksToBounds = true
            fillView.fill = SettingsPanel.accent
            fillView.corner = 2
            fillView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(fillView)
            let width = fillView.widthAnchor.constraint(equalToConstant: 0)
            fillWidthConstraint = width
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: 4),
                widthAnchor.constraint(equalToConstant: 156),
                fillView.leadingAnchor.constraint(equalTo: leadingAnchor),
                fillView.topAnchor.constraint(equalTo: topAnchor),
                fillView.bottomAnchor.constraint(equalTo: bottomAnchor),
                width
            ])
        }

        required init?(coder: NSCoder) { nil }

        func setProgress(_ value: CGFloat) {
            ratio = min(max(value, 0), 1)
            fillWidthConstraint?.constant = bounds.width > 0 ? bounds.width * ratio : 156 * ratio
            needsLayout = true
        }

        override func layout() {
            super.layout()
            fillWidthConstraint?.constant = bounds.width * ratio
        }
    }

    /// One sidebar entry with hand-placed contents — a selection pill, the
    /// symbol in a fixed 16 pt slot, the label at a fixed offset — so every
    /// row lines up exactly. (An `NSButton` positions its image and title
    /// with its own internal insets, which is what made the old sidebar
    /// rows look scattered.)
    private final class SidebarRowView: NSView {
        let section: Section
        var onSelect: ((Section) -> Void)?
        private let pill = PaperView()
        private let iconView = NSImageView()
        private let titleLabel = NSTextField(labelWithString: "")

        init(section: Section) {
            self.section = section
            super.init(frame: .zero)
            pill.corner = 7
            pill.translatesAutoresizingMaskIntoConstraints = false
            addSubview(pill)
            iconView.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: section.title)
            iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
            iconView.translatesAutoresizingMaskIntoConstraints = false
            titleLabel.stringValue = section.title
            titleLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            titleLabel.translatesAutoresizingMaskIntoConstraints = false
            addSubview(iconView)
            addSubview(titleLabel)
            NSLayoutConstraint.activate([
                pill.topAnchor.constraint(equalTo: topAnchor),
                pill.leadingAnchor.constraint(equalTo: leadingAnchor),
                pill.trailingAnchor.constraint(equalTo: trailingAnchor),
                pill.bottomAnchor.constraint(equalTo: bottomAnchor),
                iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
                iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 16),
                iconView.heightAnchor.constraint(equalToConstant: 16),
                titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                heightAnchor.constraint(equalToConstant: 30)
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(section.title)
        }

        required init?(coder: NSCoder) { nil }

        func setSelected(_ selected: Bool) {
            pill.fill = selected ? SettingsPanel.accent : .clear
            let color: NSColor = selected ? SettingsPanel.accentForeground : .labelColor
            titleLabel.textColor = color
            iconView.contentTintColor = color
        }

        override func mouseDown(with event: NSEvent) {
            onSelect?(section)
        }
    }

    // MARK: - State

    private var settings: NativeSettings
    private let isHosted: Bool
    private var recordingTarget: RecordingTarget?
    private var keyMonitor: Any?
    private var currentSection: Section = .general

    // MARK: - Views

    private var sectionRows: [Section: SidebarRowView] = [:]
    private var sectionPages: [Section: NSView] = [:]
    private let contentContainer = NSView()

    private let captureValueLabel = NSTextField(labelWithString: "")
    private let historyValueLabel = NSTextField(labelWithString: "")
    private let imageKeyValueLabel = NSTextField(labelWithString: "")
    private let textKeyValueLabel = NSTextField(labelWithString: "")
    private let lastSelectionKeyValueLabel = NSTextField(labelWithString: "")
    private let recordCaptureButton = NSButton(title: "录制", target: nil, action: nil)
    private let recordHistoryButton = NSButton(title: "录制", target: nil, action: nil)
    private let recordImageKeyButton = NSButton(title: "录制", target: nil, action: nil)
    private let recordTextKeyButton = NSButton(title: "录制", target: nil, action: nil)
    private let recordLastSelectionKeyButton = NSButton(title: "录制", target: nil, action: nil)
    private let menuBarSwitch = NSSwitch()
    private let pasteSwitch = NSSwitch()
    private let screenRecordingStatus = NSTextField(labelWithString: "")
    private let screenRecordingButton = NSButton(title: "授权…", target: nil, action: nil)
    private let accessibilityStatus = NSTextField(labelWithString: "")
    private let accessibilityButton = NSButton(title: "授权…", target: nil, action: nil)
    private let launchAtLoginFootnote = NSTextField(wrappingLabelWithString: "")
    private let launchAtLoginSwitch = NSSwitch()
    private let launchAtLoginSettingsButton = NSButton(title: "去设置", target: nil, action: nil)
    private let launchAtLoginHostedLabel = NSTextField(labelWithString: "由宿主管理")
    private let autoCheckSwitch = NSSwitch()
    private let autoDownloadSwitch = NSSwitch()
    private let persistenceSwitch = NSSwitch()
    private let keystrokeSwitch = NSSwitch()
    private let keystrokeStateLabel = NSTextField(labelWithString: "")
    private lazy var keystrokeScroll = KeystrokeGridScrollView(grid: keystrokeGrid)
    private let keystrokeTotalLabel = NSTextField(labelWithString: "")
    private let todayTile = MetricTile(symbol: "keyboard", name: "今天")
    private let weekTile = MetricTile(symbol: "calendar", name: "近 7 天")
    private let monthTile = MetricTile(symbol: "calendar.badge.clock", name: "近 30 天")
    private let averageTile = MetricTile(symbol: "chart.bar", name: "日均")
    private let busiestTile = MetricTile(symbol: "trophy", name: "最多的一天")
    private let streakTile = MetricTile(symbol: "flame", name: "连续敲键")
    private let keystrokeGrid = KeystrokeGridView(emptyFill: SettingsPanel.keycap, outline: SettingsPanel.hairline)
    private let protectionSwitch = NSSwitch()
    private let protectionFootnote = NSTextField(wrappingLabelWithString: "")
    private let protectionStatus = NSTextField(labelWithString: "")
    private let protectionDetail = NSTextField(wrappingLabelWithString: "")
    private let protectionButton = NSButton(title: "授权…", target: nil, action: nil)
    private var isPreparingProtection = false
    private let limitModeControl = ModeSegmentedControl()
    private let limitRowTitleLabel = NSTextField(labelWithString: "")
    private let limitRowFootnoteLabel = NSTextField(wrappingLabelWithString: "")
    private let limitCapsule = EditableLimitCapsule()
    private let limitStepper = NSStepper()
    private let textLimit = KindLimitEditor(\.clipboardTextLimit)
    private let imageLimit = KindLimitEditor(\.clipboardImageLimit)
    private let storageRowFootnoteLabel = NSTextField(wrappingLabelWithString: "")
    private let storageBytesLabel = NSTextField(labelWithString: "")
    private let storageBar = StorageBarView()
    private let storageCountsLabel = NSTextField(labelWithString: "")
    private var revertingLimitField = false
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let updateButton = NSButton(title: "检查更新…", target: nil, action: nil)

    var onApply: ((NativeSettings) throws -> Void)?
    var onRequestScreenRecordingPermission: (() -> Void)?
    var onRequestAccessibilityPermission: (() -> Void)?
    var screenRecordingStatusProvider: (() -> Bool)? {
        didSet { refreshScreenRecordingPermission() }
    }
    var accessibilityStatusProvider: (() -> Bool)? {
        didSet { refreshAccessibilityPermission() }
    }
    var launchAtLoginStatus: (() -> LaunchAtLoginStatus)? {
        didSet { refreshLaunchAtLogin() }
    }
    var onToggleLaunchAtLogin: ((Bool) throws -> Void)?
    var onOpenLoginItemsSettings: (() -> Void)?
    var onCheckUpdates: (() -> Void)? {
        didSet { updateButton.isHidden = onCheckUpdates == nil }
    }
    var isRecordingShortcut: Bool { recordingTarget != nil }
    /// Wired by the app delegate to the clipboard store, for the storage row.
    var storageProvider: (() -> ClipboardStore.StorageUsage?)?
    /// Wired by the app delegate to the keystroke counter; reads up to now.
    var keystrokeProvider: (() -> KeystrokeTally)?
    /// Kept up to date by the app delegate.
    var protectionState = ProtectionOverrideState(availability: .unsupportedSystem) {
        didSet { refreshProtection() }
    }
    /// Asks for the access the feature needs before it is turned on.
    var onPrepareProtection: (() async -> ProtectionOverrideController.Preparation)?
    var onRetryProtection: (() -> Void)?
    /// Hosted mode neither counts key presses nor changes macOS's settings, so it
    /// has no pages for them.
    private var sections: [Section] {
        Section.allCases.filter { !isHosted || ($0 != .keystrokes && $0 != .protection) }
    }

    init(settings: NativeSettings = NativeSettings(), isHosted: Bool = false) {
        self.settings = settings
        self.isHosted = isHosted
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: Self.contentSize(for: .general)),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "SuperTools 设置"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        super.init(window: window)
        window.delegate = self
        setupViews(in: window)
        refreshUI()
    }

    required init?(coder: NSCoder) { nil }

    // MARK: - Layout

    private static let sidebarWidth: CGFloat = 178
    private static let pageInset: CGFloat = 28
    private static let keystrokeInset: CGFloat = 16

    /// The figures and the graph need more height than the other pages.
    private static func contentSize(for section: Section) -> NSSize {
        switch section {
        case .keystrokes: return NSSize(width: 680, height: 640)
        case .clipboard: return NSSize(width: 680, height: 580)
        default: return NSSize(width: 680, height: 470)
        }
    }

    /// Resizes around the top-left corner, so the sidebar stays under the pointer,
    /// and moves the window only as far as needed to stay on screen.
    private func fitWindow(to section: Section) {
        guard let window else { return }
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: Self.contentSize(for: section))).size
        guard window.frame.size != size else { return }
        var frame = NSRect(x: window.frame.minX, y: window.frame.maxY - size.height,
                           width: size.width, height: size.height)
        if window.isVisible, let screen = window.screen?.visibleFrame {
            frame.origin.x = max(screen.minX, min(frame.minX, screen.maxX - size.width))
            frame.origin.y = min(max(screen.minY, frame.minY), screen.maxY - size.height)
        }
        window.setFrame(frame, display: true, animate: window.isVisible
                        && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func setupViews(in window: NSWindow) {
        let root = PaperView()
        root.fill = Self.paper
        root.onAppearanceChange = { [weak self] in self?.refreshTheme() }
        window.contentView = root

        let sidebar = buildSidebar()
        root.addSubview(sidebar)
        root.addSubview(contentContainer)
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
            contentContainer.topAnchor.constraint(equalTo: root.topAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        for section in sections {
            let page = buildPage(for: section)
            page.isHidden = section != currentSection
            page.wantsLayer = true
            contentContainer.addSubview(page)
            page.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                page.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                page.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                page.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor)
            ])
            sectionPages[section] = page
        }

        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 28),
            statusLabel.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -28),
            statusLabel.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor, constant: -16)
        ])
        selectSection(.general)
    }

    private func buildSidebar() -> NSView {
        let sidebar = PaperView()
        sidebar.fill = Self.sidebarPaper

        // Header and menu rows share one leading edge: app icon, then the
        // name and version stacked beside it, left-aligned like the rows.
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 36).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let name = NSTextField(labelWithString: "SuperTools")
        name.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        let versionText = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            .map { "版本 \($0)" } ?? ""
        let version = NSTextField(labelWithString: versionText)
        version.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        version.textColor = .secondaryLabelColor

        let nameStack = NSStackView(views: [name, version])
        nameStack.orientation = .vertical
        nameStack.alignment = .leading
        nameStack.spacing = 1

        let header = NSStackView(views: [icon, nameStack])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 9

        var rows: [NSView] = []
        for section in sections {
            let row = SidebarRowView(section: section)
            row.onSelect = { [weak self] selected in self?.selectSection(selected) }
            sectionRows[section] = row
            rows.append(row)
        }
        let list = NSStackView(views: rows)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 3
        for row in rows {
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }

        let stack = NSStackView(views: [header, list])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        list.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        sidebar.addSubview(stack)
        NSLayoutConstraint.activate([
            // Same top line as the page titles; clears the traffic lights.
            stack.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 30),
            stack.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -14)
        ])
        return sidebar
    }

    /// One section page: title, quiet subtitle, then paper cards.
    private func buildPage(for section: Section) -> NSView {
        let page = NSView()
        let title = NSTextField(labelWithString: section.title)
        title.font = .monospacedSystemFont(ofSize: 20, weight: .semibold)
        let header: NSView = section == .keystrokes ? buildKeystrokeHeader(title: title) : title
        var views: [NSView] = [header]
        if !section.subtitle.isEmpty {
            let subtitle = NSTextField(wrappingLabelWithString: section.subtitle)
            subtitle.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            subtitle.textColor = .secondaryLabelColor
            views.append(subtitle)
        }
        switch section {
        case .general: views.append(buildGeneralCard())
        case .shortcuts: views.append(contentsOf: buildShortcutCards())
        case .clipboard: views.append(buildClipboardCard())
        case .keystrokes: views.append(contentsOf: buildKeystrokeViews())
        case .protection: views.append(buildProtectionCard())
        case .permissions: views.append(buildPermissionsCard())
        case .about: views.append(buildAboutCard())
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        if !section.subtitle.isEmpty {
            stack.setCustomSpacing(6, after: header)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: page.topAnchor, constant: 30),
            stack.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: Self.pageInset),
            stack.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -Self.pageInset)
        ])
        for view in views where view !== title {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return page
    }

    // MARK: - Card & row helpers

    /// A paper card: warm surface, one hairline border, rows split by hairlines.
    private func card(rows: [NSView]) -> NSView {
        let container = PaperView()
        container.fill = Self.card
        container.stroke = Self.hairline
        container.corner = 10

        var children: [NSView] = []
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let rule = PaperView()
                rule.fill = Self.hairline
                rule.translatesAutoresizingMaskIntoConstraints = false
                rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
                children.append(rule)
            }
            children.append(row)
        }
        let stack = NSStackView(views: children)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4)
        ])
        for child in children {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return container
    }

    /// Secondary 11 pt text with extra leading for wrapped Chinese footnotes.
    private func footnoteLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        setFootnote(label, text: text)
        return label
    }

    private func setFootnote(_ label: NSTextField, text: String) {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.45
        label.attributedStringValue = NSAttributedString(
            string: text,
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                         .foregroundColor: NSColor.secondaryLabelColor,
                         .paragraphStyle: style])
    }

    /// Label on the left, control on the right, optional quiet footnote under
    /// the label. This is the only row shape the window uses. Every row gets
    /// the same vertical padding and minimum height, so controls sit on a
    /// regular rhythm instead of wherever a wrapped footnote leaves them.
    private func row(label: String, footnote: String? = nil, control: NSView) -> NSView {
        let title = NSTextField(labelWithString: label)
        title.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        return row(titleLabel: title, footnoteLabel: footnote.map { footnoteLabel($0) }, control: control)
    }

    private func row(titleLabel: NSTextField, footnoteLabel: NSTextField? = nil, control: NSView) -> NSView {
        titleLabel.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        var leftViews: [NSView] = [titleLabel]
        if let footnoteLabel {
            leftViews.append(footnoteLabel)
        }
        let left = NSStackView(views: leftViews)
        left.orientation = .vertical
        left.alignment = .leading
        left.spacing = 2
        left.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false

        // No horizontal stack view on purpose: its hugging arbitration let
        // the control (an NSSwitch especially) drift with the footnote's
        // length instead of pinning to the trailing edge — visible in the
        // offscreen renders as switches floating at four different x
        // positions. Explicit constraints put every control on the card's
        // right edge, whatever the label's length.
        let container = NSView()
        container.addSubview(left)
        container.addSubview(control)
        var constraints = [
            left.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            left.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -12),
            control.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            control.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            container.heightAnchor.constraint(greaterThanOrEqualToConstant: 46)
        ]
        if footnoteLabel != nil {
            constraints.append(contentsOf: [
                left.topAnchor.constraint(equalTo: container.topAnchor, constant: 9),
                left.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -9)
            ])
        } else {
            constraints.append(contentsOf: [
                left.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                left.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor, constant: 9),
                left.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -9)
            ])
        }
        NSLayoutConstraint.activate(constraints)
        return container
    }

    private func keycap(_ label: NSTextField) -> NSView {
        label.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        label.alignment = .center
        let cap = PaperView()
        cap.fill = Self.keycap
        cap.stroke = Self.hairline
        cap.corner = 6
        label.translatesAutoresizingMaskIntoConstraints = false
        cap.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: cap.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: cap.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: cap.leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: cap.trailingAnchor, constant: -9),
            cap.heightAnchor.constraint(equalToConstant: 24),
            cap.widthAnchor.constraint(greaterThanOrEqualToConstant: 64)
        ])
        return cap
    }

    /// A real rounded-bezel button: the system owns its insets and title
    /// baseline, which the previous hand-layered borderless buttons got
    /// subtly wrong. The bezel color carries the Kami keycap tone instead.
    private func recordButton(_ button: NSButton, action: Selector) -> NSView {
        button.target = self
        button.action = action
        button.bezelStyle = .rounded
        button.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        button.bezelColor = Self.keycap
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 64).isActive = true
        return button
    }

    private func keyRow(label: String, footnote: String?, value: NSTextField, button: NSButton, action: Selector) -> NSView {
        let controls = NSStackView(views: [keycap(value), recordButton(button, action: action)])
        controls.orientation = .horizontal
        controls.spacing = 8
        controls.alignment = .centerY
        return row(label: label, footnote: footnote, control: controls)
    }

    // MARK: - Sections

    private func buildGeneralCard() -> NSView {
        menuBarSwitch.target = self
        menuBarSwitch.action = #selector(toggleMenuBarIcon)
        pasteSwitch.target = self
        pasteSwitch.action = #selector(togglePasteOnSelect)
        autoCheckSwitch.target = self
        autoCheckSwitch.action = #selector(toggleAutoCheck)
        autoDownloadSwitch.target = self
        autoDownloadSwitch.action = #selector(toggleAutoDownload)
        return card(rows: [
            row(label: "显示菜单栏图标",
                footnote: "关掉后快捷键照常可用；再次打开 SuperTools 即可恢复图标并打开设置。",
                control: menuBarSwitch),
            row(label: "选中历史后直接粘贴",
                footnote: "把选中的历史条目粘贴回原窗口，需要辅助功能权限；关闭后只复制。",
                control: pasteSwitch),
            row(label: "自动检查更新",
                footnote: "启动时与每天一次，向 GitHub 查询是否有新版本发布。",
                control: autoCheckSwitch),
            row(label: "自动下载更新",
                footnote: "发现新版本后在后台下载、校验并自动安装；正在截图时会等截图结束再装。",
                control: autoDownloadSwitch)
        ])
    }

    private func buildShortcutCards() -> [NSView] {
        let global = card(rows: [
            keyRow(label: "截图", footnote: nil, value: captureValueLabel,
                   button: recordCaptureButton, action: #selector(recordCaptureShortcut)),
            keyRow(label: "剪贴板历史", footnote: nil, value: historyValueLabel,
                   button: recordHistoryButton, action: #selector(recordHistoryShortcut))
        ])
        let actions = card(rows: [
            keyRow(label: "截图时 · 上次位置", footnote: "默认 ⇧R 上次位置，截图时可反复恢复。若改为 R，仅在无选区时恢复，有选区时画矩形。",
                   value: lastSelectionKeyValueLabel, button: recordLastSelectionKeyButton, action: #selector(recordLastSelectionKey)),
            keyRow(label: "截图后 · 复制图片", footnote: "默认空格，双击选区效果相同；在剪贴板历史里按它选用原内容。",
                   value: imageKeyValueLabel, button: recordImageKeyButton, action: #selector(recordImageKey)),
            keyRow(label: "截图后 · 识别文字", footnote: "默认 ↵，⇧↵ / ⌘C 同样可用；在剪贴板历史里按它（或 ⇧↵）只取文字。",
                   value: textKeyValueLabel, button: recordTextKeyButton, action: #selector(recordTextKey))
        ])
        let restore = NSButton(title: "恢复默认按键", target: self, action: #selector(restoreDefaults))
        restore.bezelStyle = .rounded
        restore.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        restore.bezelColor = Self.keycap
        restore.translatesAutoresizingMaskIntoConstraints = false
        let restoreRow = NSStackView(views: [NSView(), restore])
        restoreRow.orientation = .horizontal
        return [global, actions, restoreRow]
    }

    private func buildPermissionsCard() -> NSView {
        screenRecordingButton.setAccessibilityIdentifier("permission.screenRecording.action")
        accessibilityButton.setAccessibilityIdentifier("permission.accessibility.action")
        launchAtLoginSettingsButton.setAccessibilityIdentifier("permission.launchAtLogin.settings")
        launchAtLoginSwitch.setAccessibilityIdentifier("permission.launchAtLogin.switch")

        let screenControls = NSStackView(views: [
            keycap(screenRecordingStatus),
            recordButton(screenRecordingButton, action: #selector(requestScreenRecordingPermission))
        ])
        screenControls.orientation = .horizontal
        screenControls.spacing = 8
        screenControls.alignment = .centerY
        screenControls.detachesHiddenViews = true

        let accessibilityControls = NSStackView(views: [
            keycap(accessibilityStatus),
            recordButton(accessibilityButton, action: #selector(requestAccessibilityPermission))
        ])
        accessibilityControls.orientation = .horizontal
        accessibilityControls.spacing = 8
        accessibilityControls.alignment = .centerY
        accessibilityControls.detachesHiddenViews = true

        let launchAtLoginRow: NSView
        if isHosted {
            launchAtLoginRow = row(
                label: "开机自启动",
                footnote: "由外部桌面宿主统一管理。",
                control: keycap(launchAtLoginHostedLabel)
            )
        } else {
            launchAtLoginSwitch.target = self
            launchAtLoginSwitch.action = #selector(toggleLaunchAtLogin)
            let launchControls = NSStackView(views: [
                recordButton(launchAtLoginSettingsButton, action: #selector(openLoginItemsSettings)),
                launchAtLoginSwitch
            ])
            launchControls.orientation = .horizontal
            launchControls.spacing = 8
            launchControls.alignment = .centerY
            launchControls.detachesHiddenViews = true
            let launchTitle = NSTextField(labelWithString: "开机自启动")
            launchAtLoginRow = row(
                titleLabel: launchTitle,
                footnoteLabel: launchAtLoginFootnote,
                control: launchControls
            )
        }

        return card(rows: [
            row(label: "屏幕录制",
                footnote: "用于框选、窗口与长截图采集；首次授权后可能需要重启应用生效。",
                control: screenControls),
            row(label: "辅助功能",
                footnote: "用于截图时保留打开的原生菜单，以及选中历史后直接粘贴回原窗口。",
                control: accessibilityControls),
            launchAtLoginRow
        ])
    }

    private func buildLimitControl() -> NSView {
        limitCapsule.field.delegate = self
        limitCapsule.field.setAccessibilityLabel("上限数值")
        limitStepper.controlSize = .small
        limitStepper.valueWraps = false
        limitStepper.target = self
        limitStepper.action = #selector(limitStepperChanged)
        let stack = NSStackView(views: [limitCapsule, limitStepper])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.alignment = .centerY
        return stack
    }

    private func buildClipboardCard() -> NSView {
        persistenceSwitch.target = self
        persistenceSwitch.action = #selector(togglePersistence)
        limitModeControl.onChange = { [weak self] mode in
            self?.applyLimitMode(mode)
        }
        storageBytesLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        storageBytesLabel.alignment = .right
        storageCountsLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        storageCountsLabel.textColor = .secondaryLabelColor
        storageCountsLabel.alignment = .right
        let storageStack = NSStackView(views: [storageBytesLabel, storageBar, storageCountsLabel])
        storageStack.orientation = .vertical
        storageStack.alignment = .trailing
        storageStack.spacing = 4
        let storageTitle = NSTextField(labelWithString: "存储占用")
        return card(rows: [
            row(label: "保存图片历史到磁盘缓存",
                footnote: "开启后保存原图，关闭时立即清空缓存目录（权限 0700）。",
                control: persistenceSwitch),
            row(label: "历史上限方式",
                footnote: nil,
                control: limitModeControl),
            row(titleLabel: limitRowTitleLabel,
                footnoteLabel: limitRowFootnoteLabel,
                control: buildLimitControl()),
            kindLimitRow("文字保留条数", id: "clipboard.text", editor: textLimit),
            kindLimitRow("图片保留条数", id: "clipboard.image", editor: imageLimit),
            row(titleLabel: storageTitle,
                footnoteLabel: storageRowFootnoteLabel,
                control: storageStack),
            row(label: "隐私",
                footnote: "密码管理器等标记为隐藏或临时的内容不会进入历史，数据不离开这台 Mac。",
                control: NSView())
        ])
    }

    private func kindLimitRow(_ title: String, id: String, editor: KindLimitEditor) -> NSView {
        editor.toggle.target = self
        editor.toggle.action = #selector(toggleKindLimit(_:))
        editor.toggle.setAccessibilityLabel("启用\(title)上限")
        editor.toggle.setAccessibilityIdentifier("\(id).switch")
        editor.capsule.unitLabel.stringValue = "条"
        editor.capsule.field.delegate = self
        editor.capsule.field.setAccessibilityLabel(title)
        editor.capsule.field.setAccessibilityIdentifier("\(id).count")
        editor.apply.setAccessibilityLabel("应用\(title)上限")
        editor.apply.setAccessibilityIdentifier("\(id).apply")
        let button = recordButton(editor.apply, action: #selector(applyKindLimit(_:)))
        let controls = NSStackView(views: [editor.capsule, button, editor.toggle])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 8
        return row(label: title, footnote: "开启后按回车或点应用（1–5000 条），超出即删除最旧记录。",
                   control: controls)
    }

    /// Page title with the on/off switch at the far end of the same line.
    private func buildKeystrokeHeader(title: NSTextField) -> NSView {
        keystrokeSwitch.target = self
        keystrokeSwitch.action = #selector(toggleKeystrokeStats)
        keystrokeSwitch.setAccessibilityIdentifier("keystrokes.switch")
        keystrokeSwitch.setAccessibilityLabel("统计每天的敲键次数")
        keystrokeStateLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        keystrokeStateLabel.textColor = .secondaryLabelColor

        let header = NSView()
        for view in [title, keystrokeStateLabel, keystrokeSwitch] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: header.topAnchor),
            title.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            title.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            keystrokeSwitch.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            keystrokeSwitch.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            keystrokeStateLabel.trailingAnchor.constraint(equalTo: keystrokeSwitch.leadingAnchor, constant: -8),
            keystrokeStateLabel.centerYAnchor.constraint(equalTo: title.centerYAnchor)
        ])
        return header
    }

    private func buildKeystrokeViews() -> [NSView] {
        let tiles = [[todayTile, weekTile, monthTile], [averageTile, busiestTile, streakTile]].map { tiles in
            let row = NSStackView(views: tiles)
            row.orientation = .horizontal
            row.distribution = .fillEqually
            row.spacing = 12
            return row
        }
        let figures = NSStackView(views: tiles)
        figures.orientation = .vertical
        figures.alignment = .leading
        figures.spacing = 12
        for row in tiles { row.widthAnchor.constraint(equalTo: figures.widthAnchor).isActive = true }
        return [figures, buildKeystrokeGraph(), footnoteLabel(
            "每按下一个键算一次，⌘ ⇧ ⌥ ⌃、音量和亮度键也算，按住不放只算一次。"
                + "不知道你打了什么字，无需授权；每天只存一个数字，不离开这台 Mac。")]
    }

    private func buildKeystrokeGraph() -> NSView {
        let title = NSTextField(labelWithString: "活动热力图")
        title.font = .monospacedSystemFont(ofSize: 13, weight: .semibold)
        let subtitle = NSTextField(labelWithString: "过去一年的敲键活动")
        subtitle.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        subtitle.textColor = .secondaryLabelColor
        keystrokeTotalLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        let legend = KeystrokeLegendView(emptyFill: Self.keycap)

        let container = PaperView()
        container.fill = Self.card
        container.stroke = Self.hairline
        container.corner = 10
        for view in [title, subtitle, keystrokeScroll, keystrokeTotalLabel, legend] {
            view.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(view)
        }
        let inset = Self.keystrokeInset
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            title.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 3),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            keystrokeScroll.topAnchor.constraint(equalTo: subtitle.bottomAnchor, constant: 12),
            keystrokeScroll.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            keystrokeScroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset),
            keystrokeTotalLabel.topAnchor.constraint(equalTo: keystrokeScroll.bottomAnchor, constant: 12),
            keystrokeTotalLabel.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            keystrokeTotalLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14),
            legend.centerYAnchor.constraint(equalTo: keystrokeTotalLabel.centerYAnchor),
            legend.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset)
        ])
        return container
    }

    private func buildProtectionCard() -> NSView {
        protectionSwitch.target = self
        protectionSwitch.action = #selector(toggleProtection)
        protectionSwitch.setAccessibilityIdentifier("protection.switch")
        protectionButton.setAccessibilityIdentifier("protection.action")

        let controls = NSStackView(views: [
            keycap(protectionStatus),
            recordButton(protectionButton, action: #selector(repairProtection))
        ])
        controls.orientation = .horizontal
        controls.spacing = 8
        controls.alignment = .centerY
        controls.detachesHiddenViews = true

        return card(rows: [
            row(titleLabel: NSTextField(labelWithString: "隐藏保护覆盖提示"),
                footnoteLabel: protectionFootnote, control: protectionSwitch),
            row(titleLabel: NSTextField(labelWithString: "状态"), footnoteLabel: protectionDetail, control: controls)
        ])
    }

    private func buildAboutCard() -> NSView {
        let icon = NSImageView(image: NSApp.applicationIconImage ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true

        let name = NSTextField(labelWithString: "SuperTools")
        name.font = .monospacedSystemFont(ofSize: 20, weight: .semibold)
        let tagline = NSTextField(wrappingLabelWithString: "截图、标注、文字识别与剪贴板历史，全部在这台 Mac 上本地完成。")
        tagline.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        tagline.textColor = .secondaryLabelColor

        let repo = NSButton(title: "github.com/Kayphoon/SuperTools", target: self, action: #selector(openRepository))
        repo.bezelStyle = .inline
        repo.isBordered = false
        repo.font = .monospacedSystemFont(ofSize: 13, weight: .regular)

        updateButton.target = self
        updateButton.action = #selector(checkUpdatesClicked)
        updateButton.bezelStyle = .inline
        updateButton.isBordered = false
        updateButton.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        updateButton.isHidden = onCheckUpdates == nil

        let text = NSStackView(views: [name, tagline, repo, updateButton])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 5

        let head = NSStackView(views: [icon, text])
        head.orientation = .horizontal
        head.alignment = .top
        head.spacing = 14
        head.translatesAutoresizingMaskIntoConstraints = false

        let container = PaperView()
        container.fill = Self.card
        container.stroke = Self.hairline
        container.corner = 10
        container.addSubview(head)
        NSLayoutConstraint.activate([
            head.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
            head.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            head.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            head.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14)
        ])
        return container
    }

    @objc private func openRepository() {
        NSWorkspace.shared.open(URL(string: "https://github.com/Kayphoon/SuperTools")!)
    }

    @objc private func checkUpdatesClicked() {
        onCheckUpdates?()
    }

    func updateUpdaterState(_ state: UpdateState) {
        updateButton.title = state.actionTitle
        updateButton.isEnabled = state.isActionEnabled
    }

    private func selectSection(_ section: Section) {
        let changed = section != currentSection
        if changed { endLimitEditing(commit: true) }
        currentSection = section
        stopRecording()
        statusLabel.stringValue = ""
        for (key, page) in sectionPages {
            page.isHidden = key != section
            if changed { page.layer?.removeAnimation(forKey: "pageFade") }
        }
        for (key, row) in sectionRows { row.setSelected(key == section) }
        fitWindow(to: section)
        if section == .clipboard { refreshStorage() }
        if section == .keystrokes {
            refreshKeystrokes()
            if changed { keystrokeScroll.showLatest() }
        }
        if section == .permissions { refreshPermissions() }
        if changed, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.12
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            sectionPages[section]?.layer?.add(fade, forKey: "pageFade")
        }
    }

    /// Re-apply the colors that live on button layers (snapshots of the
    /// dynamic palette) after a light/dark appearance change. PaperViews
    /// re-resolve themselves through `updateLayer`.
    private func refreshTheme() {
        selectSection(currentSection)
        refreshUI()
    }

    // MARK: - Presentation & state

    func present(with currentSettings: NativeSettings) {
        stopRecording()
        settings = currentSettings
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = ""
        refreshUI()
        NSApp.activate(ignoringOtherApps: true)
        if window?.isVisible != true {
            if currentSection == .keystrokes { keystrokeScroll.showLatest() }
            window?.center()
        }
        window?.makeKeyAndOrderFront(nil)
    }

    func update(settings currentSettings: NativeSettings) {
        settings = currentSettings
        refreshUI()
    }

    private func refreshUI() {
        captureValueLabel.stringValue = settings.captureShortcut.displayString
        historyValueLabel.stringValue = settings.historyShortcut.displayString
        imageKeyValueLabel.stringValue = settings.imageKey.displayString
        textKeyValueLabel.stringValue = settings.textKey.displayString
        lastSelectionKeyValueLabel.stringValue = settings.lastSelectionKey.displayString
        recordCaptureButton.title = recordingTarget == .capture ? "按下…" : "录制"
        recordHistoryButton.title = recordingTarget == .history ? "按下…" : "录制"
        recordImageKeyButton.title = recordingTarget == .imageKey ? "按下…" : "录制"
        recordTextKeyButton.title = recordingTarget == .textKey ? "按下…" : "录制"
        recordLastSelectionKeyButton.title = recordingTarget == .lastSelectionKey ? "按下…" : "录制"
        styleRecordButton(recordCaptureButton, active: recordingTarget == .capture)
        styleRecordButton(recordHistoryButton, active: recordingTarget == .history)
        styleRecordButton(recordImageKeyButton, active: recordingTarget == .imageKey)
        styleRecordButton(recordTextKeyButton, active: recordingTarget == .textKey)
        styleRecordButton(recordLastSelectionKeyButton, active: recordingTarget == .lastSelectionKey)
        // The switch reads as the positive form: on = icon shown.
        menuBarSwitch.state = settings.hideMenuBarIcon ? .off : .on
        pasteSwitch.state = settings.pasteOnSelect ? .on : .off
        refreshPermissions()
        autoCheckSwitch.state = settings.autoCheckUpdates ? .on : .off
        autoDownloadSwitch.state = settings.autoDownloadUpdates ? .on : .off
        autoDownloadSwitch.isEnabled = settings.autoCheckUpdates
        persistenceSwitch.state = settings.imagePersistenceEnabled ? .on : .off
        limitModeControl.select(settings.clipboardLimitMode, notify: false)
        refreshLimitRow()
        textLimit.refresh(settings.clipboardTextLimit)
        imageLimit.refresh(settings.clipboardImageLimit)
        refreshStorage()
        refreshProtection()
        refreshKeystrokes()
    }

    /// Only while the page is on screen: the app delegate also calls this after
    /// every timed reading.
    func refreshKeystrokes() {
        keystrokeSwitch.state = settings.keystrokeStatsEnabled ? .on : .off
        guard currentSection == .keystrokes else { return }
        let tally = keystrokeProvider?() ?? KeystrokeTally()
        let now = Date()
        let calendar = KeystrokeCounter.calendar
        keystrokeStateLabel.stringValue = settings.keystrokeStatsEnabled ? "统计中" : "已关闭"
        let columns = tally.grid(weeks: KeystrokeGridView.weeks, today: now, calendar: calendar)
        keystrokeGrid.show(columns, calendar: calendar)

        let summary = KeystrokeTally.summary(of: columns.flatMap { $0 })
        let number = KeystrokeTally.number
        func show(_ span: KeystrokeTally.Summary.Span, in tile: MetricTile) {
            tile.show(span.recordedDays > 0 ? number(span.count) : nil, note: "有记录 \(span.recordedDays) 天")
        }
        todayTile.show(summary.today.map { number($0.count) },
                       note: summary.yesterday.map { "昨天 \(number($0.count))" } ?? "昨天没有记录")
        show(summary.lastWeek, in: weekTile)
        show(summary.lastMonth, in: monthTile)
        averageTile.show(summary.average.map(number), note: "过去一年，不含今天")
        busiestTile.show(summary.busiest?.day.map { number($0.count) },
                         note: summary.busiest.map { KeystrokeTally.shortDateText($0.date, calendar: calendar) } ?? "过去一年")
        streakTile.show("\(summary.streak) 天", note: "过去一年最长 \(summary.longestStreak) 天")
        keystrokeTotalLabel.stringValue = "\(number(summary.year.count)) 次（过去一年）"
    }

    private func refreshProtection() {
        let isOn = settings.hideProtectionOverride
        protectionSwitch.state = isOn || isPreparingProtection ? .on : .off
        // Off must stay reachable even if a macOS update took the function away.
        protectionSwitch.isEnabled = !isPreparingProtection && (isOn || protectionState.canToggle)
        setFootnote(protectionFootnote, text: Self.protectionFootnote(protectionState.availability))
        let status = Self.protectionStatus(protectionState, isOn: isOn)
        protectionStatus.stringValue = status.title
        protectionStatus.textColor = protectionState.phase == .active ? .labelColor : .secondaryLabelColor
        setFootnote(protectionDetail, text: status.detail)
        protectionButton.title = protectionState.phase == .restoreFailed ? "重试" : "授权…"
        protectionButton.isHidden = protectionState.phase != .needsAccess && protectionState.phase != .restoreFailed
        protectionButton.isEnabled = !isPreparingProtection
        styleRecordButton(protectionButton, active: false)
    }

    static func protectionFootnote(_ availability: OverrideAvailability) -> String {
        switch availability {
        case .available: return "对所有 App 隐藏蓝色胶囊和小图标，关掉即恢复原设置。打开后，新的 App 拿到这项权限时也不会再显示胶囊。"
        case .unsupportedSystem: return "需要 macOS 27.3 或更新的系统。"
        case .functionMissing: return "这个版本的 macOS 没有所需的接口，暂时用不了。"
        }
    }

    static func protectionStatus(_ state: ProtectionOverrideState, isOn: Bool) -> (title: String, detail: String) {
        switch state.phase {
        case .off where isOn: return ("未运行", "这个系统上用不了，关掉开关会恢复原来的设置。")
        case .off: return ("未开启", "没有改动任何系统设置。")
        case .working: return ("处理中", "正在写入设置。")
        case .active:
            switch state.isIconGone {
            case true?: return ("已开启", "胶囊已隐藏，小图标也不在了。")
            case false?: return ("处理中", "胶囊已隐藏，小图标还在，会接着处理。")
            case nil: return ("已开启", "胶囊已隐藏，小图标没法确认是否消失。")
            }
        case .needsAccess: return ("缺授权", "macOS 没让 SuperTools 改这两处设置，请重新授权。")
        case .unknownFormat: return ("已停下", "系统设置的格式变了，为安全起见不再改动。")
        case .backupUnusable: return ("已停下", "原设置的备份读写失败，为安全起见不再改动。")
        case .restoring: return ("恢复中", "正在恢复原来的设置。")
        case .restoreFailed: return ("没恢复完", "备份还在。点「重试」，重新授权后会接着恢复。")
        }
    }

    func refreshPermissions() {
        refreshScreenRecordingPermission()
        refreshAccessibilityPermission()
        refreshLaunchAtLogin()
    }

    func refreshScreenRecordingPermission(hasAccess: @autoclosure () -> Bool = CGPreflightScreenCaptureAccess()) {
        let granted = screenRecordingStatusProvider?() ?? hasAccess()
        screenRecordingStatus.stringValue = granted ? "已授权" : "未授权"
        screenRecordingStatus.textColor = granted ? .labelColor : .secondaryLabelColor
        screenRecordingButton.isHidden = granted
        styleRecordButton(screenRecordingButton, active: false)
    }

    func refreshAccessibilityPermission(isTrusted: @autoclosure () -> Bool = PasteSynthesizer.isTrusted) {
        if isHosted {
            accessibilityStatus.stringValue = "由宿主管理"
            accessibilityStatus.textColor = .secondaryLabelColor
            accessibilityButton.isHidden = true
        } else {
            let trusted = accessibilityStatusProvider?() ?? isTrusted()
            accessibilityStatus.stringValue = trusted ? "已授权" : "未授权"
            accessibilityStatus.textColor = trusted ? .labelColor : .secondaryLabelColor
            accessibilityButton.isHidden = trusted
        }
        styleRecordButton(accessibilityButton, active: false)
    }

    func refreshLaunchAtLogin(status overrideStatus: LaunchAtLoginStatus? = nil) {
        guard !isHosted else {
            launchAtLoginHostedLabel.stringValue = "由宿主管理"
            launchAtLoginHostedLabel.textColor = .secondaryLabelColor
            return
        }
        let status = overrideStatus ?? launchAtLoginStatus?() ?? .unavailable
        launchAtLoginSwitch.state = status == .enabled ? .on : .off
        let needsApproval = status == .requiresApproval
        launchAtLoginSettingsButton.isHidden = !needsApproval
        setFootnote(
            launchAtLoginFootnote,
            text: needsApproval
                ? "等待系统批准：请在「系统设置 → 通用 → 登录项」中允许 SuperTools。"
                : "登录 macOS 时自动在后台启动 SuperTools。"
        )
        styleRecordButton(launchAtLoginSettingsButton, active: false)
    }

    private var isEditingLimitField: Bool {
        window?.firstResponder === limitCapsule.field.currentEditor()
    }

    private func refreshLimitRow() {
        switch settings.clipboardLimitMode {
        case .space:
            limitRowTitleLabel.stringValue = "存储空间上限"
            setFootnote(
                limitRowFootnoteLabel,
                text: settings.imagePersistenceEnabled
                    ? "原图与索引上限（50–4096 MB），超出先清最旧图片。"
                    : "未开磁盘缓存时仅留内存（最高 64 MB），开启后按此上限存原图。"
            )
            limitCapsule.unitLabel.stringValue = "MB"
            limitStepper.minValue = Double(ClipboardLimits.storageRangeMB.lowerBound)
            limitStepper.maxValue = Double(ClipboardLimits.storageRangeMB.upperBound)
            limitStepper.increment = 50
            limitStepper.intValue = Int32(settings.clipboardStorageLimitMB)
            if !isEditingLimitField {
                limitCapsule.field.stringValue = "\(settings.clipboardStorageLimitMB)"
            }
        case .count:
            limitRowTitleLabel.stringValue = "历史保留条数"
            setFootnote(
                limitRowFootnoteLabel,
                text: settings.imagePersistenceEnabled
                    ? "图片与文本合计（20–5000 条），调小立即裁剪，磁盘保底 1 GB。"
                    : "图片与文本合计（20–5000 条），调小后立即裁剪。"
            )
            limitCapsule.unitLabel.stringValue = "条"
            limitStepper.minValue = Double(ClipboardLimits.range.lowerBound)
            limitStepper.maxValue = Double(ClipboardLimits.range.upperBound)
            limitStepper.increment = 10
            limitStepper.intValue = Int32(settings.clipboardHistoryLimit)
            if !isEditingLimitField {
                limitCapsule.field.stringValue = "\(settings.clipboardHistoryLimit)"
            }
        }
    }

    /// The storage row reads the store live; it refreshes with every
    /// refreshUI (present, apply, section switch via refreshTheme) so the
    /// number on screen is never the one from before a toggle or a trim.
    private func refreshStorage() {
        setFootnote(
            storageRowFootnoteLabel,
            text: settings.imagePersistenceEnabled
                ? "缓存目录实际占用（含历史索引）。"
                : "未开启磁盘缓存，历史仅留在内存里。"
        )
        guard let usage = storageProvider?() else {
            storageBytesLabel.stringValue = settings.imagePersistenceEnabled ? "—" : "0 B · 仅在内存"
            storageBar.isHidden = true
            storageCountsLabel.stringValue = ""
            return
        }
        let counts = "图片 \(usage.imageEntries) · 文本 \(usage.textEntries) · 原图 \(usage.savedImageFiles)"
        storageCountsLabel.stringValue = counts
        guard settings.imagePersistenceEnabled else {
            storageBytesLabel.stringValue = "0 B · 仅在内存"
            storageBar.isHidden = true
            return
        }
        let usedText = ByteCountFormatter.string(fromByteCount: Int64(usage.diskBytes), countStyle: .file)
        if settings.clipboardLimitMode == .space {
            let limitMB = settings.clipboardStorageLimitMB
            storageBytesLabel.stringValue = "\(usedText) / \(limitMB) MB"
            storageBar.isHidden = false
            let limitBytes = max(1, limitMB * ClipboardLimits.bytesPerMB)
            let raw = CGFloat(usage.diskBytes) / CGFloat(limitBytes)
            storageBar.setProgress(usage.diskBytes > 0 ? max(0.02, raw) : 0)
        } else {
            storageBytesLabel.stringValue = usedText
            storageBar.isHidden = true
        }
    }

    private func styleRecordButton(_ button: NSButton, active: Bool) {
        button.bezelColor = active ? Self.accent : Self.keycap
        button.attributedTitle = NSAttributedString(
            string: button.title,
            attributes: [.foregroundColor: active ? Self.accentForeground : NSColor.labelColor,
                         .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)])
    }

    // MARK: - Actions

    @objc private func toggleMenuBarIcon() {
        stopRecording()
        var updated = settings
        updated.hideMenuBarIcon = (menuBarSwitch.state == .off)
        applyUpdatedSettings(updated, message: updated.hideMenuBarIcon
                             ? "菜单栏图标已隐藏，再次打开 SuperTools 可恢复。"
                             : "菜单栏图标已恢复")
    }

    @objc private func togglePasteOnSelect() {
        stopRecording()
        var updated = settings
        updated.pasteOnSelect = (pasteSwitch.state == .on)
        applyUpdatedSettings(updated, message: updated.pasteOnSelect ? "选中历史后将直接粘贴" : "")
    }

    @objc private func togglePersistence() {
        stopRecording()
        endLimitEditing(commit: true)
        var updated = settings
        updated.imagePersistenceEnabled = (persistenceSwitch.state == .on)
        applyUpdatedSettings(updated, message: "")
    }

    @objc private func toggleKeystrokeStats() {
        stopRecording()
        var updated = settings
        updated.keystrokeStatsEnabled = (keystrokeSwitch.state == .on)
        applyUpdatedSettings(updated, message: updated.keystrokeStatsEnabled
                             ? "从现在开始统计，之前敲的不算"
                             : "已停止统计，之前的记录仍保留在本机")
    }

    func selectKeystrokesSection() {
        selectSection(.keystrokes)
    }

    @objc private func toggleProtection() {
        stopRecording()
        guard protectionSwitch.state == .on else {
            var updated = settings
            updated.hideProtectionOverride = false
            applyUpdatedSettings(updated, message: "已关闭，正在恢复原来的设置")
            return
        }
        prepareProtection { [weak self] in
            guard let self else { return }
            var updated = self.settings
            updated.hideProtectionOverride = true
            self.applyUpdatedSettings(updated, message: "已开启")
        }
    }

    @objc private func repairProtection() {
        stopRecording()
        prepareProtection { [weak self] in self?.onRetryProtection?() }
    }

    /// Runs `body` once SuperTools has access to both locations. Until then
    /// nothing has been changed, and cancelling leaves it that way.
    private func prepareProtection(then body: @escaping () -> Void) {
        guard !isPreparingProtection, let onPrepareProtection else {
            refreshUI()
            return
        }
        isPreparingProtection = true
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = "macOS 询问时请点「允许」"
        refreshUI()
        Task { @MainActor [weak self] in
            let result = await onPrepareProtection()
            guard let self else { return }
            self.isPreparingProtection = false
            self.statusLabel.stringValue = ""
            self.refreshUI()
            switch result {
            case .ready:
                body()
            case .cancelled:
                self.statusLabel.stringValue = "没有授权，什么都没改"
            case .failed(let failure):
                self.statusLabel.textColor = .systemRed
                self.statusLabel.stringValue = failure == .noAccess
                    ? "macOS 没有放行，什么都没改。请再试一次。"
                    : "读不懂这个版本的系统设置，什么都没改。"
            }
        }
    }

    func selectProtectionSection() {
        selectSection(.protection)
    }

    func selectGeneralSection() {
        selectSection(.general)
    }

    func selectShortcutsSection() {
        selectSection(.shortcuts)
    }

    func selectClipboardSection() {
        selectSection(.clipboard)
    }

    func selectPermissionsSection() {
        selectSection(.permissions)
    }

    @objc private func requestScreenRecordingPermission() {
        stopRecording()
        if let onRequestScreenRecordingPermission {
            onRequestScreenRecordingPermission()
        } else {
            let granted = CGRequestScreenCaptureAccess()
            if !granted {
                let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
                NSWorkspace.shared.open(url)
            }
        }
        refreshScreenRecordingPermission()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = screenRecordingButton.isHidden
            ? "屏幕录制已授权"
            : "请在系统设置 → 隐私与安全性 → 屏幕录制中允许 SuperTools，授权后可能需要重启应用生效。"
    }

    @objc private func requestAccessibilityPermission() {
        stopRecording()
        if let onRequestAccessibilityPermission {
            onRequestAccessibilityPermission()
        } else {
            PasteSynthesizer.requestPermission()
            PasteSynthesizer.openAccessibilitySettings()
        }
        refreshAccessibilityPermission()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = accessibilityButton.isHidden
            ? "辅助功能已授权"
            : "请在系统设置 → 隐私与安全性 → 辅助功能中允许 SuperTools，授权后将自动生效。"
    }

    @objc private func toggleLaunchAtLogin() {
        stopRecording()
        let enabled = (launchAtLoginSwitch.state == .on)
        do {
            try onToggleLaunchAtLogin?(enabled)
            refreshLaunchAtLogin()
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.stringValue = enabled ? "已开启开机自启动" : "已关闭开机自启动"
        } catch let error as LaunchAtLoginError where error == .requiresApproval {
            refreshLaunchAtLogin()
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.stringValue = error.localizedDescription
        } catch {
            refreshLaunchAtLogin()
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = error.localizedDescription
        }
    }

    @objc private func openLoginItemsSettings() {
        stopRecording()
        onOpenLoginItemsSettings?()
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = LaunchAtLoginError.requiresApproval.localizedDescription
    }

    @objc private func toggleKindLimit(_ sender: NSSwitch) {
        let editor = sender === textLimit.toggle ? textLimit : imageLimit
        let enabled = sender.state == .on
        window?.makeFirstResponder(nil)
        let saved = settings[keyPath: editor.key]
        if enabled {
            let usage = storageProvider?()
            let existing = editor === textLimit ? usage?.textEntries : usage?.imageEntries
            editor.draft = .opening(editor.capsule.field.stringValue, saved: saved, existing: existing ?? 0)
            editor.refresh(saved)
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.stringValue = "尚未应用，请确认保留条数。"
            return
        }

        editor.draft = nil
        if saved.isEnabled {
            var updated = settings
            updated[keyPath: editor.key].isEnabled = false
            applyUpdatedSettings(updated, message: "")
        } else {
            editor.refresh(saved)
            statusLabel.stringValue = ""
        }
    }

    @objc private func applyKindLimit(_ sender: NSButton) {
        let editor = sender === textLimit.apply ? textLimit : imageLimit
        window?.makeFirstResponder(nil)
        updateDraft(editor, text: editor.capsule.field.stringValue)
        guard let draft = editor.draft, draft.isEnabled else { return }
        guard let confirmed = draft.confirmedLimit else {
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = "请输入 1–5000 之间的整数。"
            return
        }
        editor.draft = nil
        var updated = settings
        updated[keyPath: editor.key] = confirmed
        applyUpdatedSettings(updated, message: "已应用保留条数。")
    }

    func applyLimitMode(_ mode: ClipboardLimitMode) {
        stopRecording()
        endLimitEditing(commit: true)
        var updated = settings
        updated.clipboardLimitMode = mode
        applyUpdatedSettings(updated, message: "")
    }

    @objc private func limitStepperChanged() {
        stopRecording()
        endLimitEditing(commit: false)
        applyNumericLimit(Int(limitStepper.intValue), notifyClamp: false)
    }

    func commitLimitText(_ raw: String) {
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else {
            refreshLimitRow()
            return
        }
        let parsed = Int(digits) ?? Int.max
        applyNumericLimit(parsed, notifyClamp: true)
    }

    private func stepCurrentLimit(delta: Int) {
        let current = settings.clipboardLimitMode == .space
            ? settings.clipboardStorageLimitMB
            : settings.clipboardHistoryLimit
        let step = settings.clipboardLimitMode == .space ? 50 : 10
        applyNumericLimit(current + delta * step, notifyClamp: false)
        limitCapsule.field.stringValue = settings.clipboardLimitMode == .space
            ? "\(settings.clipboardStorageLimitMB)"
            : "\(settings.clipboardHistoryLimit)"
        limitCapsule.field.currentEditor()?.selectAll(nil)
    }

    private func applyNumericLimit(_ value: Int, notifyClamp: Bool) {
        var updated = settings
        let message: String
        switch settings.clipboardLimitMode {
        case .space:
            let clamped = ClipboardLimits.clampedStorageMB(value)
            updated.clipboardStorageLimitMB = clamped
            message = (notifyClamp && clamped != value) ? "已调整至允许范围（\(clamped) MB）" : ""
        case .count:
            let clamped = ClipboardLimits.clamped(value)
            updated.clipboardHistoryLimit = clamped
            message = (notifyClamp && clamped != value) ? "已调整至允许范围（\(clamped) 条）" : ""
        }
        applyUpdatedSettings(updated, message: message)
    }

    private func endLimitEditing(commit: Bool) {
        let editingKindLimit = [textLimit.capsule, imageLimit.capsule].contains { $0.field.currentEditor() != nil }
        guard isEditingLimitField || editingKindLimit else { return }
        if !commit { revertingLimitField = true }
        window?.makeFirstResponder(nil)
        revertingLimitField = false
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField,
              let capsule = [limitCapsule, textLimit.capsule, imageLimit.capsule].first(where: { $0.field === field }) else { return }
        stopRecording()
        capsule.setFocused(true)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField else { return }
        if field === limitCapsule.field {
            limitCapsule.setFocused(false)
            if !revertingLimitField { commitLimitText(field.stringValue) }
            return
        }
        guard let editor = kindEditor(for: field) else { return }
        editor.capsule.setFocused(false)
        if !revertingLimitField { updateDraft(editor, text: field.stringValue) }
    }

    private func kindEditor(for control: NSControl) -> KindLimitEditor? {
        [textLimit, imageLimit].first { $0.capsule.field === control }
    }

    private func updateDraft(_ editor: KindLimitEditor, text: String) {
        let saved = settings[keyPath: editor.key]
        let enabled = editor.toggle.state == .on
        editor.draft = enabled == saved.isEnabled && text == String(saved.recentCount)
            ? nil : KindLimitDraft(isEnabled: enabled, text: text)
        editor.apply.isEnabled = enabled && editor.draft != nil
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let editor = kindEditor(for: field) else { return }
        updateDraft(editor, text: field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if let editor = kindEditor(for: control) {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                applyKindLimit(editor.apply)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                endLimitEditing(commit: false)
                editor.draft = nil
                editor.refresh(settings[keyPath: editor.key])
                statusLabel.stringValue = ""
                return true
            default:
                return false
            }
        }
        guard control === limitCapsule.field else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            window?.makeFirstResponder(nil)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            revertingLimitField = true
            limitCapsule.field.stringValue = settings.clipboardLimitMode == .space
                ? "\(settings.clipboardStorageLimitMB)"
                : "\(settings.clipboardHistoryLimit)"
            statusLabel.stringValue = ""
            window?.makeFirstResponder(nil)
            revertingLimitField = false
            return true
        case #selector(NSResponder.moveUp(_:)):
            stepCurrentLimit(delta: 1)
            return true
        case #selector(NSResponder.moveDown(_:)):
            stepCurrentLimit(delta: -1)
            return true
        default:
            return false
        }
    }

    @objc private func toggleAutoCheck() {
        stopRecording()
        var updated = settings
        updated.autoCheckUpdates = (autoCheckSwitch.state == .on)
        applyUpdatedSettings(updated, message: updated.autoCheckUpdates ? "" : "已关闭自动检查更新")
    }

    @objc private func toggleAutoDownload() {
        stopRecording()
        var updated = settings
        updated.autoDownloadUpdates = (autoDownloadSwitch.state == .on)
        applyUpdatedSettings(updated, message: "")
    }

    @objc private func recordCaptureShortcut() {
        recordingTarget == .capture ? cancelRecording() : startRecording(.capture)
    }

    @objc private func recordHistoryShortcut() {
        recordingTarget == .history ? cancelRecording() : startRecording(.history)
    }

    @objc private func recordImageKey() {
        recordingTarget == .imageKey ? cancelRecording() : startRecording(.imageKey)
    }

    @objc private func recordTextKey() {
        recordingTarget == .textKey ? cancelRecording() : startRecording(.textKey)
    }

    @objc private func recordLastSelectionKey() {
        recordingTarget == .lastSelectionKey ? cancelRecording() : startRecording(.lastSelectionKey)
    }

    @objc private func restoreDefaults() {
        stopRecording()
        var updated = settings
        updated.captureShortcut = .capture
        updated.historyShortcut = .history
        updated.imageKey = .imageDefault
        updated.textKey = .textDefault
        updated.lastSelectionKey = .lastSelectionDefault
        applyUpdatedSettings(updated, message: "已恢复默认按键")
    }

    private func applyUpdatedSettings(_ updated: NativeSettings, message: String) {
        do {
            try updated.validate()
            try onApply?(updated)
            settings = updated
            refreshUI()
            statusLabel.textColor = .secondaryLabelColor
            statusLabel.stringValue = message
        } catch {
            refreshUI()
            statusLabel.textColor = .systemRed
            statusLabel.stringValue = error.localizedDescription
        }
    }

    // MARK: - Key recording

    private func cancelRecording() {
        stopRecording()
        statusLabel.stringValue = ""
        refreshUI()
    }

    private func startRecording(_ target: RecordingTarget) {
        stopRecording()
        recordingTarget = target
        refreshUI()
        statusLabel.textColor = .secondaryLabelColor
        switch target {
        case .capture, .history:
            statusLabel.stringValue = "请按下包含 Command / Option / Control 的组合键，或 F1–F20 功能键（Esc 取消）"
        case .imageKey, .textKey:
            statusLabel.stringValue = "请按下截图后要用的确认键，可用回车、空格等普通键（Esc 取消）"
        case .lastSelectionKey:
            statusLabel.stringValue = "请按下截图时恢复上次位置要用的按键，可用普通键或组合键（Esc 取消）"
        }
        window?.makeFirstResponder(nil)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, let activeTarget = self.recordingTarget,
                      event.window === self.window else { return false }
                if event.keyCode == 53 {
                    self.stopRecording()
                    self.statusLabel.stringValue = ""
                    self.refreshUI()
                    return true
                }
                var updated = self.settings
                do {
                    switch activeTarget {
                    case .capture, .history:
                        let shortcut = NativeShortcut(keyCode: Int(event.keyCode),
                                                      modifierFlags: event.modifierFlags)
                        try shortcut.validate()
                        if activeTarget == .capture { updated.captureShortcut = shortcut }
                        else { updated.historyShortcut = shortcut }
                    case .imageKey, .textKey, .lastSelectionKey:
                        let key = ActionKey(keyCode: Int(event.keyCode),
                                            modifierFlags: event.modifierFlags)
                        try key.validate()
                        switch activeTarget {
                        case .imageKey: updated.imageKey = key
                        case .textKey: updated.textKey = key
                        case .lastSelectionKey: updated.lastSelectionKey = key
                        case .capture, .history: break
                        }
                    }
                    self.stopRecording()
                    let sharedRectangleKey = activeTarget == .lastSelectionKey && updated.lastSelectionKey == .rectangleKey
                    self.applyUpdatedSettings(updated, message: sharedRectangleKey
                        ? "已设为 R，未框选时恢复上次位置，已有选区时切换为矩形标注。"
                        : "按键已更新")
                } catch {
                    self.statusLabel.textColor = .systemRed
                    self.statusLabel.stringValue = error.localizedDescription
                }
                return true
            }
            return consumed ? nil : event
        }
    }

    func stopRecording() {
        recordingTarget = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    override func close() {
        stopRecording()
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        endLimitEditing(commit: true)
        textLimit.draft = nil
        imageLimit.draft = nil
        stopRecording()
        refreshUI()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refreshPermissions()
        refreshKeystrokes()
    }

    func windowDidResignKey(_ notification: Notification) {
        if recordingTarget != nil {
            stopRecording()
            statusLabel.stringValue = ""
            refreshUI()
        }
    }
}
