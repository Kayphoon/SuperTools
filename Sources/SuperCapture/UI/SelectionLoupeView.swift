import AppKit
import CoreGraphics
import QuartzCore

/// Pure geometric placement, pixel-crop calculation, and RGB color sampling
/// for the screenshot selection magnifier.
enum SelectionLoupeLayout {
    enum Quadrant: Equatable {
        case bottomRight
        case bottomLeft
        case topRight
        case topLeft
    }

    struct Placement: Equatable {
        let quadrant: Quadrant
        let frame: CGRect
    }

    struct CropPlan: Equatable {
        /// Clamped source pixel rectangle in `CGImage` coordinates (top-left origin).
        let sourceRect: CGRect
        /// Frame where the cropped `CGImage` sits inside the loupe viewport
        /// (bottom-left CALayer coordinates, in points).
        let contentFrame: CGRect
        /// Exact sampled pixel coordinate in `CGImage` (top-left origin).
        let samplePixelX: Int
        let samplePixelY: Int
        /// Display-local pointer coordinates in top-left origin for HUD readout.
        let displayX: Int
        let displayY: Int
    }

    struct RGBColor: Equatable {
        let red: UInt8
        let green: UInt8
        let blue: UInt8

        var hexString: String {
            String(format: "#%02X%02X%02X", red, green, blue)
        }

        var nsColor: NSColor {
            NSColor(srgbRed: CGFloat(red) / 255.0,
                    green: CGFloat(green) / 255.0,
                    blue: CGFloat(blue) / 255.0,
                    alpha: 1.0)
        }
    }

    static let sampleColumns = 35
    static let sampleRows = 25
    static let pixelScale: CGFloat = 4
    static let viewportSize = CGSize(
        width: CGFloat(sampleColumns) * pixelScale,
        height: CGFloat(sampleRows) * pixelScale
    )

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// Places the loupe near `pointer` in local canvas bounds, flipping away
    /// from display edges and avoiding `avoiding` (such as the size badge) when
    /// another in-bounds quadrant is clear.
    static func place(pointer: CGPoint,
                      in bounds: CGRect,
                      loupeSize: CGSize,
                      avoiding: CGRect? = nil,
                      offset: CGFloat = 20,
                      margin: CGFloat = 10) -> Placement {
        let safe = CGRect(
            x: bounds.minX + margin,
            y: bounds.minY + margin,
            width: max(0, bounds.width - margin * 2),
            height: max(0, bounds.height - margin * 2)
        )

        let candidates: [(Quadrant, CGRect)] = [
            (.bottomRight, CGRect(x: pointer.x + offset,
                                  y: pointer.y - offset - loupeSize.height,
                                  width: loupeSize.width, height: loupeSize.height)),
            (.bottomLeft, CGRect(x: pointer.x - offset - loupeSize.width,
                                 y: pointer.y - offset - loupeSize.height,
                                 width: loupeSize.width, height: loupeSize.height)),
            (.topRight, CGRect(x: pointer.x + offset,
                               y: pointer.y + offset,
                               width: loupeSize.width, height: loupeSize.height)),
            (.topLeft, CGRect(x: pointer.x - offset - loupeSize.width,
                              y: pointer.y + offset,
                              width: loupeSize.width, height: loupeSize.height))
        ]

        let inBounds = candidates.filter { _, rect in
            rect.minX >= safe.minX && rect.maxX <= safe.maxX &&
            rect.minY >= safe.minY && rect.maxY <= safe.maxY
        }

        if let avoiding, !avoiding.isNull, !avoiding.isEmpty {
            let paddedAvoid = avoiding.insetBy(dx: -4, dy: -4)
            if let clear = inBounds.first(where: { !$0.1.intersects(paddedAvoid) }) {
                return Placement(quadrant: clear.0, frame: clear.1)
            }
        }

        if let firstFit = inBounds.first {
            return Placement(quadrant: firstFit.0, frame: firstFit.1)
        }

        let clampedX = min(max(candidates[0].1.minX, safe.minX), max(safe.minX, safe.maxX - loupeSize.width))
        let clampedY = min(max(candidates[0].1.minY, safe.minY), max(safe.minY, safe.maxY - loupeSize.height))
        return Placement(
            quadrant: .bottomRight,
            frame: CGRect(x: clampedX, y: clampedY, width: loupeSize.width, height: loupeSize.height)
        )
    }

