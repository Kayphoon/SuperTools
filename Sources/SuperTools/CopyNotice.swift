import AppKit
import Carbon.HIToolbox
import QuartzCore
import SuperCapture

/// Top-edge Dynamic Island HUD.
///
/// Adapts to the active display via `screen.safeAreaInsets.top`:
/// - On notched displays (`top > 0`), attaches flush to `screen.frame.maxY`
///   above the menu bar (`.statusBar + 1`) and wraps the physical notch with
///   symmetric left/right ears.
/// - On flat external displays (`top == 0`), floats 6 pt below the top edge as
///   a centered capsule island.
///
/// Compact state never becomes key and never captures keyboard input. Hovering
/// for ~140 ms (or clicking) drops down the preview; leaving for ~320 ms
/// retracts it. While expanded, bare `Space` toggles a 1:1 Quick Look image
/// preview and the user's configured `ocrActionKey` (falling back to `⇧↩` / `⌘C`
/// when `ocrActionKey` is bare `Space`) triggers OCR in place.
@MainActor
final class CopyNotice: NSObject, NSWindowDelegate {
    enum Tone: Equatable {
        case success
        case progress
        case warning
        case error
    }

    enum Lifecycle: Equatable {
        case transient(TimeInterval = 2.2)
        case ongoing
        case recoverable(TimeInterval = 6.0)
        case persistent
    }

    enum Phase: Equatable {
        case hidden
        case compact
        case expanded
    }

    enum ExpandedCommand: Equatable {
        case toggleQuickLook
        case closeQuickLook
        case runOCR
        case save
        case copyText
        case collapse
        case dismiss
    }

    struct Action {
        let title: String
        let symbolName: String
        let isPrimary: Bool
        let toolTip: String?
        let handler: () -> Void

        init(title: String, symbolName: String, isPrimary: Bool = false, toolTip: String? = nil, handler: @escaping () -> Void) {
            self.title = title
            self.symbolName = symbolName
            self.isPrimary = isPrimary
            self.toolTip = toolTip
            self.handler = handler
        }
    }

    struct Preview {
        let thumbnail: CGImage?
        let fullImage: CGImage?
        let detailText: String?
        let isTextSelectable: Bool
        let dimensionsLabel: String?
        let metadataLabel: String?
        let progressHint: String?

        init(
            thumbnail: CGImage? = nil,
            fullImage: CGImage? = nil,
            detailText: String? = nil,
            isTextSelectable: Bool = false,
            dimensionsLabel: String? = nil,
            metadataLabel: String? = nil,
            progressHint: String? = nil
        ) {
            self.thumbnail = thumbnail
            self.fullImage = fullImage
            self.detailText = detailText
            self.isTextSelectable = isTextSelectable
            self.dimensionsLabel = dimensionsLabel
            self.metadataLabel = metadataLabel
            self.progressHint = progressHint
        }

        var displayImage: CGImage? { fullImage ?? thumbnail }
    }

    struct Notice {
        let leftText: String
        let rightText: String
        let expandedTitle: String
        let tone: Tone
        let lifecycle: Lifecycle
        let preview: Preview?
        let ocrActionKey: ActionKey
        let onSave: (() -> Void)?
        let onOCR: (() -> Void)?
        let onCancel: (() -> Void)?
        let onCopyText: ((String) -> Void)?
        let primaryAction: Action?
        let secondaryAction: Action?

        init(
            leftText: String,
            rightText: String,
            expandedTitle: String,
            tone: Tone,
            lifecycle: Lifecycle,
            preview: Preview? = nil,
            ocrActionKey: ActionKey = .textDefault,
            onSave: (() -> Void)? = nil,
            onOCR: (() -> Void)? = nil,
            onCancel: (() -> Void)? = nil,
            onCopyText: ((String) -> Void)? = nil,
            primaryAction: Action? = nil,
            secondaryAction: Action? = nil
        ) {
            self.leftText = leftText
            self.rightText = rightText
            self.expandedTitle = expandedTitle
            self.tone = tone
            self.lifecycle = lifecycle
            self.preview = preview
            self.ocrActionKey = ocrActionKey
            self.onSave = onSave
            self.onOCR = onOCR
            self.onCancel = onCancel
            self.onCopyText = onCopyText
            self.primaryAction = primaryAction
            self.secondaryAction = secondaryAction
        }

        var isExpandable: Bool {
            preview != nil || onSave != nil || onOCR != nil || onCancel != nil
                || primaryAction != nil || secondaryAction != nil || lifecycle == .persistent
        }
    }

    struct IslandLayout: Equatable {
        let hasNotch: Bool
        let notchWidth: CGFloat
        let compactFrame: CGRect
        let expandedFrame: CGRect
        let topCornerRadius: CGFloat
        let bottomCornerRadius: CGFloat
        let expandedBottomCornerRadius: CGFloat
    }

    // MARK: - Palette & Typography

