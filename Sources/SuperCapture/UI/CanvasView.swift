import AppKit
import QuartzCore

/// Pure geometric placement for the overlay's two-tier toolbar, secondary strip,
/// and in-place selection dimension badge.
enum OverlayToolbarLayout {
    enum Placement: Equatable {
        case below
        case above
        case insideBottom
    }

    struct Result: Equatable {
        let placement: Placement
        let toolbarFrame: CGRect
        let secondaryFrame: CGRect?
    }

    static func place(selection: CGRect,
                      in bounds: CGRect,
                      toolbarSize: CGSize,
                      secondarySize: CGSize? = nil,
                      margin: CGFloat = 8,
                      gap: CGFloat = 10,
                      secondaryGap: CGFloat = 6) -> Result {
        let secHeight = secondarySize?.height ?? 0
        let totalHeight = toolbarSize.height + (secHeight > 0 ? secondaryGap + secHeight : 0)

        let placement: Placement
        if selection.minY - gap - totalHeight >= bounds.minY + margin {
            placement = .below
        } else if selection.maxY + gap + totalHeight <= bounds.maxY - margin {
            placement = .above
        } else {
            placement = .insideBottom
        }

        let clampedToolbarX = clampX(centeredAt: selection.midX, width: toolbarSize.width,
                                     in: bounds, margin: margin)

        let toolbarY: CGFloat
        let secondaryY: CGFloat?
        switch placement {
        case .below:
            toolbarY = selection.minY - gap - toolbarSize.height
            secondaryY = secHeight > 0 ? toolbarY - secondaryGap - secHeight : nil
        case .above:
            toolbarY = selection.maxY + gap
            secondaryY = secHeight > 0 ? toolbarY + toolbarSize.height + secondaryGap : nil
        case .insideBottom:
            toolbarY = min(
                max(bounds.minY + margin, selection.minY + 12),
                max(bounds.minY + margin, bounds.maxY - toolbarSize.height - margin)
            )
            secondaryY = secHeight > 0
                ? min(toolbarY + toolbarSize.height + secondaryGap, bounds.maxY - secHeight - margin)
                : nil
        }

        let toolbarFrame = CGRect(x: clampedToolbarX, y: toolbarY,
                                  width: toolbarSize.width, height: toolbarSize.height)
        let secondaryFrame: CGRect? = if let secondarySize, let secondaryY {
            CGRect(
                x: clampX(centeredAt: toolbarFrame.midX, width: secondarySize.width,
                          in: bounds, margin: margin),
                y: secondaryY,
                width: secondarySize.width,
                height: secondarySize.height
            )
        } else {
            nil
        }

        return Result(placement: placement, toolbarFrame: toolbarFrame, secondaryFrame: secondaryFrame)
    }

    static func placeSizeBadge(selection: CGRect,
                               in bounds: CGRect,
                               badgeSize: CGSize,
                               margin: CGFloat = 8,
                               gap: CGFloat = 8) -> CGRect {
        let outsideY = selection.maxY + gap
        let fitsAbove = outsideY + badgeSize.height <= bounds.maxY - margin
        let y = fitsAbove
            ? outsideY
            : max(bounds.minY + margin, min(selection.maxY - badgeSize.height - gap, bounds.maxY - badgeSize.height - margin))
        let desiredX = fitsAbove ? selection.minX : selection.minX + gap
        let x = min(max(desiredX, bounds.minX + margin),
                    max(bounds.minX + margin, bounds.maxX - badgeSize.width - margin))
        return CGRect(x: x, y: y, width: badgeSize.width, height: badgeSize.height)
    }

    private static func clampX(centeredAt centerX: CGFloat, width: CGFloat,
                               in bounds: CGRect, margin: CGFloat) -> CGFloat {
        let minX = bounds.minX + margin
        let maxX = max(minX, bounds.maxX - width - margin)
        return min(max(centerX - width / 2, minX), maxX)
    }
}

@MainActor
final class CanvasView: NSView {
    weak var coordinator: OverlayWindowController?
    var displayFrame = CGRect.zero {
        didSet { if displayFrame != oldValue { topSafeInset = nil } }
    }
    var image: CGImage? {
        didSet {
            guard image !== oldValue else { return }
            mosaicCache.removeAll()
            loupeView.clear()
            if image == nil {
                loupeView.isHidden = true
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = image
            CATransaction.commit()
        }
    }

    /// Everything the overlay paints lives in Core Animation layers so dragging a
    /// selection only updates vector paths and never re-rasterises the Retina frame.
    private let stage = LayerStageView()
    private let imageLayer = CALayer()
    private let dimLayer = CAShapeLayer()
    private let annotationLayer = CALayer()
    private let selectionChromeLayer = CALayer()
    private let outlineLayer = CAShapeLayer()
    private let cornerLayer = CAShapeLayer()
    private let activeHandleLayer = CAShapeLayer()

    /// Smoothly interpolated viewfinder lock for the window under the pointer.
    private let hoverContainerLayer = CALayer()
    private var hoverCornerLayers: [CAShapeLayer] = []
    private var lastHoveredRect = CGRect.null
    private var lastPulseID = 0

    private var hoverTracking: NSTrackingArea?
    private var hoveredHandle: ResizeHandle?
    private var lastCursorInvalidationKey = ""
    private var mosaicCache: [RectKey: CGImage] = [:]

    private var appliedTool: OverlayWindowController.Tool?
    private var appliedColor = -1
    private var appliedWidth = -1
    private var appliedWarningPending = false
    private var appliedCanUndo: Bool?
    private var toolbarSize: CGSize?
    private var drawerSize: CGSize?
    private var topSafeInset: CGFloat?
    private var hintLayoutKey = ""
    private var badgeLayoutKey = ""
    private var warningLayoutKey = ""

    // MARK: - Chrome views

    private let toolbarSurface = CaptureSurfaceView(cornerRadius: 12, withinWindowBlending: true)
    private let toolbarStack = NSStackView()
    private var toolButtons: [OverlayWindowController.Tool: CaptureActionButton] = [:]
    private var undoButton: CaptureActionButton!
    private var scrollButton: CaptureActionButton!
    private var saveButton: CaptureActionButton!
    private var ocrButton: CaptureActionButton!
    private var copyButton: CaptureActionButton!

    private let drawerSurface = CaptureSurfaceView(cornerRadius: 10, withinWindowBlending: true)
    private var colorButtons: [ColorSwatchButton] = []
    private var widthButtons: [CaptureActionButton] = []

    private let warningSurface = CaptureSurfaceView(
        cornerRadius: 9,
        withinWindowBlending: true,
        fillColor: CapturePalette.charcoalDeep,
        borderColor: CapturePalette.amber.withAlphaComponent(0.75)
    )
    private let warningLabel = NSTextField(labelWithString: "")

    private let sizeBadgeSurface = CaptureSurfaceView(cornerRadius: 6, withinWindowBlending: true)
    private let sizeBadgeLabel = NSTextField(labelWithString: "")

    private let hintSurface = CaptureSurfaceView(cornerRadius: 11, withinWindowBlending: true)
    private let hintLabel = NSTextField(labelWithString: "拖动框选 · Esc 取消")

    let loupeView = SelectionLoupeView()

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        buildStage()
        buildToolbar()
        buildDrawer()
        buildWarningStrip()
        buildSizeBadge()
        buildPreSelectionHint()
        buildLoupe()
        updateAccessibilityLabel(imageKey: .imageDefault, textKey: .textDefault)
    }