    /// Computes an exact pixel-aligned crop centered on the pixel under `localPointer`.
    /// Near display edges the crop clamps to `imageBounds` and shifts `contentFrame`
    /// inside the viewport so the target pixel stays locked under the center reticle.
    static func cropPlan(localPointer: CGPoint,
                         displaySize: CGSize,
                         imageWidth: Int,
                         imageHeight: Int,
                         columns: Int = sampleColumns,
                         rows: Int = sampleRows,
                         pixelScale: CGFloat = pixelScale) -> CropPlan? {
        guard displaySize.width > 0, displaySize.height > 0,
              imageWidth > 0, imageHeight > 0,
              columns > 0, rows > 0, pixelScale > 0 else { return nil }

        let clampedX = min(max(localPointer.x, 0), displaySize.width)
        let clampedY = min(max(localPointer.y, 0), displaySize.height)

        let sx = CGFloat(imageWidth) / displaySize.width
        let sy = CGFloat(imageHeight) / displaySize.height

        let rawPxX = clampedX * sx
        let rawPxY = (displaySize.height - clampedY) * sy

        let samplePixelX = min(max(Int(floor(rawPxX)), 0), imageWidth - 1)
        let samplePixelY = min(max(Int(floor(rawPxY)), 0), imageHeight - 1)

        let halfCols = columns / 2
        let halfRows = rows / 2
        let desiredCrop = CGRect(
            x: CGFloat(samplePixelX - halfCols),
            y: CGFloat(samplePixelY - halfRows),
            width: CGFloat(columns),
            height: CGFloat(rows)
        )

        let imageBounds = CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight)
        let validCrop = desiredCrop.intersection(imageBounds)
        guard !validCrop.isNull, validCrop.width >= 1, validCrop.height >= 1 else { return nil }

        let contentFrame = CGRect(
            x: (validCrop.minX - desiredCrop.minX) * pixelScale,
            y: (desiredCrop.maxY - validCrop.maxY) * pixelScale,
            width: validCrop.width * pixelScale,
            height: validCrop.height * pixelScale
        )

        let displayX = min(max(Int(round(clampedX)), 0), Int(round(displaySize.width)))
        let displayY = min(max(Int(round(displaySize.height - clampedY)), 0), Int(round(displaySize.height)))

        return CropPlan(
            sourceRect: validCrop,
            contentFrame: contentFrame,
            samplePixelX: samplePixelX,
            samplePixelY: samplePixelY,
            displayX: displayX,
            displayY: displayY
        )
    }

    static func makeSampleContext() -> CGContext? {
        CGContext(
            data: nil,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: srgbSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )
    }

    /// Reads the sRGB color of a single pixel from `image` (top-left origin).
    static func sampleRGB(from image: CGImage, x: Int, y: Int, using context: CGContext? = nil) -> RGBColor? {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            return nil
        }
        guard let ctx = context ?? makeSampleContext(), let data = ctx.data else { return nil }
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        return RGBColor(red: bytes[0], green: bytes[1], blue: bytes[2])
    }
}

/// Floating pixel-crisp magnifier rendered in SuperCapture's warm-charcoal palette.
/// Follows the cursor during region aiming, drag selection, and handle resizing.
@MainActor
final class SelectionLoupeView: NSView {
    static let loupeSize = CGSize(width: 148, height: 144)

    private static let viewportOrigin = CGPoint(x: 4, y: 40)
    private static let viewportFrame = CGRect(origin: viewportOrigin, size: SelectionLoupeLayout.viewportSize)