    private enum Palette {
        static func srgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
            NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha
            )
        }

        static let notchShell = srgb(0x0F0E0D)
        static let flatShell = srgb(0x191815, alpha: 0.96)
        static let expandedCard = srgb(0x191815, alpha: 0.98)
        static let shellBorder = srgb(0xF7F5EF, alpha: 0.14)
        static let parchment = srgb(0xF7F5EF)
        static let muted = srgb(0xF7F5EF, alpha: 0.64)
        static let subtle = srgb(0xF7F5EF, alpha: 0.45)
        static let terracotta = srgb(0xC96442)
        static let terracottaSoft = srgb(0xDF7B58)
        static let emerald = srgb(0x52B788)
        static let amber = srgb(0xE8A54B)
        static let vermilion = srgb(0xDF5B4B)
        static let previewPaper = srgb(0xF6F4ED)
        static let previewPaperBorder = srgb(0xDCD6C6)
        static let previewInk = srgb(0x1E1D1A)
        static let previewMuted = srgb(0x635E54)
        static let buttonFill = srgb(0xF7F5EF, alpha: 0.08)
        static let buttonHover = srgb(0xF7F5EF, alpha: 0.16)
        static let buttonBorder = srgb(0xF7F5EF, alpha: 0.16)

        static func mono(_ size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
            .monospacedSystemFont(ofSize: size, weight: weight)
        }
    }

    // MARK: - Timing Constants

    static let hoverExpandDelay: TimeInterval = 0.14
    static let hoverCollapseDelay: TimeInterval = 0.32
    static let flatTopInset: CGFloat = 6

    // MARK: - State

    private var panel: IslandPanel?
    private var surfaceView: IslandSurfaceView?
    private var quickLookPanel: IslandQuickLookPanel?
    private var currentNotice: Notice?
    private var currentLayout: IslandLayout?
    private(set) var phase: Phase = .hidden
    private var isHovered = false
    private var dismissWork: DispatchWorkItem?
    private var hoverOpenWork: DispatchWorkItem?
    private var hoverCloseWork: DispatchWorkItem?
    private var feedbackResetWork: DispatchWorkItem?
    private var ephemeralFeedback: String?

    var isQuickLookVisible: Bool { quickLookPanel?.isVisible == true }

    // MARK: - Public API (Legacy + Structured)

    /// Preserved legacy API used by existing callers.
    func show(_ text: String, isError: Bool) {
        let notice = Self.makeLegacyNotice(text: text, isError: isError)
        show(notice)
    }

    /// Shows a screenshot confirmation with thumbnail, Save / Quick Look / OCR actions.
    func showCapturePreview(
        image: CGImage,
        thumbnail: CGImage? = nil,
        dimensions: String? = nil,
        metadata: String? = nil,
        ocrActionKey: ActionKey = .textDefault,
        onSave: (() -> Void)? = nil,
        onOCR: (() -> Void)? = nil
    ) {
        let dims = dimensions ?? "\(image.width)×\(image.height)"
        let notice = Notice(
            leftText: dims,
            rightText: "已复制",
            expandedTitle: "已复制 · \(dims)",
            tone: .success,
            lifecycle: .transient(2.2),
            preview: Preview(
                thumbnail: thumbnail ?? image,
                fullImage: image,
                dimensionsLabel: dims,
                metadataLabel: metadata ?? "PNG"
            ),
            ocrActionKey: ocrActionKey,
            onSave: onSave,
            onOCR: onOCR
        )
        show(notice)
    }

    /// Shows a persistent ongoing OCR progress state (e.g., 13s first-time Vision load)
    /// that never auto-dismisses and morphs in-place once results arrive.
    func showOngoingOCR(
        title: String = "首次加载本地 Vision 模型",
        detail: String = "正在本地编译神经网络模型，图片不会上传云端…",
        compactLeft: String = "Vision",
        compactRight: String = "识别中…",
        onCancel: (() -> Void)? = nil
    ) {
        let notice = Notice(
            leftText: compactLeft,
            rightText: compactRight,
            expandedTitle: title,
            tone: .progress,
            lifecycle: .ongoing,
            preview: Preview(
                detailText: detail,
                isTextSelectable: false,
                progressHint: detail
            ),
            onCancel: onCancel
        )
        show(notice)
    }

    /// Morphs an ongoing OCR island in-place (or opens a new one) with selectable OCR text.
    func showOCRResult(
        text: String,
        copied: Bool,
        onSave: (() -> Void)? = nil,
        onCopyText: ((String) -> Void)? = nil
    ) {
        let notice = Notice(
            leftText: "OCR 完成",
            rightText: copied ? "\(text.count) 字已复制" : "未覆盖剪贴板",
            expandedTitle: copied ? "已识别 \(text.count) 字并复制" : "剪贴板已改变，未覆盖 · 可点击复制",
            tone: copied ? .success : .warning,
            lifecycle: copied ? .transient(2.6) : .persistent,
            preview: Preview(
                detailText: text,
                isTextSelectable: true
            ),
            onSave: onSave,
            onCopyText: onCopyText
        )
        show(notice)
    }

    /// Shows a 6-second recoverable warning for tall captures exceeding history bounds,
    /// offering a direct "另存为 PNG" escape hatch.
    func showTallImageWarning(
        image: CGImage,
        thumbnail: CGImage? = nil,
        heightPixels: Int,
        failure: Error? = nil,
        ocrActionKey: ActionKey = .textDefault,
        onSave: (() -> Void)? = nil,
        onOCR: (() -> Void)? = nil
    ) {
        let formattedHeight = Self.formattedNumber(heightPixels)
        let dims = "\(image.width)×\(formattedHeight) px"
        let notice = Notice(
            leftText: "\(formattedHeight) px",
            rightText: failure == nil ? "未入历史" : "未复制",
            expandedTitle: failure != nil ? "未复制 · 请另存为 PNG" : (heightPixels > 16_384 ? "已复制超长图（未入历史）" : "图片已复制，未加入历史"),
            tone: .warning,
            lifecycle: .recoverable(6.0),
            preview: Preview(
                thumbnail: thumbnail ?? image,
                fullImage: image,
                detailText: failure?.localizedDescription ?? "请另存为 PNG，避免剪贴板被覆盖后丢失原图。",
                isTextSelectable: false,
                dimensionsLabel: dims,
                metadataLabel: "PNG · \(dims)"
            ),
            ocrActionKey: ocrActionKey,
            onSave: onSave,
            onOCR: onOCR
        )
        show(notice)
    }

    /// Shows a recoverable or persistent warning/error notice (e.g., permission denied,
    /// clipboard overwritten while OCR ran).
    func showRecoverableNotice(
        title: String,
        message: String,
        tone: Tone = .warning,
        lifecycle: Lifecycle = .persistent,
        action: Action? = nil
    ) {
        let notice = Notice(
            leftText: title,
            rightText: tone == .error ? "需处理" : "提醒",
            expandedTitle: title,
            tone: tone,
            lifecycle: lifecycle,
            preview: Preview(detailText: message, isTextSelectable: true),
            primaryAction: action
        )
        show(notice)
    }

    /// Structured entry point. If the island is already visible, morphs smoothly in-place.
    func show(_ notice: Notice) {
        cancelHoverTimers()
        dismissWork?.cancel()
        dismissWork = nil
        feedbackResetWork?.cancel()
        feedbackResetWork = nil
        ephemeralFeedback = nil

        guard let screen = activeScreen() else { return }

        let wasVisible = panel?.isVisible == true && phase != .hidden
        let preserveExpanded = wasVisible && phase == .expanded && notice.isExpandable
        currentNotice = notice
        let targetPhase: Phase = preserveExpanded ? .expanded : .compact

        let layout = computeLayout(for: screen, notice: notice)
        currentLayout = layout

        if !wasVisible {
            closeQuickLook()
            createPanelIfNeeded(layout: layout)
            phase = .compact
            updateSurfaceContent(notice: notice, layout: layout, phase: .compact)
            presentEntrance(layout: layout)
        } else {
            // Morph in place: keep existing panel and smoothly resize/update content.
            if notice.preview?.displayImage == nil { closeQuickLook() }
            phase = targetPhase
            panel?.allowsKeyFocus = (targetPhase == .expanded)
            if targetPhase == .compact, panel?.isKeyWindow == true { panel?.resignKey() }
            updateSurfaceContent(notice: notice, layout: layout, phase: targetPhase)
            let frame = targetPhase == .expanded ? layout.expandedFrame : layout.compactFrame
            animateMorph(to: frame, layout: layout, expanded: targetPhase == .expanded)
        }

        // A morph can interrupt either hover delay. Resume the pending transition.
        if (phase == .expanded && !isHovered) || (phase == .compact && isHovered) {
            handleHoverChanged(isHovered)
        } else {
            scheduleLifecycleDismissIfNeeded()
        }
    }

    func close() {
        cancelHoverTimers()
        dismissWork?.cancel()
        dismissWork = nil
        feedbackResetWork?.cancel()
        feedbackResetWork = nil
        closeQuickLook()
        isHovered = false
        currentNotice = nil
        currentLayout = nil
        phase = .hidden

        guard let existing = panel else { return }
        panel = nil
        surfaceView = nil
        existing.allowsKeyFocus = false
        existing.orderOut(nil)
        existing.close()
    }

    // MARK: - Pure Testable Helpers

    static func makeLegacyNotice(text: String, isError: Bool) -> Notice {
        let compactLabel = text.count > 16 ? String(text.prefix(15)) + "…" : text
        if isError {
            return Notice(
                leftText: "提示",
                rightText: compactLabel,
                expandedTitle: "操作未能完成",
                tone: .error,
                lifecycle: .persistent,
                preview: Preview(detailText: text, isTextSelectable: true)
            )
        }
        let needsExpand = text.count > 16
        return Notice(
            leftText: "SuperTools",
            rightText: compactLabel,
            expandedTitle: "提示",
            tone: .success,
            lifecycle: .transient(2.2),
            preview: needsExpand ? Preview(detailText: text, isTextSelectable: true) : nil
        )
    }

    /// Computes notch-attached vs flat-floating frames for any screen geometry.
    static func layout(
        for screenFrame: CGRect,
        safeAreaTop: CGFloat,
        auxiliaryLeft: CGRect?,
        auxiliaryRight: CGRect?,
        compactWidth: CGFloat,
        compactHeight: CGFloat,
        expandedSize: CGSize
    ) -> IslandLayout {
        let hasNotch = safeAreaTop > 0
        let notchWidth: CGFloat
        let centerX: CGFloat

        if hasNotch {
            if let left = auxiliaryLeft, let right = auxiliaryRight, right.minX > left.maxX {
                notchWidth = max(140, right.minX - left.maxX)
                centerX = (left.maxX + right.minX) / 2
            } else {
                notchWidth = 184
                centerX = screenFrame.midX
            }
            let maxAllowedWidth = max(220, screenFrame.width - 32)
            let resolvedCompactWidth = min(max(compactWidth, notchWidth + 136), maxAllowedWidth)
            let resolvedCompactHeight = max(compactHeight, min(safeAreaTop, 40))
            let resolvedExpandedWidth = min(max(expandedSize.width, resolvedCompactWidth), maxAllowedWidth)
            let resolvedExpandedHeight = min(expandedSize.height, max(160, screenFrame.height - 80))

            let compactX = clampedX(centerX - resolvedCompactWidth / 2, width: resolvedCompactWidth, in: screenFrame)
            let expandedX = clampedX(centerX - resolvedExpandedWidth / 2, width: resolvedExpandedWidth, in: screenFrame)

            let compactFrame = CGRect(
                x: compactX.rounded(),
                y: (screenFrame.maxY - resolvedCompactHeight).rounded(),
                width: resolvedCompactWidth.rounded(),
                height: resolvedCompactHeight.rounded()
            )
            let expandedFrame = CGRect(
                x: expandedX.rounded(),
                y: (screenFrame.maxY - resolvedExpandedHeight).rounded(),
                width: resolvedExpandedWidth.rounded(),
                height: resolvedExpandedHeight.rounded()
            )
            return IslandLayout(
                hasNotch: true,
                notchWidth: notchWidth.rounded(),
                compactFrame: compactFrame,
                expandedFrame: expandedFrame,
                topCornerRadius: 0,
                bottomCornerRadius: 16,
                expandedBottomCornerRadius: 22
            )
        } else {
            let maxAllowedWidth = max(220, screenFrame.width - 32)
            let resolvedCompactWidth = min(max(compactWidth, 180), maxAllowedWidth)
            let resolvedCompactHeight = max(compactHeight, 34)
            let resolvedExpandedWidth = min(max(expandedSize.width, resolvedCompactWidth), maxAllowedWidth)
            let resolvedExpandedHeight = min(expandedSize.height, max(160, screenFrame.height - 80))

            let compactX = clampedX(screenFrame.midX - resolvedCompactWidth / 2, width: resolvedCompactWidth, in: screenFrame)
            let expandedX = clampedX(screenFrame.midX - resolvedExpandedWidth / 2, width: resolvedExpandedWidth, in: screenFrame)
            let topY = screenFrame.maxY - flatTopInset

            let compactFrame = CGRect(
                x: compactX.rounded(),
                y: (topY - resolvedCompactHeight).rounded(),
                width: resolvedCompactWidth.rounded(),
                height: resolvedCompactHeight.rounded()
            )
            let expandedFrame = CGRect(
                x: expandedX.rounded(),
                y: (topY - resolvedExpandedHeight).rounded(),
                width: resolvedExpandedWidth.rounded(),
                height: resolvedExpandedHeight.rounded()
            )
            return IslandLayout(
                hasNotch: false,
                notchWidth: 0,
                compactFrame: compactFrame,
                expandedFrame: expandedFrame,
                topCornerRadius: (resolvedCompactHeight / 2).rounded(),
                bottomCornerRadius: (resolvedCompactHeight / 2).rounded(),
                expandedBottomCornerRadius: 20
            )
        }
    }

    /// Resolves keyboard shortcuts strictly during expanded / Quick Look states.
    /// Compact and hidden phases always return `nil` so typing is never hijacked.
    static func resolveExpandedCommand(
        phase: Phase,
        quickLookVisible: Bool,
        keyCode: UInt16,
        modifierFlags: NSEvent.ModifierFlags,
        ocrActionKey: ActionKey,
        hasImage: Bool,
        hasOCR: Bool,
        hasSave: Bool,
        hasCopyableText: Bool,
        hasTextSelection: Bool = false
    ) -> ExpandedCommand? {
        let flags = modifierFlags.intersection([.command, .shift, .option, .control])
        let code = Int(keyCode)

        guard phase == .expanded else { return nil }
        if quickLookVisible {
            if code == kVK_Escape && flags.isEmpty { return .closeQuickLook }
            if code == kVK_Space && flags.isEmpty { return .closeQuickLook }
            if code == kVK_ANSI_S && flags == .command && hasSave { return .save }
            return nil
        }

        if code == kVK_Escape && flags.isEmpty {
            return .collapse
        }

        if code == kVK_Space && flags.isEmpty && hasImage {
            return .toggleQuickLook
        }

        if code == kVK_ANSI_S && flags == .command && hasSave {
            return .save
        }

        if hasOCR {
            let bareSpace = ActionKey(keyCode: Int(kVK_Space), modifiers: 0)
            if ocrActionKey != bareSpace {
                if matches(actionKey: ocrActionKey, keyCode: code, flags: flags) {
                    return .runOCR
                }
            } else {
                // Default OCR key is bare Space, which Quick Look claims while expanded.
                // Fall back cleanly to Shift+Return or Command+C (unless copying selected text).
                let isShiftReturn = (code == kVK_Return || code == kVK_ANSI_KeypadEnter) && flags == .shift
                let isCommandC = code == kVK_ANSI_C && flags == .command && !hasTextSelection
                if isShiftReturn || isCommandC {
                    return .runOCR
                }
            }
        }

        if hasCopyableText {
            let isShiftReturn = (code == kVK_Return || code == kVK_ANSI_KeypadEnter) && flags == .shift
            let isCommandC = code == kVK_ANSI_C && flags == .command && !hasTextSelection
            if isShiftReturn || isCommandC {
                return .copyText
            }
        }

        return nil
    }

    static func ocrShortcutHint(for actionKey: ActionKey) -> String {
        let bareSpace = ActionKey(keyCode: Int(kVK_Space), modifiers: 0)
        if actionKey != bareSpace {
            return "识别图片文字（\(actionKey.displayString)）"
        }
        return "识别图片文字（⇧↩ 或 ⌘C）"
    }

    private static func matches(actionKey: ActionKey, keyCode: Int, flags: NSEvent.ModifierFlags) -> Bool {
        var bits = 0
        if flags.contains(.command) { bits |= 256 }
        if flags.contains(.shift) { bits |= 512 }
        if flags.contains(.option) { bits |= 2048 }
        if flags.contains(.control) { bits |= 4096 }
        guard bits == actionKey.modifiers else { return false }
        if keyCode == actionKey.keyCode { return true }
        return (actionKey.keyCode == Int(kVK_Return) && keyCode == Int(kVK_ANSI_KeypadEnter))
            || (actionKey.keyCode == Int(kVK_ANSI_KeypadEnter) && keyCode == Int(kVK_Return))
    }

    private static func clampedX(_ proposed: CGFloat, width: CGFloat, in frame: CGRect) -> CGFloat {
        min(max(proposed, frame.minX + 16), frame.maxX - width - 16)
    }

    private static func formattedNumber(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    // MARK: - Layout & Panel Lifecycle

    private func activeScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
    }

    private func computeLayout(for screen: NSScreen, notice: Notice) -> IslandLayout {
        let safeTop = screen.safeAreaInsets.top
        let auxLeft = screen.auxiliaryTopLeftArea
        let auxRight = screen.auxiliaryTopRightArea

        let font = Palette.mono(12, weight: .medium)
        let leftWidth = ceil((notice.leftText as NSString).size(withAttributes: [.font: font]).width) + 34
        let rightWidth = ceil((notice.rightText as NSString).size(withAttributes: [.font: font]).width) + 34

        let compactWidth: CGFloat
        if safeTop > 0 {
            let notchW: CGFloat
            if let l = auxLeft, let r = auxRight, r.minX > l.maxX {
                notchW = max(140, r.minX - l.maxX)
            } else {
                notchW = 184
            }
            let ear = min(max(leftWidth, rightWidth, 88), 160)
            compactWidth = notchW + ear * 2 + 12
        } else {
            compactWidth = min(max(leftWidth + rightWidth + 24, 210), 420)
        }

        let hasImage = notice.preview?.displayImage != nil
        let hasText = !(notice.preview?.detailText?.isEmpty ?? true)
        let expandedWidth: CGFloat = hasImage ? 408 : 372
        let topNotchOffset: CGFloat = safeTop > 0 ? min(safeTop, 36) : 6
        let expandedHeight: CGFloat
        if hasImage {
            expandedHeight = topNotchOffset + 236
        } else if hasText {
            expandedHeight = topNotchOffset + 168
        } else {
            expandedHeight = topNotchOffset + 108
        }

        return Self.layout(
            for: screen.frame,
            safeAreaTop: safeTop,
            auxiliaryLeft: auxLeft,
            auxiliaryRight: auxRight,
            compactWidth: compactWidth,
            compactHeight: safeTop > 0 ? max(34, min(safeTop, 38)) : 34,
            expandedSize: CGSize(width: expandedWidth, height: expandedHeight)
        )
    }

    private func createPanelIfNeeded(layout: IslandLayout) {
        if panel != nil { return }
        let window = IslandPanel(
            contentRect: layout.compactFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.ignoresMouseEvents = false
        window.isMovableByWindowBackground = false
        window.allowsKeyFocus = false
        window.delegate = self
        window.onKeyEvent = { [weak self] event in
            self?.handleKeyEvent(event) ?? false
        }

        let surface = IslandSurfaceView(frame: CGRect(origin: .zero, size: layout.compactFrame.size))
        surface.onHoverChanged = { [weak self] hovered in
            self?.handleHoverChanged(hovered)
        }
        surface.onSurfaceClicked = { [weak self] in
            self?.handleSurfaceClick()
        }
        window.contentView = surface
        panel = window
        surfaceView = surface
    }

    // MARK: - Animation & State Transitions

    private var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private func presentEntrance(layout: IslandLayout) {
        guard let panel else { return }
        let target = layout.compactFrame

        if reduceMotion {
            panel.alphaValue = 1
            panel.setFrame(target, display: true)
            panel.orderFrontRegardless()
            return
        }

        var start = target
        if layout.hasNotch {
            let tuckedWidth = max(layout.notchWidth, target.width * 0.56)
            start = CGRect(
                x: (target.midX - tuckedWidth / 2).rounded(),
                y: target.maxY - target.height * 0.78,
                width: tuckedWidth.rounded(),
                height: (target.height * 0.78).rounded()
            )
            panel.alphaValue = 0.85
        } else {
            start.origin.y += 8
            panel.alphaValue = 0
        }

        panel.setFrame(start, display: false)
        panel.orderFrontRegardless()

        if let layer = surfaceView?.layer {
            let spring = CASpringAnimation(keyPath: "transform.scale.x")
            spring.fromValue = layout.hasNotch ? 0.88 : 0.94
            spring.toValue = 1.0
            spring.damping = 20
            spring.stiffness = 320
            spring.mass = 0.85
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: "island.entrance.scaleX")
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = layout.hasNotch ? 0.30 : 0.20
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 1.18, 0.42, 1.0)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(target, display: true)
        }
    }

    private func animateMorph(to frame: CGRect, layout: IslandLayout, expanded: Bool) {
        guard let panel else { return }
        if reduceMotion {
            panel.setFrame(frame, display: true)
            return
        }

        if let layer = surfaceView?.layer {
            let spring = CASpringAnimation(keyPath: "bounds.size")
            spring.damping = 24
            spring.stiffness = 300
            spring.mass = 0.9
            spring.duration = spring.settlingDuration
            layer.add(spring, forKey: "island.morph")
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = expanded ? 0.28 : 0.24
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 1.16, 0.42, 1.0)
            panel.animator().setFrame(frame, display: true)
        }
    }

    private func animateDismissOut() {
        guard let panel, let layout = currentLayout else {
            close()
            return
        }
        let targetPanel = panel
        cancelHoverTimers()
        dismissWork?.cancel()
        dismissWork = nil
        closeQuickLook()
        isHovered = false
        currentNotice = nil
        currentLayout = nil
        phase = .hidden
        self.panel = nil
        self.surfaceView = nil
        targetPanel.allowsKeyFocus = false

        if reduceMotion {
            targetPanel.orderOut(nil)
            targetPanel.close()
            return
        }

        var endFrame = targetPanel.frame
        if layout.hasNotch {
            let tuckedWidth = max(layout.notchWidth, endFrame.width * 0.54)
            endFrame = CGRect(
                x: (endFrame.midX - tuckedWidth / 2).rounded(),
                y: endFrame.maxY - endFrame.height * 0.72,
                width: tuckedWidth.rounded(),
                height: (endFrame.height * 0.72).rounded()
            )
        } else {
            endFrame.origin.y += 6
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            targetPanel.animator().alphaValue = 0
            targetPanel.animator().setFrame(endFrame, display: true)
        }, completionHandler: {
            Task { @MainActor in
                targetPanel.orderOut(nil)
                targetPanel.close()
            }
        })
    }

    // MARK: - Hover, Expand & Collapse

    private func cancelHoverTimers() {
        hoverOpenWork?.cancel()
        hoverOpenWork = nil
        hoverCloseWork?.cancel()
        hoverCloseWork = nil
    }

    private func handleHoverChanged(_ hovered: Bool) {
        isHovered = hovered
        cancelHoverTimers()

        if hovered {
            dismissWork?.cancel()
            dismissWork = nil
            guard phase == .compact, currentNotice?.isExpandable == true else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isHovered, self.phase == .compact else { return }
                self.expand()
            }
            hoverOpenWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverExpandDelay, execute: work)
        } else {
            if phase == .expanded && !isQuickLookVisible {
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.isHovered, self.phase == .expanded, !self.isQuickLookVisible else { return }
                    self.collapse()
                }
                hoverCloseWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverCollapseDelay, execute: work)
            } else if phase == .compact {
                scheduleLifecycleDismissIfNeeded()
            }
        }
    }

    private func handleSurfaceClick() {
        guard let notice = currentNotice else { return }
        if phase == .compact && notice.isExpandable {
            cancelHoverTimers()
            expand()
        }
    }

    func expand() {
        guard phase == .compact, let notice = currentNotice, notice.isExpandable, let layout = currentLayout else { return }
        cancelHoverTimers()
        dismissWork?.cancel()
        dismissWork = nil
        phase = .expanded
        panel?.allowsKeyFocus = true
        updateSurfaceContent(notice: notice, layout: layout, phase: .expanded)
        animateMorph(to: layout.expandedFrame, layout: layout, expanded: true)
        panel?.makeKey()
    }

    func collapse() {
        guard phase == .expanded, let notice = currentNotice, let layout = currentLayout else { return }
        cancelHoverTimers()
        closeQuickLook()
        phase = .compact
        panel?.allowsKeyFocus = false
        if panel?.isKeyWindow == true {
            panel?.resignKey()
        }
        updateSurfaceContent(notice: notice, layout: layout, phase: .compact)
        animateMorph(to: layout.compactFrame, layout: layout, expanded: false)
        scheduleLifecycleDismissIfNeeded()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard !isQuickLookVisible, phase == .expanded, !isHovered else { return }
        collapse()
    }

    private func scheduleLifecycleDismissIfNeeded() {
        dismissWork?.cancel()
        dismissWork = nil
        guard let notice = currentNotice, phase == .compact, !isHovered, !isQuickLookVisible else { return }

        let delay: TimeInterval?
        switch notice.lifecycle {
        case .transient(let seconds): delay = seconds
        case .recoverable(let seconds): delay = seconds
        case .ongoing, .persistent: delay = nil
        }

        guard let delay else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.phase == .compact, !self.isHovered, !self.isQuickLookVisible else { return }
            self.animateDismissOut()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Keyboard Routing

    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard let notice = currentNotice else { return false }
        let selection = surfaceView?.selectedPreviewText
        if phase == .expanded, let selection, let copy = notice.onCopyText,
           event.keyCode == kVK_ANSI_C, event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command {
            copy(selection)
            return true
        }
        guard let command = Self.resolveExpandedCommand(
            phase: phase,
            quickLookVisible: isQuickLookVisible,
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            ocrActionKey: notice.ocrActionKey,
            hasImage: notice.preview?.displayImage != nil,
            hasOCR: notice.onOCR != nil,
            hasSave: notice.onSave != nil,
            hasCopyableText: notice.onCopyText != nil,
            hasTextSelection: selection != nil
        ) else {
            return false
        }

        switch command {
        case .toggleQuickLook:
            toggleQuickLook()
        case .closeQuickLook:
            closeQuickLook()
        case .runOCR:
            closeQuickLook()
            notice.onOCR?()
        case .save:
            closeQuickLook()
            notice.onSave?()
        case .copyText:
            copyPreviewText()
        case .collapse:
            if let cancel = notice.onCancel {
                cancel()
                animateDismissOut()
            } else if notice.lifecycle == .persistent {
                animateDismissOut()
            } else {
                collapse()
            }
        case .dismiss:
            animateDismissOut()
        }
        return true
    }

    private func copyPreviewText() {
        guard let notice = currentNotice, let text = notice.preview?.detailText, !text.isEmpty else { return }
        notice.onCopyText?(text)
        guard currentNotice?.onCopyText != nil else { return }
        showEphemeralFeedback("已复制 \(text.count) 字")
    }

    private func showEphemeralFeedback(_ text: String) {
        ephemeralFeedback = text
        if let notice = currentNotice, let layout = currentLayout {
            updateSurfaceContent(notice: notice, layout: layout, phase: phase)
        }
        feedbackResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.ephemeralFeedback = nil
            if let notice = self.currentNotice, let layout = self.currentLayout {
                self.updateSurfaceContent(notice: notice, layout: layout, phase: self.phase)
            }
        }
        feedbackResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }

    // MARK: - 1:1 Quick Look Preview

    private func toggleQuickLook() {
        if isQuickLookVisible {
            closeQuickLook()
        } else {
            openQuickLook()
        }
    }

    private func openQuickLook() {
        guard let notice = currentNotice, let image = notice.preview?.displayImage, let screen = activeScreen() else { return }
        closeQuickLook()

        let ql = IslandQuickLookPanel(
            image: image,
            title: notice.preview?.dimensionsLabel ?? "\(image.width)×\(image.height)",
            screen: screen,
            hasSave: notice.onSave != nil,
            onSave: { [weak self] in
                self?.closeQuickLook()
                self?.currentNotice?.onSave?()
            },
            onClose: { [weak self] in
                self?.closeQuickLook()
            },
            onKeyEvent: { [weak self] event in
                self?.handleKeyEvent(event) ?? false
            }
        )
        quickLookPanel = ql
        ql.present(reduceMotion: reduceMotion)
    }

    private func closeQuickLook() {
        guard let ql = quickLookPanel else { return }
        quickLookPanel = nil
        ql.dismiss(reduceMotion: reduceMotion)
        if phase == .expanded {
            panel?.makeKey()
        }
    }

    // MARK: - Content Rendering

    private func updateSurfaceContent(notice: Notice, layout: IslandLayout, phase: Phase) {
        guard let surfaceView else { return }
        let topR = layout.hasNotch ? 0 : (phase == .expanded ? layout.expandedBottomCornerRadius : layout.topCornerRadius)
        let bottomR = phase == .expanded ? layout.expandedBottomCornerRadius : layout.bottomCornerRadius
        let fillColor = layout.hasNotch ? Palette.notchShell : (phase == .expanded ? Palette.expandedCard : Palette.flatShell)
        surfaceView.configureShell(
            fill: fillColor,
            border: Palette.shellBorder,
            topRadius: topR,
            bottomRadius: bottomR,
            hasNotch: layout.hasNotch
        )

        if phase == .expanded {
            let actions = buildExpandedActions(for: notice)
            surfaceView.renderExpanded(
                notice: notice,
                layout: layout,
                feedback: ephemeralFeedback,
                actions: actions,
                reduceMotion: reduceMotion
            )
        } else {
            surfaceView.renderCompact(
                notice: notice,
                layout: layout,
                reduceMotion: reduceMotion
            )
        }
    }

    private func buildExpandedActions(for notice: Notice) -> [Action] {
        var actions: [Action] = []

        if let primary = notice.primaryAction {
            actions.append(primary)
        }

        if let onSave = notice.onSave {
            let title = notice.tone == .warning && notice.onCopyText == nil ? "另存为 PNG" : "保存"
            actions.append(Action(
                title: title,
                symbolName: "square.and.arrow.down",
                isPrimary: actions.isEmpty && notice.onCopyText == nil,
                toolTip: "保存为 PNG（⌘S）",
                handler: onSave
            ))
        }

        if notice.preview?.displayImage != nil {
            actions.append(Action(
                title: "大图",
                symbolName: "eye",
                isPrimary: false,
                toolTip: "切换 1:1 大图预览（Space）",
                handler: { [weak self] in
                    self?.toggleQuickLook()
                }
            ))
        }

        if let onOCR = notice.onOCR {
            actions.append(Action(
                title: "取字",
                symbolName: "text.viewfinder",
                isPrimary: false,
                toolTip: Self.ocrShortcutHint(for: notice.ocrActionKey),
                handler: { [weak self] in
                    self?.closeQuickLook()
                    onOCR()
                }
            ))
        }

        if notice.onCopyText != nil {
            actions.append(Action(
                title: "复制",
                symbolName: "doc.on.doc",
                isPrimary: true,
                toolTip: "再次复制识别文字（⌘C）",
                handler: { [weak self] in
                    self?.copyPreviewText()
                }
            ))
        }

        if let onCancel = notice.onCancel {
            actions.append(Action(
                title: "取消",
                symbolName: "xmark",
                isPrimary: false,
                toolTip: "取消当前识别（Esc）",
                handler: { [weak self] in
                    onCancel()
                    self?.animateDismissOut()
                }
            ))
        }

        if let secondary = notice.secondaryAction {
            actions.append(secondary)
        }

        if notice.lifecycle == .persistent {
            actions.append(Action(
                title: "关闭",
                symbolName: "xmark",
                isPrimary: false,
                toolTip: "关闭提示（Esc）",
                handler: { [weak self] in
                    self?.animateDismissOut()
                }
            ))
        }

        return actions
    }
}