    required init?(coder: NSCoder) { nil }

    private func updateAccessibilityLabel(imageKey: ActionKey, textKey: ActionKey) {
        func spoken(_ key: ActionKey) -> String { key.displayString.replacingOccurrences(of: "↩", with: "回车") }
        setAccessibilityLabel("截图选区。拖动框选，或单击选取整个窗口，箭头键微调，R 矩形，M 马赛克，⌘S 保存，\(spoken(imageKey))复制图片，\(spoken(textKey))识别文字，Escape 取消。")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncContentsScale()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncContentsScale()
    }

    private func syncContentsScale() {
        let scale = window?.backingScaleFactor
            ?? NSScreen.screens.first(where: { $0.frame == displayFrame })?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        layer?.contentsScale = scale
        for surface in [toolbarSurface, drawerSurface, warningSurface, sizeBadgeSurface, hintSurface] {
            surface.syncScale(scale)
        }
        loupeView.syncScale(scale)
        for sublayer in [stage.layer, imageLayer, dimLayer, annotationLayer, selectionChromeLayer,
                         outlineLayer, cornerLayer, activeHandleLayer, hoverContainerLayer] as [CALayer?] {
            sublayer?.contentsScale = scale
        }
        hoverCornerLayers.forEach { $0.contentsScale = scale }
        annotationLayer.sublayers?.forEach { $0.contentsScale = scale }
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    private func buildStage() {
        let root = CALayer()
        root.actions = ["sublayers": NSNull()]
        stage.layer = root
        stage.wantsLayer = true
        stage.frame = bounds
        stage.autoresizingMask = [.width, .height]

        imageLayer.contentsGravity = .resize
        imageLayer.minificationFilter = .trilinear

        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = CapturePalette.scrim.cgColor

        annotationLayer.masksToBounds = true

        outlineLayer.fillColor = nil
        outlineLayer.strokeColor = CapturePalette.parchmentBright.withAlphaComponent(0.92).cgColor
        outlineLayer.lineWidth = 1.5

        cornerLayer.fillColor = nil
        cornerLayer.strokeColor = CapturePalette.parchmentBright.cgColor
        cornerLayer.lineWidth = 2.5
        cornerLayer.lineCap = .square
        cornerLayer.lineJoin = .miter
        cornerLayer.shadowColor = NSColor.black.cgColor
        cornerLayer.shadowOpacity = 0.50
        cornerLayer.shadowRadius = 1.5
        cornerLayer.shadowOffset = .zero

        activeHandleLayer.fillColor = CapturePalette.terracotta.cgColor
        activeHandleLayer.strokeColor = CapturePalette.parchmentBright.cgColor
        activeHandleLayer.lineWidth = 1.5
        activeHandleLayer.isHidden = true

        selectionChromeLayer.actions = Self.noAnimations
        selectionChromeLayer.addSublayer(outlineLayer)
        selectionChromeLayer.addSublayer(cornerLayer)
        selectionChromeLayer.addSublayer(activeHandleLayer)

        hoverContainerLayer.backgroundColor = CapturePalette.terracotta.withAlphaComponent(0.06).cgColor
        hoverContainerLayer.borderColor = CapturePalette.parchmentBright.withAlphaComponent(0.78).cgColor
        hoverContainerLayer.borderWidth = 1.5
        hoverContainerLayer.cornerRadius = 6
        hoverContainerLayer.isHidden = true
        hoverContainerLayer.actions = Self.noAnimations
        hoverCornerLayers = (0..<4).map { index in
            let corner = CAShapeLayer()
            corner.fillColor = nil
            corner.strokeColor = CapturePalette.terracotta.cgColor
            corner.lineWidth = 2.5
            corner.lineCap = .square
            corner.lineJoin = .miter
            corner.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
            corner.path = Self.singleCornerPath(cornerIndex: index, arm: 11)
            corner.actions = Self.noAnimations
            hoverContainerLayer.addSublayer(corner)
            return corner
        }

        for sublayer in [imageLayer, dimLayer, annotationLayer, selectionChromeLayer, hoverContainerLayer] as [CALayer] {
            sublayer.actions = Self.noAnimations
            root.addSublayer(sublayer)
        }
        outlineLayer.actions = Self.noAnimations
        cornerLayer.actions = Self.noAnimations
        activeHandleLayer.actions = Self.noAnimations
        addSubview(stage)
    }

    private func buildToolbar() {
        toolbarStack.orientation = .horizontal
        toolbarStack.alignment = .centerY
        toolbarStack.spacing = 4
        toolbarStack.edgeInsets = NSEdgeInsets(top: 5, left: 7, bottom: 5, right: 7)
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false

        let selectBtn = CaptureActionButton(title: "选区", symbolName: "cursorarrow",
                                            role: .active, target: self, action: #selector(selectTool))
        selectBtn.toolTip = "选区 (V) · 移动选区或拖动边角调整"
        selectBtn.setAccessibilityLabel("选区")

        let rectBtn = CaptureActionButton(title: "矩形", symbolName: "rectangle",
                                          target: self, action: #selector(rectangleTool))
        rectBtn.toolTip = "矩形标注 (R)"
        rectBtn.setAccessibilityLabel("矩形标注")

        let mosaicBtn = CaptureActionButton(title: "马赛克", symbolName: "squareshape.split.3x3",
                                            target: self, action: #selector(mosaicTool))
        mosaicBtn.toolTip = "马赛克打码 (M) · 16×16 不可逆栅格化"
        mosaicBtn.setAccessibilityLabel("马赛克")

        undoButton = CaptureActionButton(title: "撤销", symbolName: "arrow.uturn.backward",
                                         target: self, action: #selector(undoAnnotation))
        undoButton.toolTip = "撤销标注或恢复误清选区 (⌘Z)"
        undoButton.setAccessibilityLabel("撤销")

        scrollButton = CaptureActionButton(title: "长截", symbolName: "scroll",
                                           target: self, action: #selector(scrollCapture))
        scrollButton.toolTip = "滚动长截图 (L)"
        scrollButton.setAccessibilityLabel("滚动长截图")

        saveButton = CaptureActionButton(title: "保存", symbolName: "square.and.arrow.down",
                                         target: self, action: #selector(saveImage))
        saveButton.toolTip = "另存为 PNG (⌘S)"
        saveButton.setAccessibilityLabel("保存图片")

        ocrButton = CaptureActionButton(title: "取字", symbolName: "text.viewfinder",
                                        target: self, action: #selector(copyText))
        ocrButton.toolTip = "识别并复制文字"
        ocrButton.setAccessibilityLabel("识别并复制文字")

        copyButton = CaptureActionButton(title: "复制", symbolName: "doc.on.doc",
                                         role: .primary, target: self, action: #selector(copyImage))
        copyButton.toolTip = "复制选区图片"
        copyButton.setAccessibilityLabel("复制选区图片")

        toolButtons = [.selection: selectBtn, .rectangle: rectBtn, .mosaic: mosaicBtn]

        let divider = CaptureHairlineDivider(height: 16)
        for view in [selectBtn, rectBtn, mosaicBtn, undoButton!, divider,
                     scrollButton!, saveButton!, ocrButton!, copyButton!] as [NSView] {
            toolbarStack.addArrangedSubview(view)
        }
        toolbarStack.setCustomSpacing(7, after: undoButton)
        toolbarStack.setCustomSpacing(7, after: divider)

        toolbarSurface.contentContainer.addSubview(toolbarStack)
        NSLayoutConstraint.activate([
            toolbarStack.topAnchor.constraint(equalTo: toolbarSurface.contentContainer.topAnchor),
            toolbarStack.leadingAnchor.constraint(equalTo: toolbarSurface.contentContainer.leadingAnchor),
            toolbarStack.trailingAnchor.constraint(equalTo: toolbarSurface.contentContainer.trailingAnchor),
            toolbarStack.bottomAnchor.constraint(equalTo: toolbarSurface.contentContainer.bottomAnchor)
        ])
        addSubview(toolbarSurface)
        toolbarSurface.isHidden = true
    }

    private func buildDrawer() {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false

        for index in 0..<OverlayWindowController.colors.count {
            let color = OverlayWindowController.colors[index]
            let name = OverlayWindowController.colorNames[index]
            let button = ColorSwatchButton(color: color, tag: index,
                                           target: self, action: #selector(pickColor(_:)))
            button.toolTip = "\(index + 1) · \(name)"
            button.setAccessibilityLabel("\(index + 1) \(name)")
            colorButtons.append(button)
            stack.addArrangedSubview(button)
        }

        let divider = CaptureHairlineDivider(height: 14)
        stack.addArrangedSubview(divider)
        if let lastColor = colorButtons.last {
            stack.setCustomSpacing(8, after: lastColor)
        }
        stack.setCustomSpacing(8, after: divider)

        for index in 0..<OverlayWindowController.widths.count {
            let label = OverlayWindowController.widthNames[index]
            let width = Int(OverlayWindowController.widths[index])
            let button = CaptureActionButton(title: label, fontSize: 11,
                                             horizontalPadding: 8, verticalPadding: 3,
                                             target: self, action: #selector(pickWidth(_:)))
            button.tag = index
            button.toolTip = "[ / ] · 线宽 \(width) pt"
            button.setAccessibilityLabel("线宽 \(label) \(width) pt")
            widthButtons.append(button)
            stack.addArrangedSubview(button)
        }

        drawerSurface.contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: drawerSurface.contentContainer.topAnchor),
            stack.leadingAnchor.constraint(equalTo: drawerSurface.contentContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: drawerSurface.contentContainer.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: drawerSurface.contentContainer.bottomAnchor)
        ])
        addSubview(drawerSurface)
        drawerSurface.isHidden = true
    }

    private func buildWarningStrip() {
        let icon = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        icon.contentTintColor = CapturePalette.amber
        icon.translatesAutoresizingMaskIntoConstraints = false

        warningLabel.font = CapturePalette.mono(11, weight: .medium)
        warningLabel.textColor = CapturePalette.parchmentBright
        warningLabel.lineBreakMode = .byTruncatingTail
        warningLabel.translatesAutoresizingMaskIntoConstraints = false

        let row = NSStackView(views: [icon, warningLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false

        warningSurface.contentContainer.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: warningSurface.contentContainer.topAnchor),
            row.leadingAnchor.constraint(equalTo: warningSurface.contentContainer.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: warningSurface.contentContainer.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: warningSurface.contentContainer.bottomAnchor)
        ])
        addSubview(warningSurface)
        warningSurface.isHidden = true
    }

    private func buildSizeBadge() {
        sizeBadgeLabel.font = CapturePalette.mono(12, weight: .medium)
        sizeBadgeLabel.textColor = CapturePalette.parchmentBright
        sizeBadgeLabel.alignment = .center
        sizeBadgeLabel.translatesAutoresizingMaskIntoConstraints = false

        sizeBadgeSurface.contentContainer.addSubview(sizeBadgeLabel)
        NSLayoutConstraint.activate([
            sizeBadgeLabel.topAnchor.constraint(equalTo: sizeBadgeSurface.contentContainer.topAnchor, constant: 3),
            sizeBadgeLabel.leadingAnchor.constraint(equalTo: sizeBadgeSurface.contentContainer.leadingAnchor, constant: 8),
            sizeBadgeLabel.trailingAnchor.constraint(equalTo: sizeBadgeSurface.contentContainer.trailingAnchor, constant: -8),
            sizeBadgeLabel.bottomAnchor.constraint(equalTo: sizeBadgeSurface.contentContainer.bottomAnchor, constant: -3)
        ])
        addSubview(sizeBadgeSurface)
        sizeBadgeSurface.isHidden = true
    }

    private func buildPreSelectionHint() {
        hintLabel.font = CapturePalette.mono(12, weight: .medium)
        hintLabel.textColor = CapturePalette.parchment
        hintLabel.alignment = .center
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        hintSurface.contentContainer.addSubview(hintLabel)
        NSLayoutConstraint.activate([
            hintLabel.topAnchor.constraint(equalTo: hintSurface.contentContainer.topAnchor, constant: 6),
            hintLabel.leadingAnchor.constraint(equalTo: hintSurface.contentContainer.leadingAnchor, constant: 13),
            hintLabel.trailingAnchor.constraint(equalTo: hintSurface.contentContainer.trailingAnchor, constant: -13),
            hintLabel.bottomAnchor.constraint(equalTo: hintSurface.contentContainer.bottomAnchor, constant: -6)
        ])
        addSubview(hintSurface)
    }

    private func buildLoupe() {
        loupeView.isHidden = true
        addSubview(loupeView)
    }

    private static let noAnimations: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "path": NSNull(),
        "contents": NSNull(), "hidden": NSNull(), "sublayers": NSNull(), "opacity": NSNull(),
        "strokeColor": NSNull(), "lineWidth": NSNull(), "backgroundColor": NSNull(), "fillColor": NSNull(),
        "transform": NSNull()
    ]

    override func layout() {
        super.layout()
        updateLayers()
    }

    // MARK: - Dynamic cursors & anchor hover

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
        guard let coordinator else { return }
        let selected = local(coordinator.selection)
        if !selected.isNull {
            let interiorCursor: NSCursor = coordinator.tool == .selection ? .openHand : .crosshair
            addCursorRect(selected, cursor: interiorCursor)
            for handle in ResizeHandle.allCases {
                let p = handle.point(in: selected)
                addCursorRect(CGRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20),
                              cursor: CaptureCursors.cursor(for: handle))
            }
        }
        for chrome in [toolbarSurface, drawerSurface, warningSurface] where !chrome.isHidden {
            addCursorRect(chrome.frame, cursor: .arrow)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        coordinator?.hover(at: global(event))
        updateHoveredHandle(at: localPoint)
        applyDynamicCursor(at: localPoint)
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredHandle != nil {
            hoveredHandle = nil
            updateActiveHandleLayer()
        }
    }

    private func pointerOverChrome(_ point: CGPoint) -> Bool {
        for chrome in [toolbarSurface, drawerSurface, warningSurface] where !chrome.isHidden {
            if chrome.frame.contains(point) { return true }
        }
        return false
    }

    private func handleHit(at localPoint: CGPoint, in selected: CGRect) -> ResizeHandle? {
        guard !selected.isNull, !pointerOverChrome(localPoint) else { return nil }
        return ResizeHandle.allCases.first { handle in
            let p = handle.point(in: selected)
            return abs(p.x - localPoint.x) <= 10 && abs(p.y - localPoint.y) <= 10
        }
    }

    private func updateHoveredHandle(at localPoint: CGPoint) {
        guard let coordinator, !coordinator.isDragging else {
            if hoveredHandle != nil {
                hoveredHandle = nil
                updateActiveHandleLayer()
            }
            return
        }
        let selected = local(coordinator.selection)
        let next = handleHit(at: localPoint, in: selected)
        if next != hoveredHandle {
            hoveredHandle = next
            updateActiveHandleLayer()
        }
    }

    private func applyDynamicCursor(at localPoint: CGPoint) {
        guard let coordinator else {
            NSCursor.crosshair.set()
            return
        }
        if coordinator.isMovingSelection {
            NSCursor.closedHand.set()
            return
        }
        if let active = coordinator.activeResizeHandle {
            CaptureCursors.cursor(for: active).set()
            return
        }
        if pointerOverChrome(localPoint) {
            NSCursor.arrow.set()
            return
        }
        let selected = local(coordinator.selection)
        if let handle = handleHit(at: localPoint, in: selected) {
            CaptureCursors.cursor(for: handle).set()
            return
        }
        if !selected.isNull, selected.contains(localPoint), coordinator.tool == .selection {
            NSCursor.openHand.set()
            return
        }
        NSCursor.crosshair.set()
    }

    // MARK: - Refresh & Layout

    func refresh() {
        updateLayers()
        guard let coordinator else { return }

        if appliedTool != coordinator.tool {
            appliedTool = coordinator.tool
            for (kind, button) in toolButtons {
                button.role = coordinator.tool == kind ? .active : .regular
                button.setAccessibilityValue(coordinator.tool == kind ? "已选中" : nil)
            }
        }
        if appliedCanUndo != coordinator.canUndo {
            appliedCanUndo = coordinator.canUndo
            undoButton.isEnabled = coordinator.canUndo
        }
        if appliedWarningPending != coordinator.scrollCaptureWarningPending {
            appliedWarningPending = coordinator.scrollCaptureWarningPending
            scrollButton.role = coordinator.scrollCaptureWarningPending ? .warning : .regular
        }
        ocrButton.toolTip = "识别并复制文字 (\(coordinator.textKey.displayString))"
        copyButton.toolTip = "复制选区图片 (\(coordinator.imageKey.displayString))"
        updateAccessibilityLabel(imageKey: coordinator.imageKey, textKey: coordinator.textKey)
        applyStyleSelection(color: coordinator.colorIndex, width: coordinator.widthIndex)

        let selected = local(coordinator.selection)
        let shouldHideToolbar = selected.isNull || !bounds.contains(selected.center) || coordinator.isDragging
        let showWarning = !shouldHideToolbar && coordinator.scrollCaptureWarningPending
        let showDrawer = !shouldHideToolbar && !showWarning && coordinator.tool == .rectangle

        updateSizeBadge(selected: selected, coordinator: coordinator)
        updatePreSelectionHint(selected: selected, coordinator: coordinator)
        updateDockChrome(selected: selected,
                         shouldHideToolbar: shouldHideToolbar,
                         showDrawer: showDrawer,
                         showWarning: showWarning,
                         coordinator: coordinator)
        refreshLoupe()

        let cursorKey = "\(selected)|\(coordinator.tool)|\(toolbarSurface.isHidden)|\(drawerSurface.isHidden)|\(warningSurface.isHidden)"
        if cursorKey != lastCursorInvalidationKey {
            lastCursorInvalidationKey = cursorKey
            window?.invalidateCursorRects(for: self)
        }
    }

    func refreshLoupe() {
        guard let coordinator,
              coordinator.showsSelectionLoupe,
              let pointer = coordinator.pointerLocation,
              coordinator.loupeDisplayFrame(for: pointer) == displayFrame,
              let image else {
            loupeView.isHidden = true
            return
        }
        let localPoint = CGPoint(
            x: min(max(pointer.x - displayFrame.minX, 0), bounds.width),
            y: min(max(pointer.y - displayFrame.minY, 0), bounds.height)
        )
        let avoiding = sizeBadgeSurface.isHidden ? nil : sizeBadgeSurface.frame
        let placed = SelectionLoupeLayout.place(
            pointer: localPoint,
            in: bounds,
            loupeSize: SelectionLoupeView.loupeSize,
            avoiding: avoiding
        )
        loupeView.frame = placed.frame
        loupeView.update(image: image, localPointer: localPoint, displaySize: displayFrame.size)
        loupeView.isHidden = false
    }

    private func updateSizeBadge(selected: CGRect, coordinator: OverlayWindowController) {
        let shouldShow = !selected.isNull && bounds.intersects(selected)
        sizeBadgeSurface.isHidden = !shouldShow
        guard shouldShow else { return }

        let text = coordinator.sizeBadgeText(for: displayFrame)
        let key = "\(text)|\(selected)|\(bounds.size)"
        guard key != badgeLayoutKey else { return }
        badgeLayoutKey = key

        sizeBadgeLabel.stringValue = text
        sizeBadgeSurface.layoutSubtreeIfNeeded()
        let size = sizeBadgeSurface.fittingSize
        let badgeSize = CGSize(width: ceil(size.width), height: max(22, ceil(size.height)))
        sizeBadgeSurface.frame = OverlayToolbarLayout.placeSizeBadge(
            selection: selected, in: bounds, badgeSize: badgeSize
        )
    }

    private func updatePreSelectionHint(selected: CGRect, coordinator: OverlayWindowController) {
        let shouldShow = selected.isNull
        hintSurface.isHidden = !shouldShow
        guard shouldShow else { return }

        let text = coordinator.preSelectionHintText
        let key = "\(text)|\(bounds.size)|\(displayFrame)"
        guard key != hintLayoutKey else { return }
        hintLayoutKey = key

        hintLabel.stringValue = text
        hintSurface.layoutSubtreeIfNeeded()
        let pillSize = hintSurface.fittingSize
        let pillWidth = min(max(ceil(pillSize.width), 140), max(140, bounds.width - 24))
        let pillHeight = max(28, ceil(pillSize.height))
        let topInset = topSafeInset ?? {
            let inset = NSScreen.screens.first(where: { $0.frame == displayFrame })?.safeAreaInsets.top ?? 0
            topSafeInset = inset
            return inset
        }()
        let topMargin = max(20, topInset + 8)
        hintSurface.frame = CGRect(
            x: (bounds.width - pillWidth) / 2,
            y: bounds.height - pillHeight - topMargin,
            width: pillWidth,
            height: pillHeight
        )
    }

    private func updateDockChrome(selected: CGRect,
                                  shouldHideToolbar: Bool,
                                  showDrawer: Bool,
                                  showWarning: Bool,
                                  coordinator: OverlayWindowController) {
        let wasToolbarHidden = toolbarSurface.isHidden
        let wasDrawerHidden = drawerSurface.isHidden
        let wasWarningHidden = warningSurface.isHidden

        toolbarSurface.isHidden = shouldHideToolbar
        drawerSurface.isHidden = !showDrawer
        warningSurface.isHidden = !showWarning

        guard !shouldHideToolbar else { return }

        let mainSize = toolbarSize ?? {
            toolbarSurface.layoutSubtreeIfNeeded()
            let measured = toolbarSurface.fittingSize
            let rounded = CGSize(width: ceil(measured.width), height: ceil(measured.height))
            toolbarSize = rounded
            return rounded
        }()

        var secondarySize: CGSize?
        if showWarning, let text = coordinator.scrollCaptureWarningText {
            if warningLayoutKey != text {
                warningLayoutKey = text
                warningLabel.stringValue = text
            }
            warningSurface.layoutSubtreeIfNeeded()
            let measured = warningSurface.fittingSize
            secondarySize = CGSize(width: min(ceil(measured.width), max(200, bounds.width - 16)),
                                   height: ceil(measured.height))
        } else if showDrawer {
            secondarySize = drawerSize ?? {
                drawerSurface.layoutSubtreeIfNeeded()
                let measured = drawerSurface.fittingSize
                let rounded = CGSize(width: ceil(measured.width), height: ceil(measured.height))
                drawerSize = rounded
                return rounded
            }()
        }

        let placed = OverlayToolbarLayout.place(
            selection: selected,
            in: bounds,
            toolbarSize: mainSize,
            secondarySize: secondarySize
        )
        toolbarSurface.fillColor = placed.placement == .insideBottom
            ? CapturePalette.charcoalSoft : CapturePalette.charcoal
        toolbarSurface.frame = placed.toolbarFrame

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wasToolbarHidden && !reduceMotion {
            toolbarSurface.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                toolbarSurface.animator().alphaValue = 1
            }
        } else {
            toolbarSurface.alphaValue = 1
        }

        if showDrawer, let targetFrame = placed.secondaryFrame {
            drawerSurface.fillColor = placed.placement == .insideBottom
                ? CapturePalette.charcoalSoft : CapturePalette.charcoal
            animateSecondarySurface(drawerSurface,
                                    to: targetFrame,
                                    wasHidden: wasDrawerHidden,
                                    slideFromDeltaY: placed.placement == .below ? 6 : -6,
                                    reduceMotion: reduceMotion)
        }

        if showWarning, let targetFrame = placed.secondaryFrame {
            animateSecondarySurface(warningSurface,
                                    to: targetFrame,
                                    wasHidden: wasWarningHidden,
                                    slideFromDeltaY: placed.placement == .below ? 6 : -6,
                                    reduceMotion: reduceMotion)
        }
    }

    private func animateSecondarySurface(_ view: NSView,
                                         to targetFrame: CGRect,
                                         wasHidden: Bool,
                                         slideFromDeltaY: CGFloat,
                                         reduceMotion: Bool) {
        if wasHidden && !reduceMotion {
            var startFrame = targetFrame
            startFrame.origin.y += slideFromDeltaY
            view.frame = startFrame
            view.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                view.animator().frame = targetFrame
                view.animator().alphaValue = 1
            }
        } else {
            view.frame = targetFrame
            view.alphaValue = 1
        }
    }

    // MARK: - Layer tree

    private func updateLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        stage.frame = bounds
        imageLayer.frame = bounds
        dimLayer.frame = bounds
        selectionChromeLayer.frame = bounds
        outlineLayer.frame = bounds
        cornerLayer.frame = bounds
        activeHandleLayer.frame = bounds

        let selected = coordinator.map { local($0.selection) } ?? .null
        let hovered = selected.isNull ? (coordinator.map { local($0.hoverWindow) } ?? .null) : .null

        let mask = CGMutablePath()
        mask.addRect(bounds)
        if !selected.isNull { mask.addRect(selected) }
        if !hovered.isNull { mask.addRect(hovered) }
        dimLayer.path = mask
        dimLayer.isHidden = coordinator == nil

        updateHoverLayer(hovered)

        guard let coordinator, !selected.isNull else {
            annotationLayer.isHidden = true
            selectionChromeLayer.isHidden = true
            annotationLayer.sublayers = nil
            hoveredHandle = nil
            return
        }

        selectionChromeLayer.isHidden = false
        outlineLayer.path = CGPath(rect: selected.insetBy(dx: 0.5, dy: 0.5), transform: nil)
        cornerLayer.path = Self.viewfinderCornersPath(for: selected, arm: 11)
        updateActiveHandleLayer()

        if coordinator.windowClickPulseID != lastPulseID {
            lastPulseID = coordinator.windowClickPulseID
            playSelectionConfirmPulse(around: selected)
        }

        annotationLayer.isHidden = false
        annotationLayer.frame = selected
        // Mirror AnnotationRenderer's redaction invariant: mosaics always sit
        // beneath rectangle strokes so live preview matches final output.
        let allAnnotations = coordinator.visibleAnnotations
        let ordered = allAnnotations.filter { $0.kind == .mosaic }
            + allAnnotations.filter { $0.kind == .rectangle }
        var layers = annotationLayer.sublayers ?? []
        let scale = layer?.contentsScale ?? 2
        for (index, annotation) in ordered.enumerated() {
            let rect = local(annotation.rect).offsetBy(dx: -selected.minX, dy: -selected.minY)
            switch annotation.kind {
            case .rectangle:
                let shape: CAShapeLayer
                if index < layers.count, let existing = layers[index] as? CAShapeLayer {
                    shape = existing
                } else {
                    shape = CAShapeLayer()
                    shape.actions = Self.noAnimations
                    shape.fillColor = nil
                    shape.contentsScale = scale
                    replace(&layers, at: index, with: shape)
                }
                shape.frame = annotationLayer.bounds
                shape.path = CGPath(rect: rect.insetBy(dx: annotation.lineWidth / 2, dy: annotation.lineWidth / 2),
                                    transform: nil)
                shape.strokeColor = annotation.color.cgColor
                shape.lineWidth = annotation.lineWidth
            case .mosaic:
                let tile: CALayer
                if index < layers.count, !(layers[index] is CAShapeLayer) {
                    tile = layers[index]
                } else {
                    tile = CALayer()
                    tile.actions = Self.noAnimations
                    tile.magnificationFilter = .nearest
                    tile.contentsGravity = .resize
                    tile.contentsScale = scale
                    replace(&layers, at: index, with: tile)
                }
                let visible = annotation.rect.intersection(displayFrame)
                if let mosaic = mosaicPreview(for: annotation.rect), !visible.isNull {
                    tile.contents = mosaic
                    tile.backgroundColor = nil
                    tile.frame = local(visible).offsetBy(dx: -selected.minX, dy: -selected.minY)
                } else {
                    tile.contents = nil
                    tile.backgroundColor = NSColor.black.cgColor
                    tile.frame = rect
                }
            }
        }
        if layers.count > ordered.count { layers.removeSubrange(ordered.count...) }
        if annotationLayer.sublayers?.count != layers.count
            || zip(annotationLayer.sublayers ?? [], layers).contains(where: { $0 !== $1 }) {
            annotationLayer.sublayers = layers
        }
        if mosaicCache.count > ordered.count + 8 {
            let live = Set(ordered.map { RectKey($0.rect) })
            mosaicCache = mosaicCache.filter { live.contains($0.key) }
        }
    }

    /// 120 ms ease-out smooth lock onto hovered window targets (respecting Reduce Motion).
    private func updateHoverLayer(_ hovered: CGRect) {
        if hovered.isNull {
            hoverContainerLayer.isHidden = true
            lastHoveredRect = .null
            return
        }
        let targetFrame = hovered.insetBy(dx: 0.5, dy: 0.5)
        let wasHidden = hoverContainerLayer.isHidden || lastHoveredRect.isNull
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let shouldAnimateMove = !wasHidden && !reduceMotion && targetFrame != lastHoveredRect
        lastHoveredRect = targetFrame

        if shouldAnimateMove {
            CATransaction.begin()
            CATransaction.setDisableActions(false)
            CATransaction.setAnimationDuration(0.12)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            hoverContainerLayer.isHidden = false
            hoverContainerLayer.opacity = 1
            hoverContainerLayer.frame = targetFrame
            layoutHoverCorners(in: targetFrame.size)
            CATransaction.commit()
        } else {
            hoverContainerLayer.frame = targetFrame
            layoutHoverCorners(in: targetFrame.size)
            hoverContainerLayer.isHidden = false
            if wasHidden && !reduceMotion {
                hoverContainerLayer.opacity = 0
                CATransaction.begin()
                CATransaction.setDisableActions(false)
                CATransaction.setAnimationDuration(0.10)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
                hoverContainerLayer.opacity = 1
                CATransaction.commit()
            } else {
                hoverContainerLayer.opacity = 1
            }
        }
    }

    private func layoutHoverCorners(in size: CGSize) {
        let positions = [
            CGPoint(x: 7, y: size.height - 7),          // topLeft
            CGPoint(x: size.width - 7, y: size.height - 7), // topRight
            CGPoint(x: 7, y: 7),                        // bottomLeft
            CGPoint(x: size.width - 7, y: 7)            // bottomRight
        ]
        for (layer, pos) in zip(hoverCornerLayers, positions) {
            layer.position = pos
        }
    }

    private func updateActiveHandleLayer() {
        guard let coordinator else {
            activeHandleLayer.isHidden = true
            return
        }
        let selected = local(coordinator.selection)
        let handle = coordinator.activeResizeHandle ?? hoveredHandle
        guard !selected.isNull, let handle else {
            activeHandleLayer.isHidden = true
            return
        }
        let point = handle.point(in: selected)
        let dotRect = CGRect(x: point.x - 4.5, y: point.y - 4.5, width: 9, height: 9)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        activeHandleLayer.path = CGPath(ellipseIn: dotRect, transform: nil)
        activeHandleLayer.isHidden = false
        CATransaction.commit()
    }

    private func playSelectionConfirmPulse(around selected: CGRect) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              selected.width >= 20, selected.height >= 20 else { return }
        let cx = selected.midX
        let cy = selected.midY
        var expanded = CATransform3DIdentity
        expanded = CATransform3DTranslate(expanded, cx, cy, 0)
        expanded = CATransform3DScale(expanded, 1.008, 1.008, 1)
        expanded = CATransform3DTranslate(expanded, -cx, -cy, 0)

        let pulse = CABasicAnimation(keyPath: "transform")
        pulse.fromValue = NSValue(caTransform3D: expanded)
        pulse.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        pulse.duration = 0.09
        pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
        selectionChromeLayer.add(pulse, forKey: "windowClickPulse")
    }

    private static func viewfinderCornersPath(for rect: CGRect, arm: CGFloat) -> CGPath {
        let len = min(arm, max(4, min(rect.width, rect.height) * 0.42))
        let r = rect.insetBy(dx: -0.5, dy: -0.5)
        let path = CGMutablePath()
        // Top-left
        path.move(to: CGPoint(x: r.minX, y: r.maxY - len))
        path.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        path.addLine(to: CGPoint(x: r.minX + len, y: r.maxY))
        // Top-right
        path.move(to: CGPoint(x: r.maxX - len, y: r.maxY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.maxY - len))
        // Bottom-left
        path.move(to: CGPoint(x: r.minX, y: r.minY + len))
        path.addLine(to: CGPoint(x: r.minX, y: r.minY))
        path.addLine(to: CGPoint(x: r.minX + len, y: r.minY))
        // Bottom-right
        path.move(to: CGPoint(x: r.maxX - len, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX, y: r.minY + len))
        return path
    }

    private static func singleCornerPath(cornerIndex: Int, arm: CGFloat) -> CGPath {
        let path = CGMutablePath()
        switch cornerIndex {
        case 0: // top-left inside 14x14 box
            path.move(to: CGPoint(x: 1, y: 13 - arm))
            path.addLine(to: CGPoint(x: 1, y: 13))
            path.addLine(to: CGPoint(x: 1 + arm, y: 13))
        case 1: // top-right
            path.move(to: CGPoint(x: 13 - arm, y: 13))
            path.addLine(to: CGPoint(x: 13, y: 13))
            path.addLine(to: CGPoint(x: 13, y: 13 - arm))
        case 2: // bottom-left
            path.move(to: CGPoint(x: 1, y: 1 + arm))
            path.addLine(to: CGPoint(x: 1, y: 1))
            path.addLine(to: CGPoint(x: 1 + arm, y: 1))
        default: // bottom-right
            path.move(to: CGPoint(x: 13 - arm, y: 1))
            path.addLine(to: CGPoint(x: 13, y: 1))
            path.addLine(to: CGPoint(x: 13, y: 1 + arm))
        }
        return path
    }

    private func replace(_ layers: inout [CALayer], at index: Int, with layer: CALayer) {
        if index < layers.count { layers[index] = layer } else { layers.append(layer) }
    }

    private func mosaicPreview(for rect: CGRect) -> CGImage? {
        let key = RectKey(rect)
        if let cached = mosaicCache[key] { return cached }
        guard let image,
              let crop = image.cropping(to: SelectionGeometry.pixels(
                for: rect, screen: displayFrame, width: image.width, height: image.height)),
              let small = CGContext(data: nil, width: max(1, crop.width / 16),
                                    height: max(1, crop.height / 16), bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        small.interpolationQuality = .low
        small.draw(crop, in: CGRect(x: 0, y: 0, width: small.width, height: small.height))
        guard let mosaic = small.makeImage() else { return nil }
        mosaicCache[key] = mosaic
        return mosaic
    }

    private func local(_ rect: CGRect) -> CGRect {
        rect.isNull ? .null : rect.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY)
    }

    private func global(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x + displayFrame.minX, y: point.y + displayFrame.minY)
    }

