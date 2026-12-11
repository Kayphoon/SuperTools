import AppKit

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
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageLayer.contents = image
            CATransaction.commit()
        }
    }

    /// Everything the overlay paints lives in Core Animation layers. The old
    /// `draw(_:)` re-rasterised the whole frozen Retina frame on the CPU for
    /// every mouse-drag event (and on every display at once), which is what
    /// made dragging a selection lag behind the pointer. Now the frame is a
    /// layer's contents, composited by the GPU, and a drag only changes a few
    /// shape paths.
    private let stage = LayerStageView()
    private let imageLayer = CALayer()
    private let dimLayer = CAShapeLayer()
    private let annotationLayer = CALayer()
    private let outlineLayer = CAShapeLayer()
    private let handleLayer = CAShapeLayer()
    /// Outline of the window a click would capture, shown while nothing is selected.
    private let hoverLayer = CAShapeLayer()
    private var hoverTracking: NSTrackingArea?
    /// Pixelated previews keyed by annotation rect: committed mosaics are not
    /// recomputed on every drag event, only the one being drawn.
    private var mosaicCache: [RectKey: CGImage] = [:]
    private var appliedTool: OverlayWindowController.Tool?
    private var colorButtons: [NSButton] = []
    private var widthButtons: [NSButton] = []
    private var appliedColor = -1
    private var appliedWidth = -1
    private var toolbarSize: CGSize?
    private var topSafeInset: CGFloat?
    private var pillLayoutKey = ""

    private let toolbarSurface = GlassSurfaceView(
        variant: .regular,
        cornerRadius: 16,
        isInteractive: true,
        withinWindowBlending: true
    )
    private let toolbarGroup = GlassGroupView(spacing: 6)
    private let toolbar = NSStackView()
    private var toolButtons: [OverlayWindowController.Tool: NSButton] = [:]

    private let instructionSurface = GlassSurfaceView(
        variant: .clear,
        cornerRadius: 15,
        isInteractive: false,
        withinWindowBlending: true
    )
    private let instruction = NSTextField(labelWithString: "拖动框选 · Esc 取消")

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        // Keep the backing layer at native device scale so the Retina frame is
        // rasterised 1:1 instead of being rendered at 1x and upscaled.
        layer?.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        buildStage()

        toolbar.orientation = .horizontal
        toolbar.spacing = 6
        toolbar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        let actions: [(String, String, Selector, OverlayWindowController.Tool?)] = [
            ("选区", "V · 移动选区，拖动八个锚点调整", #selector(selectTool), .selection),
            ("矩形", "R · 矩形标注", #selector(rectangleTool), .rectangle),
            ("马赛克", "M · 马赛克", #selector(mosaicTool), .mosaic),
            ("撤销", "⌘Z", #selector(undoAnnotation), nil),
            ("长截图", "L · 滚动长截图：框选后滚动页面自动拼接", #selector(scrollCapture), nil),
            ("文字", "只识别文字并复制", #selector(copyText), nil),
            ("复制", "复制选区图片", #selector(copyImage), nil),
            ("取消", "Esc", #selector(cancel), nil)
        ]

        for (title, tooltip, action, toolKind) in actions {
            let button = NSButton(title: title, target: self, action: action)
            button.applyLiquidGlassStyle(active: toolKind == .selection)
            button.toolTip = tooltip
            button.setAccessibilityLabel(tooltip)
            button.setContentHuggingPriority(.required, for: .horizontal)
            if let toolKind {
                toolButtons[toolKind] = button
            }
            toolbar.addArrangedSubview(button)
            // Rectangle colour and line width sit right after the rectangle
            // tool they style, as direct picks: the old 颜色 / 线宽 buttons only cycled
            // and never showed which colour or width was in effect.
            if toolKind == .rectangle {
                toolbar.addArrangedSubview(makeStyleGroup())
            }
        }

        toolbarGroup.translatesAutoresizingMaskIntoConstraints = false
        toolbarGroup.contentContainer.addSubview(toolbar)
        toolbarSurface.contentContainer.addSubview(toolbarGroup)
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: toolbarGroup.contentContainer.topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: toolbarGroup.contentContainer.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: toolbarGroup.contentContainer.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: toolbarGroup.contentContainer.bottomAnchor),
            toolbarGroup.topAnchor.constraint(equalTo: toolbarSurface.contentContainer.topAnchor),
            toolbarGroup.leadingAnchor.constraint(equalTo: toolbarSurface.contentContainer.leadingAnchor),
            toolbarGroup.trailingAnchor.constraint(equalTo: toolbarSurface.contentContainer.trailingAnchor),
            toolbarGroup.bottomAnchor.constraint(equalTo: toolbarSurface.contentContainer.bottomAnchor)
        ])
        addSubview(toolbarSurface)
        toolbarSurface.isHidden = true

        instruction.font = .systemFont(ofSize: 13, weight: .medium)
        instruction.textColor = .labelColor
        instruction.alignment = .center
        instruction.translatesAutoresizingMaskIntoConstraints = false
        instructionSurface.contentContainer.addSubview(instruction)
        NSLayoutConstraint.activate([
            instruction.topAnchor.constraint(equalTo: instructionSurface.contentContainer.topAnchor, constant: 6),
            instruction.leadingAnchor.constraint(equalTo: instructionSurface.contentContainer.leadingAnchor, constant: 14),
            instruction.trailingAnchor.constraint(equalTo: instructionSurface.contentContainer.trailingAnchor, constant: -14),
            instruction.bottomAnchor.constraint(equalTo: instructionSurface.contentContainer.bottomAnchor, constant: -6)
        ])
        addSubview(instructionSurface)

        setAccessibilityLabel("截图选区。拖动框选，或单击选取整个窗口，箭头键微调，R 矩形，M 马赛克，回车复制图片，空格识别文字，Escape 取消。")
    }

    required init?(coder: NSCoder) { nil }

    // A display can have a different scale than the main screen (or the window can
    // move), so re-sync the layer scale whenever the canvas is attached to one.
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
        toolbarSurface.layer?.contentsScale = scale
        instructionSurface.layer?.contentsScale = scale
        for shape in [stage.layer, imageLayer, dimLayer, annotationLayer, outlineLayer, handleLayer, hoverLayer] {
            shape?.contentsScale = scale
        }
        annotationLayer.sublayers?.forEach { $0.contentsScale = scale }
    }

    // The view itself draws nothing; skip the full-screen backing store.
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
        dimLayer.fillColor = NSColor.black.withAlphaComponent(0.38).cgColor
        annotationLayer.masksToBounds = true
        outlineLayer.fillColor = nil
        outlineLayer.strokeColor = NSColor.white.cgColor
        outlineLayer.lineWidth = 1
        handleLayer.fillColor = NSColor.white.cgColor
        handleLayer.strokeColor = NSColor.black.cgColor
        handleLayer.lineWidth = 1
        hoverLayer.fillColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        hoverLayer.strokeColor = NSColor.controlAccentColor.cgColor
        hoverLayer.lineWidth = 2
        hoverLayer.isHidden = true
        for sublayer in [imageLayer, dimLayer, annotationLayer, outlineLayer, handleLayer, hoverLayer] as [CALayer] {
            sublayer.actions = Self.noAnimations
            root.addSublayer(sublayer)
        }
        addSubview(stage)
    }

    private static let noAnimations: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "path": NSNull(),
        "contents": NSNull(), "hidden": NSNull(), "sublayers": NSNull(),
        "strokeColor": NSNull(), "lineWidth": NSNull(), "backgroundColor": NSNull(), "fillColor": NSNull()
    ]

    override func layout() {
        super.layout()
        updateLayers()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    /// Pointer moves reach the canvas even though the panel never activates
    /// the app; they drive the click-to-capture window highlight.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseMoved(with event: NSEvent) { coordinator?.hover(at: global(event)) }

    func refresh() {
        updateLayers()
        guard let coordinator else { return }
        // Restyling ten glass buttons on every drag event is wasted work; only
        // a tool change alters which one is active.
        if appliedTool != coordinator.tool {
            appliedTool = coordinator.tool
            for (kind, button) in toolButtons {
                button.applyLiquidGlassStyle(active: coordinator.tool == kind)
            }
        }
        applyStyleSelection(color: coordinator.colorIndex, width: coordinator.widthIndex)

        let selection = local(coordinator.selection)
        let shouldHideToolbar = selection.isNull || !bounds.contains(selection.center) || coordinator.isDragging
        let wasHidden = toolbarSurface.isHidden
        toolbarSurface.isHidden = shouldHideToolbar
        if !shouldHideToolbar {
            // The buttons never change, so the toolbar is measured once.
            let size = toolbarSize ?? {
                toolbarSurface.layoutSubtreeIfNeeded()
                let measured = toolbarSurface.fittingSize
                toolbarSize = measured
                return measured
            }()
            toolbarSurface.frame = CGRect(
                x: min(max(selection.midX - size.width / 2, 8), max(8, bounds.width - size.width - 8)),
                y: max(8, min(selection.minY - size.height - 12, bounds.height - size.height - 8)),
                width: size.width,
                height: size.height
            )
            if wasHidden && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                toolbarSurface.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.14
                    toolbarSurface.animator().alphaValue = 1
                }
            } else {
                toolbarSurface.alphaValue = 1
            }
        }

        // The readout changes while dragging (it shows the selection size);
        // re-measure the pill only when its text actually changed.
        let status = coordinator.statusText
        let pillKey = "\(status)|\(bounds.size)|\(displayFrame)"
        guard pillKey != pillLayoutKey else { return }
        pillLayoutKey = pillKey
        instruction.stringValue = status
        instructionSurface.layoutSubtreeIfNeeded()
        let pillSize = instructionSurface.fittingSize
        let pillWidth = min(max(pillSize.width, 160), max(160, bounds.width - 24))
        let pillHeight = max(pillSize.height, 30)
        // The pill is centred horizontally, so on a notched display the fixed
        // 20 pt top margin puts it right behind the camera housing. Drop it
        // below the screen's safe area instead; displays without a notch
        // report a zero inset and keep the original margin.
        let topInset = topSafeInset ?? {
            let inset = NSScreen.screens.first(where: { $0.frame == displayFrame })?.safeAreaInsets.top ?? 0
            topSafeInset = inset
            return inset
        }()
        let topMargin = max(20, topInset + 6)
        instructionSurface.frame = CGRect(
            x: (bounds.width - pillWidth) / 2,
            y: bounds.height - pillHeight - topMargin,
            width: pillWidth,
            height: pillHeight
        )
    }

    /// Pushes the coordinator's state into the layer tree. Cheap enough to run
    /// on every drag event: paths and frames only, no pixel work except the
    /// mosaic currently being drawn.
    private func updateLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        stage.frame = bounds
        imageLayer.frame = bounds
        dimLayer.frame = bounds
        outlineLayer.frame = bounds
        handleLayer.frame = bounds
        hoverLayer.frame = bounds

        let selected = coordinator.map { local($0.selection) } ?? .null
        // Before anything is selected, the window under the pointer is lit up
        // the way a selection would be, so a click's result is visible first.
        let hovered = selected.isNull ? (coordinator.map { local($0.hoverWindow) } ?? .null) : .null
        let mask = CGMutablePath()
        mask.addRect(bounds)
        if !selected.isNull { mask.addRect(selected) }
        if !hovered.isNull { mask.addRect(hovered) }
        dimLayer.path = mask
        dimLayer.isHidden = coordinator == nil
        hoverLayer.isHidden = hovered.isNull
        if !hovered.isNull {
            hoverLayer.path = CGPath(rect: hovered.insetBy(dx: 1, dy: 1), transform: nil)
        }

        guard let coordinator, !selected.isNull else {
            annotationLayer.isHidden = true
            outlineLayer.isHidden = true
            handleLayer.isHidden = true
            annotationLayer.sublayers = nil
            return
        }
        outlineLayer.isHidden = false
        handleLayer.isHidden = false
        outlineLayer.path = CGPath(rect: selected.insetBy(dx: 0.5, dy: 0.5), transform: nil)
        let handles = CGMutablePath()
        for handle in ResizeHandle.allCases {
            let point = handle.point(in: selected)
            handles.addRect(CGRect(x: point.x - 3.5, y: point.y - 3.5, width: 7, height: 7))
        }
        handleLayer.path = handles

        annotationLayer.isHidden = false
        annotationLayer.frame = selected
        let annotations = coordinator.visibleAnnotations
        var layers = annotationLayer.sublayers ?? []
        let scale = layer?.contentsScale ?? 2
        for (index, annotation) in annotations.enumerated() {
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
                // Show only the part of the annotation this display holds; the
                // pixelated crop below is that same part, so the two stay aligned.
                let visible = annotation.rect.intersection(displayFrame)
                if let mosaic = mosaicPreview(for: annotation.rect), !visible.isNull {
                    tile.contents = mosaic
                    tile.backgroundColor = nil
                    tile.frame = local(visible).offsetBy(dx: -selected.minX, dy: -selected.minY)
                } else {
                    // Never show a marked region unredacted.
                    tile.contents = nil
                    tile.backgroundColor = NSColor.black.cgColor
                    tile.frame = rect
                }
            }
        }
        if layers.count > annotations.count { layers.removeSubrange(annotations.count...) }
        if annotationLayer.sublayers?.count != layers.count
            || zip(annotationLayer.sublayers ?? [], layers).contains(where: { $0 !== $1 }) {
            annotationLayer.sublayers = layers
        }
        // Drop cached mosaics for annotations that no longer exist (undo, a new
        // selection, or the intermediate rects of a finished drag).
        if mosaicCache.count > annotations.count + 8 {
            let live = Set(annotations.map { RectKey($0.rect) })
            mosaicCache = mosaicCache.filter { live.contains($0.key) }
        }
    }

    private func replace(_ layers: inout [CALayer], at index: Int, with layer: CALayer) {
        if index < layers.count { layers[index] = layer } else { layers.append(layer) }
    }

    /// Live mosaic preview: pixelate the frozen frame exactly the way the
    /// renderer will (same 16 px sampling), so what the user sees while
    /// dragging is what the export contains. Returns nil when the pixelation
    /// cannot be produced; the caller then shows solid black, so a marked
    /// region is never shown unredacted.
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

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2, coordinator?.selection.contains(global(event)) == true {
            coordinator?.confirm(textOnly: false)
        } else {
            coordinator?.begin(at: global(event))
        }
    }
    override func mouseDragged(with event: NSEvent) { coordinator?.drag(to: global(event)) }
    override func mouseUp(with event: NSEvent) { coordinator?.end(at: global(event)) }

    override func keyDown(with event: NSEvent) {
        guard let coordinator else { return }
        let command = event.modifierFlags.contains(.command)

        // Escape always cancels, before any user-configured action key is
        // consulted, so a misconfigured key can never trap the overlay.
        if event.keyCode == 53 {
            coordinator.cancel()
            return
        }

        // Arrow keys nudge the selection; Shift fast-moves but does not change the
        // action mapping, so these stay out of the configurable path too.
        switch event.keyCode {
        case 123: coordinator.nudge(dx: -1, dy: 0, fast: event.modifierFlags.contains(.shift)); return
        case 124: coordinator.nudge(dx: 1, dy: 0, fast: event.modifierFlags.contains(.shift)); return
        case 125: coordinator.nudge(dx: 0, dy: -1, fast: event.modifierFlags.contains(.shift)); return
        case 126: coordinator.nudge(dx: 0, dy: 1, fast: event.modifierFlags.contains(.shift)); return
        default: break
        }

        // User-configured confirmation keys: one copies the image, the other runs
        // OCR and copies the recognised text. Shift+Enter / Cmd+C stay as always-
        // available shortcuts for the text action.
        if coordinator.textKey.matches(event) || (event.keyCode == 36 && event.modifierFlags.contains(.shift)) {
            coordinator.confirm(textOnly: true)
            coordinator.refresh()
            return
        }
        if coordinator.imageKey.matches(event) {
            coordinator.confirm(textOnly: false)
            coordinator.refresh()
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
        case "[" where !command:
            coordinator.widthIndex = max(0, coordinator.widthIndex - 1); coordinator.tool = .rectangle
        case "]" where !command:
            coordinator.widthIndex = min(2, coordinator.widthIndex + 1); coordinator.tool = .rectangle
        default: super.keyDown(with: event)
        }
        coordinator.refresh()
    }

    @objc private func selectTool() { coordinator?.tool = .selection; coordinator?.refresh() }
    @objc private func rectangleTool() { coordinator?.tool = .rectangle; coordinator?.refresh() }
    @objc private func mosaicTool() { coordinator?.tool = .mosaic; coordinator?.refresh() }
    /// Picking a colour or width means the user wants to draw a rectangle
    /// with it, so the rectangle tool comes along unless it is already on.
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

    private static var swatchColors: [NSColor] { OverlayWindowController.colors }
    private static var swatchNames: [String] { OverlayWindowController.colorNames }
    private static var swatchWidths: [CGFloat] { OverlayWindowController.widths }

    private func makeStyleGroup() -> NSView {
        let group = NSStackView()
        group.orientation = .horizontal
        group.spacing = 2
        for index in 0..<3 {
            let button = styleButton(image: Self.swatchImage(Self.swatchColors[index]),
                                     action: #selector(pickColor(_:)), tag: index,
                                     label: "\(index + 1) · \(Self.swatchNames[index])色矩形")
            colorButtons.append(button)
            group.addArrangedSubview(button)
        }
        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 16).isActive = true
        group.addArrangedSubview(divider)
        group.setCustomSpacing(6, after: colorButtons[2])
        group.setCustomSpacing(6, after: divider)
        for index in 0..<3 {
            let width = Self.swatchWidths[index]
            let button = styleButton(image: Self.lineImage(width), action: #selector(pickWidth(_:)), tag: index,
                                     label: "[ / ] · 线宽 \(Int(width)) pt")
            widthButtons.append(button)
            group.addArrangedSubview(button)
        }
        return group
    }

    private func styleButton(image: NSImage, action: Selector, tag: Int, label: String) -> NSButton {
        let button = NSButton(image: image, target: self, action: action)
        button.tag = tag
        button.imagePosition = .imageOnly
        button.applyLiquidGlassStyle(active: false)
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        return button
    }

    /// Marks the active colour and width; skipped unless one of them changed.
    private func applyStyleSelection(color: Int, width: Int) {
        guard appliedColor != color || appliedWidth != width else { return }
        appliedColor = color
        appliedWidth = width
        for (index, button) in colorButtons.enumerated() {
            button.applyLiquidGlassStyle(active: index == color)
            button.setAccessibilityValue(index == color ? "已选中" : nil)
        }
        for (index, button) in widthButtons.enumerated() {
            button.applyLiquidGlassStyle(active: index == width)
            button.setAccessibilityValue(index == width ? "已选中" : nil)
        }
    }

    private static func swatchImage(_ color: NSColor) -> NSImage {
        let image = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1))
            color.setFill()
            circle.fill()
            NSColor.white.withAlphaComponent(0.85).setStroke()
            circle.lineWidth = 1
            circle.stroke()
            return true
        }
        image.isTemplate = false
        return image
    }

    /// A short horizontal stroke at the real line width (template, so it
    /// follows the button's label colour in light and dark mode).
    private static func lineImage(_ width: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 14), flipped: false) { rect in
            let path = NSBezierPath()
            path.move(to: NSPoint(x: 2, y: rect.midY))
            path.line(to: NSPoint(x: rect.maxX - 2, y: rect.midY))
            path.lineWidth = width
            path.lineCapStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
    @objc private func undoAnnotation() { coordinator?.undo() }
    @objc private func scrollCapture() { coordinator?.beginScrollCapture() }
    @objc private func copyText() { coordinator?.confirm(textOnly: true) }
    @objc private func copyImage() { coordinator?.confirm(textOnly: false) }
    @objc private func cancel() { coordinator?.cancel() }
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