// MARK: - Island Panel

@MainActor
private final class IslandPanel: NSPanel {
    var allowsKeyFocus = false
    var onKeyEvent: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { allowsKeyFocus }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onKeyEvent?(event) == true { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, onKeyEvent?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Island Surface View

@MainActor
private final class IslandSurfaceView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onSurfaceClicked: (() -> Void)?

    private let shapeLayer = CAShapeLayer()
    private let borderLayer = CAShapeLayer()
    private let contentRoot = NSView()
    private var tracking: NSTrackingArea?
    private weak var selectableTextView: NSTextView?

    private var fillColor: NSColor = NSColor(srgbRed: 15 / 255, green: 14 / 255, blue: 13 / 255, alpha: 1)
    private var borderColor: NSColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.14)
    private var topRadius: CGFloat = 0
    private var bottomRadius: CGFloat = 16
    private var hasNotch = true
    private var actionHandlers: [() -> Void] = []

    var selectedPreviewText: String? {
        guard let tv = selectableTextView, tv.selectedRange().length > 0 else { return nil }
        return (tv.string as NSString).substring(with: tv.selectedRange())
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(shapeLayer)
        layer?.addSublayer(borderLayer)

        contentRoot.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentRoot)
        NSLayoutConstraint.activate([
            contentRoot.topAnchor.constraint(equalTo: topAnchor),
            contentRoot.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentRoot.trailingAnchor.constraint(equalTo: trailingAnchor),
            contentRoot.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configureShell(fill: NSColor, border: NSColor, topRadius: CGFloat, bottomRadius: CGFloat, hasNotch: Bool) {
        self.fillColor = fill
        self.borderColor = border
        self.topRadius = topRadius
        self.bottomRadius = bottomRadius
        self.hasNotch = hasNotch
        updateShellPaths()
    }

    override func layout() {
        super.layout()
        updateShellPaths()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        onSurfaceClicked?()
        super.mouseDown(with: event)
    }

    private func updateShellPaths() {
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = Self.asymmetricRoundedPath(in: bounds, topRadius: topRadius, bottomRadius: bottomRadius)
        shapeLayer.frame = bounds
        shapeLayer.path = path
        shapeLayer.fillColor = fillColor.cgColor

        let strokeRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        borderLayer.frame = bounds
        borderLayer.path = Self.asymmetricRoundedPath(
            in: strokeRect,
            topRadius: max(0, topRadius - 0.5),
            bottomRadius: max(0, bottomRadius - 0.5)
        )
        borderLayer.fillColor = nil
        borderLayer.strokeColor = borderColor.cgColor
        borderLayer.lineWidth = 1
        CATransaction.commit()
    }

    /// Builds a path in AppKit's non-flipped coordinate space (y=0 bottom, y=maxY top).
    private static func asymmetricRoundedPath(in rect: CGRect, topRadius: CGFloat, bottomRadius: CGFloat) -> CGPath {
        let tr = min(topRadius, rect.width / 2, rect.height / 2)
        let br = min(bottomRadius, rect.width / 2, rect.height / 2)
        let path = CGMutablePath()
        // Start at top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY - tr))
        if tr > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                        tangent2End: CGPoint(x: rect.minX + tr, y: rect.maxY), radius: tr)
        } else {
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
        // Top-right
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.maxY))
        if tr > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                        tangent2End: CGPoint(x: rect.maxX, y: rect.maxY - tr), radius: tr)
        }
        // Bottom-right
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + br))
        if br > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.maxX - br, y: rect.minY), radius: br)
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        }
        // Bottom-left
        path.addLine(to: CGPoint(x: rect.minX + br, y: rect.minY))
        if br > 0 {
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.minY),
                        tangent2End: CGPoint(x: rect.minX, y: rect.minY + br), radius: br)
        }
        path.closeSubpath()
        return path
    }

    // MARK: - Render Compact

    func renderCompact(notice: CopyNotice.Notice, layout: CopyNotice.IslandLayout, reduceMotion: Bool) {
        clearContent()

        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false

        let leftEar = makeEarStack()
        if let thumb = notice.preview?.thumbnail, notice.tone != .progress {
            let thumbView = NSImageView()
            thumbView.image = NSImage(cgImage: thumb, size: NSSize(width: thumb.width, height: thumb.height))
            thumbView.imageScaling = .scaleProportionallyUpOrDown
            thumbView.wantsLayer = true
            thumbView.layer?.cornerRadius = 4
            thumbView.layer?.masksToBounds = true
            thumbView.layer?.borderWidth = 0.5
            thumbView.layer?.borderColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.25).cgColor
            thumbView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                thumbView.widthAnchor.constraint(equalToConstant: 20),
                thumbView.heightAnchor.constraint(equalToConstant: 16)
            ])
            leftEar.addArrangedSubview(thumbView)
        } else {
            leftEar.addArrangedSubview(makeStatusIndicator(tone: notice.tone, reduceMotion: reduceMotion))
        }

        let leftLabel = makeLabel(
            notice.leftText,
            size: 12,
            weight: .medium,
            color: NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.78)
        )
        leftEar.addArrangedSubview(leftLabel)

        let rightEar = makeEarStack()
        if notice.preview?.thumbnail != nil, notice.tone != .progress {
            rightEar.addArrangedSubview(makeStatusIndicator(tone: notice.tone, reduceMotion: reduceMotion))
        }
        let rightColor: NSColor
        switch notice.tone {
        case .progress:
            rightColor = NSColor(srgbRed: 223 / 255, green: 123 / 255, blue: 88 / 255, alpha: 1)
        case .warning:
            rightColor = NSColor(srgbRed: 232 / 255, green: 165 / 255, blue: 75 / 255, alpha: 1)
        case .error:
            rightColor = NSColor(srgbRed: 223 / 255, green: 91 / 255, blue: 75 / 255, alpha: 1)
        case .success:
            rightColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 1)
        }
        let rightLabel = makeLabel(notice.rightText, size: 12, weight: .medium, color: rightColor)
        rightEar.addArrangedSubview(rightLabel)

        row.addArrangedSubview(leftEar)

        if layout.hasNotch {
            let notchSpacer = NSView()
            notchSpacer.translatesAutoresizingMaskIntoConstraints = false
            notchSpacer.widthAnchor.constraint(equalToConstant: layout.notchWidth).isActive = true
            row.addArrangedSubview(notchSpacer)
        } else {
            let flex = NSView()
            flex.translatesAutoresizingMaskIntoConstraints = false
            flex.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row.addArrangedSubview(flex)
        }

        row.addArrangedSubview(rightEar)

        contentRoot.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: contentRoot.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: contentRoot.trailingAnchor, constant: -14),
            row.centerYAnchor.constraint(equalTo: contentRoot.centerYAnchor)
        ])
    }

    // MARK: - Render Expanded

    func renderExpanded(
        notice: CopyNotice.Notice,
        layout: CopyNotice.IslandLayout,
        feedback: String?,
        actions: [CopyNotice.Action],
        reduceMotion: Bool
    ) {
        clearContent()

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Header row
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8
        header.translatesAutoresizingMaskIntoConstraints = false

        header.addArrangedSubview(makeStatusIndicator(tone: notice.tone, reduceMotion: reduceMotion))
        let headerTitle = makeLabel(
            feedback ?? notice.expandedTitle,
            size: 13,
            weight: .medium,
            color: NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 1)
        )
        headerTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        header.addArrangedSubview(headerTitle)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        header.addArrangedSubview(spacer)

        if let meta = notice.preview?.metadataLabel {
            let metaLabel = makeLabel(
                meta,
                size: 11,
                weight: .regular,
                color: NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.56)
            )
            header.addArrangedSubview(metaLabel)
        }

        stack.addArrangedSubview(header)
        header.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Preview body
        if let preview = notice.preview {
            let card = makePreviewCard(preview: preview, tone: notice.tone, reduceMotion: reduceMotion)
            stack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // Action row (pure SF Symbol + short verb)
        if !actions.isEmpty {
            let actionRow = NSStackView()
            actionRow.orientation = .horizontal
            actionRow.alignment = .centerY
            actionRow.spacing = 8
            actionRow.translatesAutoresizingMaskIntoConstraints = false

            for action in actions {
                let button = makeActionButton(action)
                actionRow.addArrangedSubview(button)
            }

            let trailingSpacer = NSView()
            trailingSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            actionRow.addArrangedSubview(trailingSpacer)

            if notice.lifecycle != .persistent && notice.lifecycle != .ongoing {
                let hint = makeLabel(
                    "移开自动收起",
                    size: 11,
                    weight: .regular,
                    color: NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.45)
                )
                actionRow.addArrangedSubview(hint)
            }

            stack.addArrangedSubview(actionRow)
            actionRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let topPad: CGFloat = layout.hasNotch ? max(36, layout.compactFrame.height + 4) : 14
        contentRoot.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentRoot.topAnchor, constant: topPad),
            stack.leadingAnchor.constraint(equalTo: contentRoot.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: contentRoot.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: contentRoot.bottomAnchor, constant: -14)
        ])
    }

    private func makePreviewCard(preview: CopyNotice.Preview, tone: CopyNotice.Tone, reduceMotion: Bool) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        card.layer?.cornerRadius = 10
        card.layer?.masksToBounds = true
        card.translatesAutoresizingMaskIntoConstraints = false

        if let cgImage = preview.displayImage {
            card.layer?.backgroundColor = NSColor(srgbRed: 35 / 255, green: 33 / 255, blue: 28 / 255, alpha: 1).cgColor
            card.layer?.borderWidth = 1
            card.layer?.borderColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.14).cgColor

            let imgView = NSImageView()
            // Keep the image's intrinsic size inside the card even for a 24k scroll capture.
            let scale = min(1, 356 / CGFloat(cgImage.width), 106 / CGFloat(cgImage.height))
            imgView.image = NSImage(cgImage: cgImage, size: NSSize(width: CGFloat(cgImage.width) * scale,
                                                                   height: CGFloat(cgImage.height) * scale))
            imgView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
            imgView.imageScaling = .scaleProportionallyDown
            imgView.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(imgView)

            if let detail = preview.detailText, !detail.isEmpty {
                let caption = makeLabel(
                    detail,
                    size: 11,
                    weight: .regular,
                    color: NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.72)
                )
                caption.lineBreakMode = .byWordWrapping
                caption.maximumNumberOfLines = 2
                card.addSubview(caption)
                NSLayoutConstraint.activate([
                    card.heightAnchor.constraint(equalToConstant: 122),
                    imgView.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
                    imgView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
                    imgView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
                    imgView.bottomAnchor.constraint(equalTo: caption.topAnchor, constant: -6),
                    caption.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
                    caption.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
                    caption.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)
                ])
            } else {
                NSLayoutConstraint.activate([
                    card.heightAnchor.constraint(equalToConstant: 122),
                    imgView.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
                    imgView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
                    imgView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
                    imgView.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)
                ])
            }
            return card
        }

        // Warm paper card for OCR text / progress / error detail
        card.layer?.backgroundColor = NSColor(srgbRed: 246 / 255, green: 244 / 255, blue: 237 / 255, alpha: 1).cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor(srgbRed: 220 / 255, green: 214 / 255, blue: 198 / 255, alpha: 1).cgColor

        if tone == .progress {
            let note = makeLabel(
                preview.progressHint ?? preview.detailText ?? "正在本地识别文字…",
                size: 11,
                weight: .regular,
                color: NSColor(srgbRed: 94 / 255, green: 89 / 255, blue: 79 / 255, alpha: 1)
            )
            note.lineBreakMode = .byWordWrapping
            note.maximumNumberOfLines = 2
            card.addSubview(note)

            let bar = IndeterminateTerracottaBar(reduceMotion: reduceMotion)
            bar.translatesAutoresizingMaskIntoConstraints = false
            card.addSubview(bar)

            NSLayoutConstraint.activate([
                card.heightAnchor.constraint(equalToConstant: 66),
                note.topAnchor.constraint(equalTo: card.topAnchor, constant: 11),
                note.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
                note.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
                bar.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
                bar.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
                bar.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
                bar.heightAnchor.constraint(equalToConstant: 3)
            ])
            return card
        }

        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.isSelectable = preview.isTextSelectable
            tv.drawsBackground = false
            tv.textContainerInset = NSSize(width: 8, height: 8)
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 4
            tv.textStorage?.setAttributedString(NSAttributedString(
                string: preview.detailText ?? "",
                attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                    .foregroundColor: NSColor(srgbRed: 30 / 255, green: 29 / 255, blue: 26 / 255, alpha: 1),
                    .paragraphStyle: para
                ]
            ))
            selectableTextView = tv
        }

        card.addSubview(scroll)
        NSLayoutConstraint.activate([
            card.heightAnchor.constraint(equalToConstant: 74),
            scroll.topAnchor.constraint(equalTo: card.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: card.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: card.bottomAnchor)
        ])
        return card
    }

    private func makeActionButton(_ action: CopyNotice.Action) -> NSButton {
        let index = actionHandlers.count
        actionHandlers.append(action.handler)

        let button = IslandActionButton(
            title: action.title,
            symbolName: action.symbolName,
            isPrimary: action.isPrimary
        )
        button.tag = index
        button.toolTip = action.toolTip
        button.target = self
        button.action = #selector(actionButtonClicked(_:))
        return button
    }

    @objc private func actionButtonClicked(_ sender: NSButton) {
        guard actionHandlers.indices.contains(sender.tag) else { return }
        actionHandlers[sender.tag]()
    }

    private func makeEarStack() -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private func makeLabel(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .monospacedSystemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    private func makeStatusIndicator(tone: CopyNotice.Tone, reduceMotion: Bool) -> NSView {
        if tone == .progress {
            let spinner = TerracottaSpinnerView(reduceMotion: reduceMotion)
            spinner.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                spinner.widthAnchor.constraint(equalToConstant: 14),
                spinner.heightAnchor.constraint(equalToConstant: 14)
            ])
            return spinner
        }

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 4
        let color: NSColor
        switch tone {
        case .success: color = NSColor(srgbRed: 82 / 255, green: 183 / 255, blue: 136 / 255, alpha: 1)
        case .warning: color = NSColor(srgbRed: 232 / 255, green: 165 / 255, blue: 75 / 255, alpha: 1)
        case .error: color = NSColor(srgbRed: 223 / 255, green: 91 / 255, blue: 75 / 255, alpha: 1)
        case .progress: color = NSColor(srgbRed: 201 / 255, green: 100 / 255, blue: 66 / 255, alpha: 1)
        }
        dot.layer?.backgroundColor = color.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8),
            dot.heightAnchor.constraint(equalToConstant: 8)
        ])
        return dot
    }

    private func clearContent() {
        selectableTextView = nil
        actionHandlers.removeAll()
        for subview in contentRoot.subviews {
            subview.removeFromSuperview()
        }
    }
}