    // MARK: - Pointer & Keyboard Events

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let localPoint = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, coordinator?.selection.contains(global(event)) == true {
            coordinator?.confirm(textOnly: false)
        } else {
            coordinator?.begin(at: global(event))
            applyDynamicCursor(at: localPoint)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        coordinator?.drag(to: global(event))
        applyDynamicCursor(at: localPoint)
    }

    override func mouseUp(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        coordinator?.end(at: global(event))
        updateHoveredHandle(at: localPoint)
        applyDynamicCursor(at: localPoint)
    }

    override func keyDown(with event: NSEvent) {
        guard let coordinator else { return }
        let command = event.modifierFlags.contains(.command)

        if event.keyCode == 53 {
            coordinator.cancel()
            return
        }

        switch event.keyCode {
        case 123: coordinator.nudge(dx: -1, dy: 0, fast: event.modifierFlags.contains(.shift)); return
        case 124: coordinator.nudge(dx: 1, dy: 0, fast: event.modifierFlags.contains(.shift)); return
        case 125: coordinator.nudge(dx: 0, dy: -1, fast: event.modifierFlags.contains(.shift)); return
        case 126: coordinator.nudge(dx: 0, dy: 1, fast: event.modifierFlags.contains(.shift)); return
        default: break
        }

        if event.keyCode == 1, event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command {
            coordinator.save()
            return
        }
        if coordinator.textKey.matches(event) || ([36, 76].contains(event.keyCode) && event.modifierFlags.contains(.shift)) {
            coordinator.confirm(textOnly: true)
            coordinator.refresh()
            return
        }
        if coordinator.imageKey.matches(event) {
            coordinator.confirm(textOnly: false)
            coordinator.refresh()
            return
        }
        if coordinator.matchesRestoreKey(event) {
            coordinator.handleLastSelectionKey()
            return
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c" where command: coordinator.confirm(textOnly: true)
        case "z" where command: coordinator.undo()
        case "r" where !command: coordinator.tool = .rectangle
        case "m" where !command: coordinator.tool = .mosaic
        case "v" where !command: coordinator.tool = .selection
        case "l" where !command: coordinator.beginScrollCapture()
        case "1" where !command: coordinator.colorIndex = 0; coordinator.tool = .rectangle
        case "2" where !command: coordinator.colorIndex = 1; coordinator.tool = .rectangle
        case "3" where !command: coordinator.colorIndex = 2; coordinator.tool = .rectangle
        case "4" where !command: coordinator.colorIndex = 3; coordinator.tool = .rectangle
        case "[" where !command:
            coordinator.widthIndex = max(0, coordinator.widthIndex - 1); coordinator.tool = .rectangle
        case "]" where !command:
            coordinator.widthIndex = min(OverlayWindowController.widths.count - 1, coordinator.widthIndex + 1)
            coordinator.tool = .rectangle
        default: super.keyDown(with: event)
        }
        coordinator.refresh()
    }

