import AppKit
import Testing
@testable import SuperCapture

@MainActor
struct CaptureRedesignTests {
    private func makeTestImage(width: Int = 200, height: Int = 200, stripeSeed: Int = 0) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        for y in 0..<height {
            let v = CGFloat(((y + stripeSeed) * 19) % 230 + 15) / 255.0
            context.setFillColor(NSColor(srgbRed: v, green: 1 - v * 0.5, blue: 0.35, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: y, width: width, height: 1))
        }
        return try #require(context.makeImage())
    }

    private func makeScrollingPage(width: Int = 160, height: Int = 360) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Textured non-repeating bands so ScrollStitcher finds exact unique offsets.
        for row in 0..<height {
            let block = row / 12
            let luma = CGFloat(((block * 53 + row * 7) % 200) + 28) / 255.0
            context.setFillColor(NSColor(srgbRed: luma, green: luma * 0.9, blue: 1 - luma * 0.4, alpha: 1).cgColor)
            context.fill(CGRect(x: 0, y: height - 1 - row, width: width, height: 1))
            if row % 12 < 5 {
                let barX = (block * 29) % max(1, width - 48)
                context.setFillColor(NSColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1).cgColor)
                context.fill(CGRect(x: barX, y: height - 1 - row, width: 42, height: 1))
            }
        }
        return try #require(context.makeImage())
    }

    // MARK: - P0: Re-selection undo stack

    @Test func testReselectOutsideRestoresSelectionAndAllAnnotationsInOneUndo() throws {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let frame = DisplayFrame(frame: display, image: try makeTestImage(width: 2000, height: 1600))
        let controller = OverlayWindowController(prepareUI: false)
        controller.seedForTesting(frames: [frame], selection: CGRect(x: 100, y: 100, width: 300, height: 200))

        // Draw one mosaic and one rectangle inside S1.
        controller.tool = .mosaic
        controller.begin(at: CGPoint(x: 120, y: 120))
        controller.end(at: CGPoint(x: 200, y: 180))
        controller.tool = .rectangle
        controller.begin(at: CGPoint(x: 220, y: 130))
        controller.end(at: CGPoint(x: 340, y: 240))
        #expect(controller.annotations.count == 2)
        let originalSelection = controller.selection

        // Accidentally click outside S1 and drag a new selection S2.
        controller.begin(at: CGPoint(x: 600, y: 500))
        controller.end(at: CGPoint(x: 800, y: 650))
        #expect(controller.selection == CGRect(x: 600, y: 500, width: 200, height: 150))
        #expect(controller.annotations.isEmpty)
        #expect(controller.canUndo)

        // One Cmd+Z restores both S1 and all two annotations.
        controller.undo()
        #expect(controller.selection == originalSelection)
        #expect(controller.annotations.count == 2)
        #expect(controller.annotations[0].kind == .mosaic)
        #expect(controller.annotations[1].kind == .rectangle)

        // Subsequent Cmd+Z peels annotations one by one.
        controller.undo()
        #expect(controller.annotations.count == 1)
        controller.undo()
        #expect(controller.annotations.isEmpty)
        #expect(!controller.canUndo)
    }

    @Test func testAccidentalEmptyClickOutsideCanBeUndoneEvenAfterSecondEmptyClick() throws {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let frame = DisplayFrame(frame: display, image: try makeTestImage(width: 1000, height: 800))
        let controller = OverlayWindowController(prepareUI: false)
        let s1 = CGRect(x: 80, y: 80, width: 240, height: 180)
        controller.seedForTesting(frames: [frame], selection: s1)

        controller.tool = .mosaic
        controller.begin(at: CGPoint(x: 100, y: 100))
        controller.end(at: CGPoint(x: 180, y: 160))
        #expect(controller.annotations.count == 1)

        // Click in empty space outside S1 (no drag, no window target) -> clears selection to .null.
        controller.begin(at: CGPoint(x: 700, y: 600))
        controller.end(at: CGPoint(x: 700, y: 600))
        #expect(controller.selection.isNull)
        #expect(controller.hasRestorableSelection)

        // A second empty click while already .null must not overwrite the saved snapshot.
        controller.begin(at: CGPoint(x: 750, y: 620))
        controller.end(at: CGPoint(x: 750, y: 620))
        #expect(controller.selection.isNull)

        controller.undo()
        #expect(controller.selection == s1)
        #expect(controller.annotations.count == 1)
    }

    @Test func testUndoOnNewSelectionPeelsNewAnnotationBeforeRestoringPreviousSelection() throws {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let frame = DisplayFrame(frame: display, image: try makeTestImage(width: 1000, height: 800))
        let controller = OverlayWindowController(prepareUI: false)
        let s1 = CGRect(x: 50, y: 50, width: 200, height: 200)
        controller.seedForTesting(frames: [frame], selection: s1)

        controller.tool = .mosaic
        controller.begin(at: CGPoint(x: 60, y: 60))
        controller.end(at: CGPoint(x: 140, y: 140))

        // Drag S2 and draw a rectangle on S2.
        controller.begin(at: CGPoint(x: 500, y: 400))
        controller.end(at: CGPoint(x: 760, y: 600))
        let s2 = controller.selection
        controller.tool = .rectangle
        controller.begin(at: CGPoint(x: 520, y: 420))
        controller.end(at: CGPoint(x: 620, y: 520))
        #expect(controller.annotations.count == 1)

        // First undo removes the rectangle on S2.
        controller.undo()
        #expect(controller.selection == s2)
        #expect(controller.annotations.isEmpty)

        // Second undo restores S1 and its mosaic.
        controller.undo()
        #expect(controller.selection == s1)
        #expect(controller.annotations.count == 1)
        #expect(controller.annotations[0].kind == .mosaic)
    }

    // MARK: - P0: Scroll-capture annotation guard

    @Test func testScrollCaptureRequiresSecondConfirmationWhenAnnotationsExist() throws {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let frame = DisplayFrame(frame: display, image: try makeTestImage(width: 1000, height: 800))
        let controller = OverlayWindowController(prepareUI: false)
        controller.seedForTesting(frames: [frame], selection: CGRect(x: 100, y: 100, width: 320, height: 240))

        var startedCount = 0
        controller.scrollSessionStarter = { _, _ in
            startedCount += 1
            return nil
        }

        // Draw a mosaic redaction.
        controller.tool = .mosaic
        controller.begin(at: CGPoint(x: 120, y: 120))
        controller.end(at: CGPoint(x: 220, y: 180))
        #expect(controller.hasMosaicAnnotation)

        // First attempt warns instead of silently dropping mosaic.
        #expect(controller.beginScrollCapture() == false)
        #expect(controller.scrollCaptureWarningPending == true)
        #expect(controller.scrollCaptureWarningText?.contains("马赛克") == true)
        #expect(startedCount == 0)
        #expect(controller.annotations.count == 1)

        // Intervening tool change disarms the pending confirmation.
        controller.tool = .selection
        #expect(controller.scrollCaptureWarningPending == false)

        // Pressing L again re-arms the warning.
        #expect(controller.beginScrollCapture() == false)
        #expect(controller.scrollCaptureWarningPending == true)
        #expect(startedCount == 0)

        // Pressing L a second time immediately confirms and enters scroll capture.
        #expect(controller.beginScrollCapture() == true)
        #expect(controller.scrollCaptureWarningPending == false)
        #expect(startedCount == 1)
    }

    @Test func testScrollCaptureStartsImmediatelyWhenNoAnnotationsExist() throws {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let frame = DisplayFrame(frame: display, image: try makeTestImage(width: 1000, height: 800))
        let controller = OverlayWindowController(prepareUI: false)
        controller.seedForTesting(frames: [frame], selection: CGRect(x: 100, y: 100, width: 320, height: 240))

        var startedCount = 0
        controller.scrollSessionStarter = { _, _ in
            startedCount += 1
            return nil
        }

        #expect(controller.beginScrollCapture() == true)
        #expect(controller.scrollCaptureWarningPending == false)
        #expect(startedCount == 1)
    }

    // MARK: - P0: Save callback & 4-color palette boundaries

    @Test func testSaveCallbackDeliversRenderedImageWithoutFiringOnCapture() throws {
        let display = CGRect(x: 0, y: 0, width: 200, height: 200)
        let frame = DisplayFrame(frame: display, image: try makeTestImage(width: 400, height: 400))
        let controller = OverlayWindowController(prepareUI: false)
        controller.seedForTesting(frames: [frame], selection: CGRect(x: 20, y: 20, width: 100, height: 80))

        var savedImage: CGImage?
        var captureCalled = false
        controller.onSave = { savedImage = $0 }
        controller.onCapture = { _, _ in captureCalled = true }

        controller.save()
        let image = try #require(savedImage)
        #expect(image.width == 200)
        #expect(image.height == 160)
        #expect(captureCalled == false)
        #expect(controller.isPresented == false)
    }

    @Test func testFourColorPaletteAndStoredIndexBoundaries() throws {
        #expect(OverlayWindowController.colors.count == 4)
        #expect(OverlayWindowController.colorNames == ["陶土", "琥珀", "墨蓝", "炭黑"])

        #expect(OverlayWindowController.clampedColorIndex(-5) == 0)
        #expect(OverlayWindowController.clampedColorIndex(0) == 0)
        #expect(OverlayWindowController.clampedColorIndex(3) == 3)
        #expect(OverlayWindowController.clampedColorIndex(4) == 3)
        #expect(OverlayWindowController.clampedColorIndex(99) == 3)

        #expect(OverlayWindowController.clampedWidthIndex(-1) == 0)
        #expect(OverlayWindowController.clampedWidthIndex(2) == 2)
        #expect(OverlayWindowController.clampedWidthIndex(5) == 2)

        let suiteName = "SuperCaptureTests.PaletteBounds.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(-3, forKey: OverlayWindowController.colorKey)
        #expect(OverlayWindowController.storedIndex(OverlayWindowController.colorKey, upperBound: 3, defaults: defaults) == 0)

        defaults.set(3, forKey: OverlayWindowController.colorKey)
        #expect(OverlayWindowController.storedIndex(OverlayWindowController.colorKey, upperBound: 3, defaults: defaults) == 3)

        defaults.set(17, forKey: OverlayWindowController.colorKey)
        #expect(OverlayWindowController.storedIndex(OverlayWindowController.colorKey, upperBound: 3, defaults: defaults) == 3)

        let controller = OverlayWindowController(prepareUI: false)
        let savedOriginal = controller.colorIndex
        defer { controller.colorIndex = savedOriginal }
        controller.colorIndex = 99
        #expect(controller.colorIndex == 3)
        controller.colorIndex = -4
        #expect(controller.colorIndex == 0)
    }

    // MARK: - P0: Scroll capture safe-pause preserving canvas + undo segment + seam loupe

    @Test func testScrollCaptureConsecutiveFailuresPauseSafelyAndPreserveCanvas() throws {
        let page = try makeScrollingPage(width: 160, height: 320)
        let frame1 = try #require(page.cropping(to: CGRect(x: 0, y: 0, width: 160, height: 140)))
        let frame2 = try #require(page.cropping(to: CGRect(x: 0, y: 60, width: 160, height: 140)))

        let session = ScrollCaptureController(
            selection: CGRect(x: 100, y: 100, width: 160, height: 140),
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        var finishedImage: CGImage?
        var cancelled = false
        session.onFinish = { finishedImage = $0 }
        session.onCancel = { cancelled = true }

        session.apply(ScrollCaptureController.stitch(session.state, frame: frame1))
        session.apply(ScrollCaptureController.stitch(session.state, frame: frame2))
        let stitchedHeight = try #require(session.canvasImage?.height)
        #expect(stitchedHeight == 200)
        #expect(session.status == .capturing)

        // 24 consecutive failures stay capturing.
        for _ in 0..<(ScrollCaptureController.failurePauseThreshold - 1) {
            session.recordCaptureFailure()
        }
        #expect(session.status == .capturing)
        #expect(session.closed == false)
        #expect(cancelled == false)

        // 25th consecutive failure transitions to safe paused state instead of cancelling.
        session.recordCaptureFailure()
        #expect(session.status == .paused)
        #expect(session.primaryActionTitle == "保留已截")
        #expect(session.closed == false)
        #expect(cancelled == false)
        #expect(session.canvasImage?.height == stitchedHeight)

        // User chooses "保留已截" -> exports the preserved stitched image cleanly.
        session.finish()
        #expect(cancelled == false)
        #expect(finishedImage?.height == stitchedHeight)
    }

    @Test func testScrollCaptureFailuresBeforeFirstFrameCancelCleanly() {
        let session = ScrollCaptureController(
            selection: CGRect(x: 100, y: 100, width: 160, height: 140),
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        var cancelled = false
        session.onCancel = { cancelled = true }

        for _ in 0..<ScrollCaptureController.failurePauseThreshold {
            session.recordCaptureFailure()
        }
        #expect(cancelled == true)
        #expect(session.closed == true)
    }

    @Test func testScrollCaptureUndoLastSegmentRestoresPriorCanvasAndClearsMismatch() throws {
        let page = try makeScrollingPage(width: 160, height: 360)
        let f1 = try #require(page.cropping(to: CGRect(x: 0, y: 0, width: 160, height: 140)))
        let f2 = try #require(page.cropping(to: CGRect(x: 0, y: 50, width: 160, height: 140)))
        let f3 = try #require(page.cropping(to: CGRect(x: 0, y: 110, width: 160, height: 140)))

        let session = ScrollCaptureController(
            selection: CGRect(x: 100, y: 100, width: 160, height: 140),
            displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        session.apply(ScrollCaptureController.stitch(session.state, frame: f1))
        #expect(session.canUndoSegment == false)

        session.apply(ScrollCaptureController.stitch(session.state, frame: f2))
        #expect(session.canvasImage?.height == 190)
        #expect(session.canUndoSegment == true)

        session.apply(ScrollCaptureController.stitch(session.state, frame: f3))
        #expect(session.canvasImage?.height == 250)

        // Trigger mismatch then undo last segment -> restores 190 px and clears mismatch.
        session.apply(.noMatch("simulated fast scroll"))
        #expect(session.status == .mismatch(direction: 1))
        #expect(session.undoLastSegment() == true)
        #expect(session.canvasImage?.height == 190)
        #expect(session.status == .capturing)

        // Second undo restores frame 1 (140 px), then history is exhausted.
        #expect(session.undoLastSegment() == true)
        #expect(session.canvasImage?.height == 140)
        #expect(session.canUndoSegment == false)
        #expect(session.undoLastSegment() == false)
    }

    @Test func testSeamLoupeCentersOnSeamAndClampsNearEdges() throws {
        let image = try makeTestImage(width: 400, height: 300)

        let middle = try #require(ScrollCaptureController.seamLoupe(
            from: image, seamY: 150, targetWidthPx: 200, targetHeightPx: 100, backingScale: 2
        ))
        #expect(middle.image.width == 200)
        #expect(middle.image.height == 100)
        #expect(middle.seamRatioFromTop == 0.5)

        let nearBottom = try #require(ScrollCaptureController.seamLoupe(
            from: image, seamY: 280, targetWidthPx: 200, targetHeightPx: 100, backingScale: 2
        ))
        #expect(nearBottom.image.height == 100)
        // Crop covers [200, 300), so seam 280 sits 80% from top.
        #expect(nearBottom.seamRatioFromTop == 0.8)
    }

    // MARK: - Smart 4-way toolbar & side-docked scroll panel layouts

    @Test func testOverlayToolbarSmartFourWayAvoidance() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let mainSize = CGSize(width: 520, height: 38)
        let drawerSize = CGSize(width: 240, height: 32)

        // Plenty of room below -> docks below with drawer underneath.
        let normal = OverlayToolbarLayout.place(
            selection: CGRect(x: 300, y: 300, width: 400, height: 240),
            in: bounds, toolbarSize: mainSize, secondarySize: drawerSize
        )
        #expect(normal.placement == .below)
        #expect(normal.toolbarFrame.maxY < 300)
        #expect((normal.secondaryFrame?.maxY ?? 999) < normal.toolbarFrame.minY)

        // Near bottom edge -> flips cleanly above selection.
        let nearBottom = OverlayToolbarLayout.place(
            selection: CGRect(x: 300, y: 20, width: 400, height: 240),
            in: bounds, toolbarSize: mainSize, secondarySize: drawerSize
        )
        #expect(nearBottom.placement == .above)
        #expect(nearBottom.toolbarFrame.minY > 260)
        #expect((nearBottom.secondaryFrame?.minY ?? 0) > nearBottom.toolbarFrame.maxY)

        // Full-screen selection -> floats inside bottom edge.
        let fullScreen = OverlayToolbarLayout.place(
            selection: CGRect(x: 0, y: 0, width: 1200, height: 800),
            in: bounds, toolbarSize: mainSize, secondarySize: drawerSize
        )
        #expect(fullScreen.placement == .insideBottom)
        #expect(fullScreen.toolbarFrame.minY >= 8)
        #expect(fullScreen.toolbarFrame.maxY <= 800)

        // Near left edge -> clamps X cleanly inside bounds.
        let nearLeft = OverlayToolbarLayout.place(
            selection: CGRect(x: 10, y: 300, width: 80, height: 120),
            in: bounds, toolbarSize: mainSize
        )
        #expect(nearLeft.toolbarFrame.minX == 8)
    }

    @Test func testScrollPanelDocksRightThenLeftThenFallback() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let panelSize = CGSize(width: 248, height: 360)

        let rightDock = ScrollPanelLayout.place(
            selection: CGRect(x: 200, y: 200, width: 500, height: 500),
            in: display, panelSize: panelSize
        )
        #expect(rightDock.side == .right)
        #expect(rightDock.frame.minX >= 712)

        let leftDock = ScrollPanelLayout.place(
            selection: CGRect(x: 820, y: 200, width: 560, height: 500),
            in: display, panelSize: panelSize
        )
        #expect(leftDock.side == .left)
        #expect(leftDock.frame.maxX <= 808)

        let fullWidth = ScrollPanelLayout.place(
            selection: CGRect(x: 40, y: 60, width: 1360, height: 780),
            in: display, panelSize: panelSize
        )
        #expect(fullWidth.side == .insideRight)
        #expect(fullWidth.frame.maxX <= display.maxX - 8)
    }

    @Test func testOCRServiceSkipsImagesTallerThan16384WithoutLoadingModel() async throws {
        let exactLimit = try makeTestImage(width: 16, height: OCRService.maxImageHeight)
        let tooTall = try makeTestImage(width: 16, height: OCRService.maxImageHeight + 1)
        #expect(OCRService.allows(exactLimit))
        #expect(!OCRService.allows(tooTall))

        let service = OCRService()
        await #expect(throws: OCRFailure.imageTooTall) {
            try await service.recognize(tooTall)
        }
        #expect(await service.isPrepared == false)
    }
}