// MARK: - Island Controls

@MainActor
private final class IslandActionButton: NSButton {
    private let isPrimary: Bool
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, symbolName: String, isPrimary: Bool) {
        self.isPrimary = isPrimary
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageLeading
        imageHugsTitle = true
        font = .monospacedSystemFont(ofSize: 12, weight: isPrimary ? .medium : .regular)
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) {
            image = sym
        }
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        applyStyle()
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 18, height: max(26, base.height + 8))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        applyStyle()
    }

    private func applyStyle() {
        let textColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 1)
        contentTintColor = textColor
        attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: isPrimary ? .medium : .regular),
                .foregroundColor: textColor
            ]
        )
        if isPrimary {
            let bg = hovered
                ? NSColor(srgbRed: 215 / 255, green: 113 / 255, blue: 78 / 255, alpha: 1)
                : NSColor(srgbRed: 201 / 255, green: 100 / 255, blue: 66 / 255, alpha: 1)
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = bg.cgColor
        } else {
            let bg = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: hovered ? 0.16 : 0.08)
            layer?.backgroundColor = bg.cgColor
            layer?.borderColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.16).cgColor
        }
    }
}

@MainActor
private final class TerracottaSpinnerView: NSView {
    private let trackLayer = CAShapeLayer()
    private let arcLayer = CAShapeLayer()
    private let reduceMotion: Bool