    // MARK: - Actions

    @objc private func selectTool() { coordinator?.tool = .selection; coordinator?.refresh() }
    @objc private func rectangleTool() { coordinator?.tool = .rectangle; coordinator?.refresh() }
    @objc private func mosaicTool() { coordinator?.tool = .mosaic; coordinator?.refresh() }

    @objc private func pickColor(_ sender: NSButton) {
        guard let coordinator else { return }
        coordinator.colorIndex = sender.tag
        coordinator.tool = .rectangle
        coordinator.refresh()
    }

    @objc private func pickWidth(_ sender: NSButton) {
        guard let coordinator else { return }
        coordinator.widthIndex = sender.tag
        coordinator.tool = .rectangle
        coordinator.refresh()
    }

    private func applyStyleSelection(color: Int, width: Int) {
        guard appliedColor != color || appliedWidth != width else { return }
        appliedColor = color
        appliedWidth = width
        for (index, button) in colorButtons.enumerated() {
            button.isSelectedSwatch = index == color
            button.setAccessibilityValue(index == color ? "已选中" : nil)
        }
        for (index, button) in widthButtons.enumerated() {
            button.role = index == width ? .active : .regular
            button.setAccessibilityValue(index == width ? "已选中" : nil)
        }
    }

    @objc private func undoAnnotation() { coordinator?.undo() }
    @objc private func scrollCapture() { coordinator?.beginScrollCapture() }
    @objc private func saveImage() { coordinator?.save() }
    @objc private func copyText() { coordinator?.confirm(textOnly: true) }
    @objc private func copyImage() { coordinator?.confirm(textOnly: false) }
}