    private static let noAnimations: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "path": NSNull(),
        "contents": NSNull(), "hidden": NSNull(), "sublayers": NSNull(), "opacity": NSNull(),
        "strokeColor": NSNull(), "backgroundColor": NSNull()
    ]

    private let surface = CaptureSurfaceView(
        cornerRadius: 10,
        withinWindowBlending: true,
        fillColor: CapturePalette.charcoalDeep,
        borderColor: CapturePalette.hairline
    )
    private let viewportHost = NSView()
    private let viewportLayer = CALayer()
    private let zoomImageLayer = CALayer()
    private let crosshairShadowLayer = CAShapeLayer()
    private let crosshairLayer = CAShapeLayer()
    private let reticleLayer = CAShapeLayer()

    private let swatchView = NSView()
    private let hexLabel = NSTextField(labelWithString: "#000000")
    private let coordLabel = NSTextField(labelWithString: "0, 0")

    private let sampleContext = SelectionLoupeLayout.makeSampleContext()
    private var lastImageID: ObjectIdentifier?
    private var lastPixel: (x: Int, y: Int)?

    override init(frame frameRect: NSRect) {
        super.init(frame: CGRect(origin: frameRect.origin, size: Self.loupeSize))
        wantsLayer = true
        buildViews()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func syncScale(_ scale: CGFloat) {
        layer?.contentsScale = scale
        surface.syncScale(scale)
        for sublayer in [viewportLayer, zoomImageLayer, crosshairShadowLayer,
                         crosshairLayer, reticleLayer, swatchView.layer] as [CALayer?] {
            sublayer?.contentsScale = scale
        }
    }

    func clear() {
        lastImageID = nil
        lastPixel = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zoomImageLayer.contents = nil
        CATransaction.commit()
    }

    func update(image: CGImage, localPointer: CGPoint, displaySize: CGSize) {
        guard let plan = SelectionLoupeLayout.cropPlan(
            localPointer: localPointer,
            displaySize: displaySize,
            imageWidth: image.width,
            imageHeight: image.height
        ) else {
            clear()
            return
        }

        let coordText = "X \(plan.displayX)  Y \(plan.displayY)"
        if coordLabel.stringValue != coordText {
            coordLabel.stringValue = coordText
        }

        let imageID = ObjectIdentifier(image)
        if lastImageID == imageID,
           let lastPixel,
           lastPixel.x == plan.samplePixelX,
           lastPixel.y == plan.samplePixelY {
            return
        }
        lastImageID = imageID
        lastPixel = (plan.samplePixelX, plan.samplePixelY)

        let cropped = image.cropping(to: plan.sourceRect)
        let color = SelectionLoupeLayout.sampleRGB(
            from: image,
            x: plan.samplePixelX,
            y: plan.samplePixelY,
            using: sampleContext
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zoomImageLayer.contents = cropped
        zoomImageLayer.frame = plan.contentFrame
        if let color {
            swatchView.layer?.backgroundColor = color.nsColor.cgColor
        }
        CATransaction.commit()

        if let color {
            let hex = color.hexString
            if hexLabel.stringValue != hex {
                hexLabel.stringValue = hex
            }
        }
    }

    private func buildViews() {
        surface.frame = CGRect(origin: .zero, size: Self.loupeSize)
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)

        viewportHost.layer = viewportLayer
        viewportHost.wantsLayer = true
        viewportHost.frame = Self.viewportFrame
        viewportLayer.backgroundColor = CapturePalette.charcoalDeep.cgColor
        viewportLayer.cornerRadius = 6
        viewportLayer.masksToBounds = true
        viewportLayer.borderWidth = 1
        viewportLayer.borderColor = CapturePalette.hairline.cgColor
        viewportLayer.actions = Self.noAnimations

        zoomImageLayer.magnificationFilter = .nearest
        zoomImageLayer.minificationFilter = .nearest
        zoomImageLayer.contentsGravity = .resize
        zoomImageLayer.actions = Self.noAnimations
        viewportLayer.addSublayer(zoomImageLayer)

        let viewportBounds = CGRect(origin: .zero, size: SelectionLoupeLayout.viewportSize)
        let armsPath = Self.crosshairArmsPath(in: viewportBounds)
        let reticlePath = Self.centerReticlePath(in: viewportBounds)

        let shadowPath = CGMutablePath()
        shadowPath.addPath(armsPath)
        shadowPath.addPath(reticlePath)

        crosshairShadowLayer.frame = viewportBounds
        crosshairShadowLayer.fillColor = nil
        crosshairShadowLayer.strokeColor = NSColor.black.withAlphaComponent(0.55).cgColor
        crosshairShadowLayer.lineWidth = 2.5
        crosshairShadowLayer.path = shadowPath
        crosshairShadowLayer.actions = Self.noAnimations
        viewportLayer.addSublayer(crosshairShadowLayer)

        crosshairLayer.frame = viewportBounds
        crosshairLayer.fillColor = nil
        crosshairLayer.strokeColor = CapturePalette.parchmentBright.withAlphaComponent(0.88).cgColor
        crosshairLayer.lineWidth = 1.0
        crosshairLayer.path = armsPath
        crosshairLayer.actions = Self.noAnimations
        viewportLayer.addSublayer(crosshairLayer)

        reticleLayer.frame = viewportBounds
        reticleLayer.fillColor = nil
        reticleLayer.strokeColor = CapturePalette.terracotta.cgColor
        reticleLayer.lineWidth = 1.25
        reticleLayer.path = reticlePath
        reticleLayer.actions = Self.noAnimations
        viewportLayer.addSublayer(reticleLayer)

        surface.contentContainer.addSubview(viewportHost)

        swatchView.wantsLayer = true
        swatchView.frame = CGRect(x: 8, y: 23, width: 10, height: 10)
        swatchView.layer?.cornerRadius = 2.5
        swatchView.layer?.borderWidth = 0.75
        swatchView.layer?.borderColor = CapturePalette.parchment.withAlphaComponent(0.35).cgColor
        swatchView.layer?.backgroundColor = CapturePalette.charcoal.cgColor
        swatchView.layer?.actions = Self.noAnimations
        surface.contentContainer.addSubview(swatchView)

        hexLabel.font = CapturePalette.mono(11, weight: .semibold)
        hexLabel.textColor = CapturePalette.parchmentBright
        hexLabel.lineBreakMode = .byClipping
        hexLabel.frame = CGRect(x: 23, y: 20, width: 117, height: 15)
        surface.contentContainer.addSubview(hexLabel)

        coordLabel.font = CapturePalette.mono(10.5, weight: .regular)
        coordLabel.textColor = CapturePalette.parchmentSecondary
        coordLabel.lineBreakMode = .byClipping
        coordLabel.frame = CGRect(x: 8, y: 5, width: 132, height: 14)
        surface.contentContainer.addSubview(coordLabel)
    }

    private static func centerReticlePath(in bounds: CGRect) -> CGPath {
        // Sits just outside the central 4x4 pt magnified pixel so the pixel itself is unobstructed.
        let half = SelectionLoupeLayout.pixelScale / 2.0 + 0.5
        let rect = CGRect(x: bounds.midX - half, y: bounds.midY - half, width: half * 2, height: half * 2)
        return CGPath(rect: rect, transform: nil)
    }

    private static func crosshairArmsPath(in bounds: CGRect) -> CGPath {
        let half = SelectionLoupeLayout.pixelScale / 2.0 + 0.5
        let cx = bounds.midX
        let cy = bounds.midY
        let path = CGMutablePath()
        // Horizontal arms
        path.move(to: CGPoint(x: bounds.minX, y: cy))
        path.addLine(to: CGPoint(x: cx - half, y: cy))
        path.move(to: CGPoint(x: cx + half, y: cy))
        path.addLine(to: CGPoint(x: bounds.maxX, y: cy))
        // Vertical arms
        path.move(to: CGPoint(x: cx, y: bounds.minY))
        path.addLine(to: CGPoint(x: cx, y: cy - half))
        path.move(to: CGPoint(x: cx, y: cy + half))
        path.addLine(to: CGPoint(x: cx, y: bounds.maxY))
        return path
    }
}