    init(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        super.init(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
        wantsLayer = true
        layer?.addSublayer(trackLayer)
        layer?.addSublayer(arcLayer)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let circle = CGPath(ellipseIn: rect, transform: nil)
        trackLayer.frame = bounds
        trackLayer.path = circle
        trackLayer.fillColor = nil
        trackLayer.strokeColor = NSColor(srgbRed: 201 / 255, green: 100 / 255, blue: 66 / 255, alpha: 0.25).cgColor
        trackLayer.lineWidth = 2

        arcLayer.frame = bounds
        arcLayer.path = circle
        arcLayer.fillColor = nil
        arcLayer.strokeColor = NSColor(srgbRed: 201 / 255, green: 100 / 255, blue: 66 / 255, alpha: 1).cgColor
        arcLayer.lineWidth = 2
        arcLayer.lineCap = .round
        arcLayer.strokeStart = 0
        arcLayer.strokeEnd = 0.72

        if !reduceMotion && arcLayer.animation(forKey: "spin") == nil {
            let spin = CABasicAnimation(keyPath: "transform.rotation.z")
            spin.fromValue = 0
            spin.toValue = -Double.pi * 2
            spin.duration = 0.9
            spin.repeatCount = .infinity
            arcLayer.add(spin, forKey: "spin")
        }
    }
}

@MainActor
private final class IndeterminateTerracottaBar: NSView {
    private let runner = CALayer()
    private let reduceMotion: Bool