/// Circular 18×18 swatch dot with crisp parchment active ring for the style drawer.
@MainActor
private final class ColorSwatchButton: NSButton {
    private let swatchColor: NSColor
    var isSelectedSwatch = false {
        didSet {
            guard isSelectedSwatch != oldValue else { return }
            needsDisplay = true
        }
    }

    init(color: NSColor, tag: Int, target: AnyObject?, action: Selector?) {
        self.swatchColor = color
        super.init(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        self.tag = tag
        self.target = target
        self.action = action
        title = ""
        isBordered = false
        focusRingType = .none
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        if isSelectedSwatch {
            let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 1.5, dy: 1.5))
            CapturePalette.parchmentBright.setStroke()
            ring.lineWidth = 1.5
            ring.stroke()
        }
        let dotRect = bounds.insetBy(dx: 5, dy: 5)
        let dot = NSBezierPath(ovalIn: dotRect)
        swatchColor.setFill()
        dot.fill()
        CapturePalette.parchment.withAlphaComponent(0.35).setStroke()
        dot.lineWidth = 0.75
        dot.stroke()
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

private struct RectKey: Hashable {
    let x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat
    init(_ rect: CGRect) { x = rect.minX; y = rect.minY; width = rect.width; height = rect.height }
}

/// Layer-hosting container for the overlay's own layers. It never takes
/// mouse events, so clicks and drags still reach the canvas underneath.
private final class LayerStageView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