    init(reduceMotion: Bool) {
        self.reduceMotion = reduceMotion
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 1.5
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(srgbRed: 226 / 255, green: 221 / 255, blue: 208 / 255, alpha: 1).cgColor
        runner.cornerRadius = 1.5
        runner.backgroundColor = NSColor(srgbRed: 201 / 255, green: 100 / 255, blue: 66 / 255, alpha: 1).cgColor
        layer?.addSublayer(runner)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let barW = max(48, bounds.width * 0.36)
        let centerX = reduceMotion ? bounds.width / 2 : max(barW / 2, bounds.width * 0.28)
        runner.frame = CGRect(x: centerX - barW / 2, y: 0, width: barW, height: bounds.height)
        if !reduceMotion && runner.animation(forKey: "slide") == nil && bounds.width > barW + 4 {
            let anim = CABasicAnimation(keyPath: "position.x")
            anim.fromValue = barW / 2
            anim.toValue = bounds.width - barW / 2
            anim.duration = 1.15
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            runner.add(anim, forKey: "slide")
        }
    }
}

// MARK: - 1:1 Quick Look Preview Panel

@MainActor
private final class IslandQuickLookPanel: NSPanel {
    private let onKeyEvent: (NSEvent) -> Bool
    private let onSaveHandler: () -> Void
    private let onCloseHandler: () -> Void

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(
        image: CGImage,
        title: String,
        screen: NSScreen,
        hasSave: Bool,
        onSave: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onKeyEvent: @escaping (NSEvent) -> Bool
    ) {
        self.onSaveHandler = onSave
        self.onCloseHandler = onClose
        self.onKeyEvent = onKeyEvent

        let scale = max(screen.backingScaleFactor, 1)
        let naturalSize = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let visible = screen.visibleFrame
        let maxW = max(320, visible.width * 0.82)
        let maxH = max(240, visible.height * 0.78)
        let chromeH: CGFloat = 96
        let contentW = min(max(naturalSize.width + 28, 360), maxW)
        let contentH = min(max(naturalSize.height + chromeH, 240), maxH)
        let frame = CGRect(
            x: (visible.midX - contentW / 2).rounded(),
            y: (visible.midY - contentH / 2).rounded(),
            width: contentW.rounded(),
            height: contentH.rounded()
        )

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        buildContent(image: image, title: title, naturalSize: naturalSize, hasSave: hasSave)
    }

    private func buildContent(image: CGImage, title: String, naturalSize: CGSize, hasSave: Bool) {
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor(srgbRed: 25 / 255, green: 24 / 255, blue: 21 / 255, alpha: 0.98).cgColor
        root.layer?.cornerRadius = 14
        root.layer?.borderWidth = 1
        root.layer?.borderColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.18).cgColor
        root.layer?.masksToBounds = true
        contentView = root

        let header = NSTextField(labelWithString: "\(title) · 1:1 预览")
        header.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        header.textColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.9)
        header.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(header)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 9
        scroll.layer?.backgroundColor = NSColor(srgbRed: 35 / 255, green: 33 / 255, blue: 28 / 255, alpha: 1).cgColor
        scroll.layer?.borderWidth = 1
        scroll.layer?.borderColor = NSColor(srgbRed: 247 / 255, green: 245 / 255, blue: 239 / 255, alpha: 0.12).cgColor
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let nsImage = NSImage(cgImage: image, size: naturalSize)
        let imageView = NSImageView(frame: CGRect(origin: .zero, size: naturalSize))
        imageView.image = nsImage
        imageView.imageScaling = .scaleNone
        scroll.documentView = imageView
        root.addSubview(scroll)

        let footer = NSStackView()
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        if hasSave {
            let saveBtn = IslandActionButton(title: "另存为 PNG", symbolName: "square.and.arrow.down", isPrimary: true)
            saveBtn.toolTip = "保存为 PNG（⌘S）"
            saveBtn.target = self
            saveBtn.action = #selector(saveClicked)
            footer.addArrangedSubview(saveBtn)
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footer.addArrangedSubview(spacer)

        let closeBtn = IslandActionButton(title: "关闭", symbolName: "xmark", isPrimary: false)
        closeBtn.toolTip = "关闭预览（Space 或 Esc）"
        closeBtn.target = self
        closeBtn.action = #selector(closeClicked)
        footer.addArrangedSubview(closeBtn)
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            header.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -14),

            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)
        ])
    }

    func present(reduceMotion: Bool) {
        if reduceMotion {
            alphaValue = 1
            makeKeyAndOrderFront(nil)
            return
        }
        alphaValue = 0
        makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            animator().alphaValue = 1
        }
    }

    func dismiss(reduceMotion: Bool) {
        if reduceMotion {
            orderOut(nil)
            close()
            return
        }
        let target = self
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            target.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                target.orderOut(nil)
                target.close()
            }
        })
    }

    override func keyDown(with event: NSEvent) {
        if onKeyEvent(event) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, onKeyEvent(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    @objc private func saveClicked() { onSaveHandler() }
    @objc private func closeClicked() { onCloseHandler() }
}
