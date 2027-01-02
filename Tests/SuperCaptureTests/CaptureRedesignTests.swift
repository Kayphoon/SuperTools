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

    @Test func testConfirmHighlightedFullScreenOnRetinaDisplay() throws {
        let retina = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let primary = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let controller = OverlayWindowController(prepareUI: false)
        controller.seedForTesting(frames: [
            DisplayFrame(frame: primary, image: try makeTestImage(width: 1280, height: 720)),
            DisplayFrame(frame: retina, image: try makeTestImage(width: 3840, height: 2160))
        ], windowTargets: [retina])
        var captured: CGImage?
        controller.onCapture = { image, textOnly in
            #expect(!textOnly)
            captured = image
        }
        controller.onError = { Issue.record($0) }

        controller.hover(at: CGPoint(x: -100, y: 100))
        #expect(controller.selection.isNull)
        #expect(controller.hoverWindow == retina)
        controller.confirm(textOnly: false)

        #expect(captured?.width == 3840)
        #expect(captured?.height == 2160)
        #expect(!controller.isPresented)
    }

    @Test func testConfirmWithoutTargetKeepsOverlayReadyForFullScreenDrag() throws {
        let display = CGRect(x: 0, y: 0, width: 200, height: 100)
        let controller = OverlayWindowController(prepareUI: false)
        controller.seedForTesting(frames: [
            DisplayFrame(frame: display, image: try makeTestImage(width: 200, height: 100))
        ])
        var captured: CGImage?
        controller.onCapture = { image, _ in captured = image }
        controller.onError = { Issue.record($0) }

        controller.confirm(textOnly: false)
        #expect(captured == nil)
        #expect(controller.isPresented)

        controller.begin(at: CGPoint(x: 200, y: 100))
        controller.end(at: .zero)
        #expect(controller.selection == display)
        controller.confirm(textOnly: false)
        #expect(captured?.width == 200)
        #expect(captured?.height == 100)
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

    @Test func testScrollSelectionChangesOnlyAfterSuccessfulFinishOrSave() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let display = CGRect(x: 0, y: 0, width: 200, height: 200)
        let frame = DisplayFrame(frame: display, image: try makeTestImage())
        let previous = CGRect(x: 5, y: 10, width: 90, height: 80)
        let region = CGRect(x: 40, y: 30, width: 120, height: 150)
        let controller = OverlayWindowController(prepareUI: false, defaults: defaults)
        controller.seedForTesting(frames: [frame], selection: previous)
        controller.confirm(textOnly: false)

        @MainActor func startScroll(_ rect: CGRect) throws -> ScrollCaptureController {
            let session = ScrollCaptureController(selection: rect, displayFrame: display)
            controller.scrollSessionStarter = { _, _ in session }
            controller.seedForTesting(frames: [frame], selection: rect)
            try #require(controller.beginScrollCapture())
            return session
        }

        let cancelled = try startScroll(region)
        #expect(!controller.sessionKeyBindings.contains { $0.action == .lastSelection })
        #expect(controller.lastSelection == previous)
        cancelled.apply(ScrollCaptureController.stitch(cancelled.state, frame: frame.image))
        cancelled.cancel()
        #expect(OverlayWindowController.storedLastSelection(defaults: defaults) == previous)

        let failed = try startScroll(region)
        for _ in 0..<ScrollCaptureController.failurePauseThreshold { failed.recordCaptureFailure() }
        #expect(failed.closed)
        #expect(!controller.isCaptureActive)
        #expect(controller.lastSelection == previous)
        #expect(OverlayWindowController.storedLastSelection(defaults: defaults) == previous)

        let completed = try startScroll(region)
        completed.apply(ScrollCaptureController.stitch(completed.state, frame: frame.image))
        completed.finish()
        #expect(controller.lastSelection == region)
        #expect(OverlayWindowController.storedLastSelection(defaults: defaults) == region)

        var didSave: (@MainActor () -> Void)?
        controller.onSaveWithCompletion = { _, completion in didSave = completion }
        let saving = try startScroll(previous)
        saving.apply(ScrollCaptureController.stitch(saving.state, frame: frame.image))
        saving.save()
        // Cancelling the panel or failing to write never invokes the success callback.
        #expect(!controller.isCaptureActive)
        #expect(controller.lastSelection == region)
        #expect(OverlayWindowController.storedLastSelection(defaults: defaults) == region)
        let completeWrite = try #require(didSave)
        completeWrite()
        #expect(controller.lastSelection == previous)
        #expect(OverlayWindowController.storedLastSelection(defaults: defaults) == previous)
    }

    @Test func testDelayedSaveCannotOverwriteNewerConfirmedSelection() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let frame = DisplayFrame(frame: CGRect(x: 0, y: 0, width: 200, height: 200), image: try makeTestImage())
        let controller = OverlayWindowController(prepareUI: false, defaults: defaults)
        var didSave: (@MainActor () -> Void)?
        controller.onSaveWithCompletion = { _, completion in didSave = completion }
        controller.seedForTesting(frames: [frame], selection: frame.frame)
        controller.save()
        #expect(controller.lastSelection.isNull)
        let completeWrite = try #require(didSave)
        let newer = CGRect(x: 10, y: 20, width: 80, height: 90)
        controller.seedForTesting(frames: [frame], selection: newer)
        controller.confirm(textOnly: false)
        completeWrite()
        #expect(controller.lastSelection == newer)
        #expect(OverlayWindowController.storedLastSelection(defaults: defaults) == newer)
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

    // MARK: - Selection magnifier loupe

    @Test func testSelectionLoupePlacementFlipsAtEdgesAndAvoidsSizeBadge() {
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let size = SelectionLoupeView.loupeSize

        // Interior pointer defaults to bottom-right of cursor.
        let interior = SelectionLoupeLayout.place(
            pointer: CGPoint(x: 400, y: 500),
            in: bounds,
            loupeSize: size
        )
        #expect(interior.quadrant == .bottomRight)
        #expect(interior.frame.minX == 420)
        #expect(interior.frame.maxY == 480)

        // Near right edge flips to bottom-left.
        let nearRight = SelectionLoupeLayout.place(
            pointer: CGPoint(x: 1120, y: 500),
            in: bounds,
            loupeSize: size
        )
        #expect(nearRight.quadrant == .bottomLeft)
        #expect(nearRight.frame.maxX == 1100)

        // Near bottom edge flips to top-right.
        let nearBottom = SelectionLoupeLayout.place(
            pointer: CGPoint(x: 400, y: 80),
            in: bounds,
            loupeSize: size
        )
        #expect(nearBottom.quadrant == .topRight)
        #expect(nearBottom.frame.minY == 100)

        // Near bottom-right corner flips to top-left.
        let nearCorner = SelectionLoupeLayout.place(
            pointer: CGPoint(x: 1140, y: 60),
            in: bounds,
            loupeSize: size
        )
        #expect(nearCorner.quadrant == .topLeft)
        #expect(nearCorner.frame.maxX <= bounds.maxX - 10)
        #expect(nearCorner.frame.minY >= bounds.minY + 10)

        // When bottom-right collides with the size badge, pick another clear quadrant.
        let badgeInBottomRight = CGRect(x: 415, y: 380, width: 120, height: 24)
        let avoiding = SelectionLoupeLayout.place(
            pointer: CGPoint(x: 400, y: 500),
            in: bounds,
            loupeSize: size,
            avoiding: badgeInBottomRight
        )
        #expect(avoiding.quadrant == .bottomLeft)
        #expect(!avoiding.frame.intersects(badgeInBottomRight))
    }

    @Test func testSelectionLoupeCropPlanCentersPixelAndClampsCorners() throws {
        // 2x Retina display: 500x400 pt -> 1000x800 px.
        let displaySize = CGSize(width: 500, height: 400)

        // Interior point (200, 300) in bottom-left AppKit coords -> (400, 200) in top-left pixels.
        let center = try #require(SelectionLoupeLayout.cropPlan(
            localPointer: CGPoint(x: 200, y: 300),
            displaySize: displaySize,
            imageWidth: 1000,
            imageHeight: 800
        ))
        #expect(center.samplePixelX == 400)
        #expect(center.samplePixelY == 200)
        #expect(center.sourceRect == CGRect(x: 383, y: 188, width: 35, height: 25))
        #expect(center.contentFrame == CGRect(x: 0, y: 0, width: 140, height: 100))
        #expect(center.displayX == 200)
        #expect(center.displayY == 100)

        // Top-left corner (0, 400) -> pixel (0, 0). Clamped crop shifts into right/bottom of viewport
        // so pixel (0, 0) lands squarely under the center reticle [68, 72) x [48, 52).
        let topLeft = try #require(SelectionLoupeLayout.cropPlan(
            localPointer: CGPoint(x: 0, y: 400),
            displaySize: displaySize,
            imageWidth: 1000,
            imageHeight: 800
        ))
        #expect(topLeft.samplePixelX == 0)
        #expect(topLeft.samplePixelY == 0)
        #expect(topLeft.sourceRect == CGRect(x: 0, y: 0, width: 18, height: 13))
        #expect(topLeft.contentFrame == CGRect(x: 68, y: 0, width: 72, height: 52))

        // Bottom-right corner (500, 0) -> pixel (999, 799).
        let bottomRight = try #require(SelectionLoupeLayout.cropPlan(
            localPointer: CGPoint(x: 500, y: 0),
            displaySize: displaySize,
            imageWidth: 1000,
            imageHeight: 800
        ))
        #expect(bottomRight.samplePixelX == 999)
        #expect(bottomRight.samplePixelY == 799)
        #expect(bottomRight.sourceRect == CGRect(x: 982, y: 787, width: 18, height: 13))
        #expect(bottomRight.contentFrame == CGRect(x: 0, y: 48, width: 72, height: 52))
    }

    @Test func testSelectionLoupeSamplesExactSRGBPixelColor() throws {
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: 20,
            height: 20,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: srgb,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(NSColor(srgbRed: 0.1, green: 0.2, blue: 0.3, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        // Paint terracotta #C96442 at top-left CGImage pixel (7, 4) -> CGContext y = 20 - 1 - 4 = 15.
        ctx.setFillColor(NSColor(srgbRed: 0xC9 / 255.0, green: 0x64 / 255.0, blue: 0x42 / 255.0, alpha: 1).cgColor)
        ctx.fill(CGRect(x: 7, y: 15, width: 1, height: 1))

        let image = try #require(ctx.makeImage())
        let color = try #require(SelectionLoupeLayout.sampleRGB(from: image, x: 7, y: 4))
        #expect(color == SelectionLoupeLayout.RGBColor(red: 0xC9, green: 0x64, blue: 0x42))
        #expect(color.hexString == "#C96442")
    }

    @Test func testOverlayLoupeVisibilityLifecycleAndMultiDisplayRouting() throws {
        let leftDisplay = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let rightDisplay = CGRect(x: 1000, y: 0, width: 1000, height: 800)
        let leftFrame = DisplayFrame(frame: leftDisplay, image: try makeTestImage(width: 2000, height: 1600))
        let rightFrame = DisplayFrame(frame: rightDisplay, image: try makeTestImage(width: 2000, height: 1600))
        let controller = OverlayWindowController(prepareUI: false)
        controller.seedForTesting(frames: [leftFrame, rightFrame])

        // Pre-selection aiming: loupe is active and follows hover across displays.
        #expect(controller.showsSelectionLoupe)
        controller.hover(at: CGPoint(x: 200, y: 300))
        #expect(controller.pointerLocation == CGPoint(x: 200, y: 300))
        #expect(controller.loupeDisplayFrame(for: CGPoint(x: 200, y: 300)) == leftDisplay)
        #expect(controller.loupeDisplayFrame(for: CGPoint(x: 1000, y: 300)) == rightDisplay)
        #expect(controller.loupeDisplayFrame(for: CGPoint(x: 2000, y: 800)) == rightDisplay)

        // Dragging to create a selection keeps the loupe visible.
        controller.begin(at: CGPoint(x: 100, y: 100))
        controller.drag(to: CGPoint(x: 400, y: 300))
        #expect(controller.showsSelectionLoupe)
        #expect(controller.pointerLocation == CGPoint(x: 400, y: 300))

        // Releasing hides the loupe so toolbar/review stay unobstructed.
        controller.end(at: CGPoint(x: 400, y: 300))
        #expect(!controller.selection.isNull)
        #expect(!controller.showsSelectionLoupe)

        // Moving the selection keeps the loupe hidden.
        controller.begin(at: CGPoint(x: 250, y: 200))
        controller.drag(to: CGPoint(x: 280, y: 220))
        #expect(!controller.showsSelectionLoupe)
        controller.end(at: CGPoint(x: 280, y: 220))

        // Grabbing a resize handle re-enables the loupe for pixel-accurate fine-tuning.
        let topRight = ResizeHandle.topRight.point(in: controller.selection)
        controller.begin(at: topRight)
        controller.drag(to: CGPoint(x: topRight.x + 12, y: topRight.y + 8))
        #expect(controller.showsSelectionLoupe)
        controller.end(at: CGPoint(x: topRight.x + 12, y: topRight.y + 8))
        #expect(!controller.showsSelectionLoupe)

        // Drawing an annotation does not show the selection loupe.
        controller.tool = .rectangle
        controller.begin(at: CGPoint(x: 180, y: 180))
        controller.drag(to: CGPoint(x: 260, y: 240))
        #expect(!controller.showsSelectionLoupe)
        controller.end(at: CGPoint(x: 260, y: 240))

        // CanvasView renders and hides the loupe cleanly according to coordinator state.
        let canvas = CanvasView(frame: CGRect(origin: .zero, size: leftDisplay.size))
        canvas.displayFrame = leftDisplay
        canvas.image = leftFrame.image
        canvas.coordinator = controller
        canvas.refresh()
        #expect(canvas.loupeView.isHidden)

        // Clearing selection via cancel hides everything and drops pointerLocation.
        controller.cancel()
        #expect(!controller.showsSelectionLoupe)
        #expect(controller.pointerLocation == nil)
    }

    // MARK: - Last capture selection shortcut & persistence

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "com.supertools.tests.lastSelection.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test func testLastSelectionPersistsAcrossLaunchesAndRestoresWithinDesktop() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let frame = DisplayFrame(frame: display, image: try makeTestImage(width: 2000, height: 1600))

        // First capture confirms a selection and persists it.
        let first = OverlayWindowController(prepareUI: false, defaults: defaults)
        let capturedRect = CGRect(x: 120, y: 140, width: 320, height: 220)
        var capturedCount = 0
        first.onCapture = { _, _ in capturedCount += 1 }
        first.seedForTesting(frames: [frame], selection: capturedRect)
        first.confirm(textOnly: false)
        #expect(capturedCount == 1)
        #expect(first.lastSelection == capturedRect)

        // Cancelling a subsequent capture must not erase the persisted rect.
        first.seedForTesting(frames: [frame], selection: CGRect(x: 10, y: 10, width: 50, height: 50))
        first.cancel()
        #expect(first.lastSelection == capturedRect)

        // A fresh controller (simulating app relaunch) loads and restores the saved rect.
        let relaunched = OverlayWindowController(prepareUI: false, defaults: defaults)
        relaunched.seedForTesting(frames: [frame])
        #expect(relaunched.hasLastSelection)
        #expect(relaunched.preSelectionHintText.contains("⇧R 上次位置"))
        #expect(relaunched.handleLastSelectionKey())
        #expect(relaunched.selection == capturedRect)
        #expect(relaunched.tool == .selection)

        // When the desktop shrinks, restoring clamps to the visible desktop intersection.
        let smallerDisplay = CGRect(x: 0, y: 0, width: 300, height: 250)
        let smallerFrame = DisplayFrame(frame: smallerDisplay, image: try makeTestImage(width: 600, height: 500))
        let clampedController = OverlayWindowController(prepareUI: false, defaults: defaults)
        clampedController.seedForTesting(frames: [smallerFrame])
        #expect(clampedController.restoreLastSelection())
        #expect(clampedController.selection == CGRect(x: 120, y: 140, width: 180, height: 110))

        // When the saved rect is completely off the current desktop (e.g. disconnected display), ignore safely.
        let detachedDisplay = CGRect(x: 2000, y: 0, width: 1000, height: 800)
        let detachedFrame = DisplayFrame(frame: detachedDisplay, image: try makeTestImage(width: 2000, height: 1600))
        let detachedController = OverlayWindowController(prepareUI: false, defaults: defaults)
        detachedController.seedForTesting(frames: [detachedFrame])
        #expect(!detachedController.hasLastSelection)
        #expect(!detachedController.restoreLastSelection())
        #expect(detachedController.selection.isNull)
    }

    private func press(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = [],
                       on canvas: CanvasView) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        canvas.keyDown(with: event)
    }

    @Test func testShiftRRestoresRepeatedlyAndTakesPrecedenceOverFullScreenHover() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let display = CGRect(x: 0, y: 0, width: 200, height: 200)
        let frame = DisplayFrame(frame: display, image: try makeTestImage())
        let previous = CGRect(x: 25, y: 30, width: 120, height: 80)
        let controller = OverlayWindowController(prepareUI: false, defaults: defaults)
        controller.seedForTesting(frames: [frame], selection: previous)
        controller.confirm(textOnly: false)
        #expect(controller.sessionKeyBindings.isEmpty)
        controller.seedForTesting(frames: [frame], windowTargets: [display])
        let canvas = CanvasView(frame: display)
        canvas.coordinator = controller
        controller.hover(at: CGPoint(x: 50, y: 50))
        #expect(controller.hoverWindow == display)
        let bindings = controller.sessionKeyBindings.filter { $0.action == .lastSelection }
        #expect(bindings.count == 1)
        #expect(bindings.first?.keyCode == 15)
        #expect(bindings.first?.modifiers == 512)
        try press(15, "r", on: canvas)
        #expect(controller.selection.isNull)
        #expect(controller.tool == .rectangle)
        try press(15, "R", .shift, on: canvas)
        #expect(controller.selection == previous)
        #expect(controller.hoverWindow.isNull)
        controller.tool = .selection
        controller.begin(at: CGPoint(x: 75, y: 60))
        controller.end(at: CGPoint(x: 85, y: 70))
        let moved = previous.offsetBy(dx: 10, dy: 10)
        #expect(controller.selection == moved)
        try press(15, "r", on: canvas)
        #expect(controller.selection == moved)
        #expect(controller.tool == .rectangle)
        try press(15, "R", .shift, on: canvas)
        #expect(controller.selection == previous)
        try press(6, "z", .command, on: canvas)
        #expect(controller.selection == moved)
        try press(15, "R", .shift, on: canvas)
        var result: CGImage?
        controller.onCapture = { image, _ in result = image }
        try press(49, " ", on: canvas)
        #expect(result?.width == 120)
        #expect(result?.height == 80)
        #expect(!controller.isPresented)
        #expect(controller.sessionKeyBindings.isEmpty)
    }

    @Test func testRestoreKeepsMarksAndUndoOrderAndCopiesRedactedPixels() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let display = CGRect(x: 0, y: 0, width: 200, height: 200)
        let frame = DisplayFrame(frame: display, image: try makeTestImage())
        let controller = OverlayWindowController(prepareUI: false, defaults: defaults)
        let previous = CGRect(x: 10, y: 10, width: 160, height: 160)
        controller.seedForTesting(frames: [frame], selection: previous)
        controller.confirm(textOnly: false)
        controller.seedForTesting(frames: [frame], selection: display)
        controller.tool = .rectangle
        controller.begin(at: CGPoint(x: 100, y: 80))
        controller.end(at: CGPoint(x: 150, y: 140))
        controller.tool = .mosaic
        controller.begin(at: CGPoint(x: 30, y: 30))
        controller.drag(to: CGPoint(x: 94, y: 94))
        // Restore during the stroke, then release the mouse and repeat.
        #expect(controller.handleLastSelectionKey())
        controller.end(at: CGPoint(x: 180, y: 180))
        let marks = controller.annotations
        #expect(marks.map(\.kind) == [.rectangle, .mosaic])
        #expect(marks.last?.rect == CGRect(x: 30, y: 30, width: 64, height: 64))
        #expect(controller.handleLastSelectionKey())
        #expect(controller.selection == previous)
        #expect(controller.annotations.map(\.rect) == marks.map(\.rect))
        #expect(controller.tool == .mosaic)
        controller.begin(at: CGPoint(x: 120, y: 120))
        controller.end(at: CGPoint(x: 140, y: 140))
        controller.undo()
        #expect(controller.selection == previous)
        #expect(controller.annotations.count == 2)
        controller.undo()
        #expect(controller.selection == display)
        #expect(controller.annotations.map(\.rect) == marks.map(\.rect))
        #expect(controller.handleLastSelectionKey())
        #expect(controller.handleLastSelectionKey())
        var result: CGImage?
        controller.onCapture = { image, _ in result = image }
        controller.confirm(textOnly: false)
        let image = try #require(result)
        let data = try #require(image.dataProvider?.data)
        let pixels = try #require(CFDataGetBytePtr(data))
        // The unredacted test pattern changes every row. Sample two rows in
        // the same 16-pixel cell, inside the restored crop's mosaic.
        let offset = 80 * image.bytesPerRow + 25 * 4
        #expect(pixels[offset] == pixels[offset + image.bytesPerRow])
    }

    @Test func testRestoreBindingsRespectReservedActionsAndCustomBareR() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let display = CGRect(x: 0, y: 0, width: 200, height: 200)
        let frame = DisplayFrame(frame: display, image: try makeTestImage())
        let controller = OverlayWindowController(prepareUI: false, defaults: defaults)
        controller.seedForTesting(frames: [frame], selection: display)
        controller.confirm(textOnly: false)
        controller.seedForTesting(frames: [frame])
        let canvas = CanvasView(frame: display)
        canvas.coordinator = controller
        for (code, modifiers) in [(1, 256), (6, 256), (8, 256), (36, 512), (76, 512),
                                  (49, 0), (36, 0), (76, 0), (46, 0), (37, 0), (9, 0),
                                  (35, 0), (17, 0), (46, 512), (18, 0), (33, 0), (123, 0)] {
            controller.lastSelectionKey = ActionKey(keyCode: code, modifiers: modifiers)
            #expect(!controller.sessionKeyBindings.contains { $0.action == .lastSelection })
            #expect(!controller.handleLastSelectionKey())
        }
        controller.lastSelectionKey = ActionKey(keyCode: 46, modifiers: 512)
        try press(46, "M", .shift, on: canvas)
        #expect(controller.tool == .mosaic)
        #expect(controller.selection.isNull)
        controller.lastSelectionKey = .rectangleKey
        try press(15, "r", on: canvas)
        #expect(controller.selection == display)
        let current = CGRect(x: 20, y: 20, width: 120, height: 120)
        controller.selection = current
        try press(15, "r", on: canvas)
        #expect(controller.tool == .rectangle)
        #expect(controller.selection == current)
        controller.lastSelectionKey = ActionKey(keyCode: 48, modifiers: 0)
        try press(48, "\t", on: canvas)
        #expect(controller.selection == display)
        controller.undo()
        #expect(controller.selection == current)
        try press(53, "\u{1b}", on: canvas)
        #expect(!controller.isPresented)
        #expect(OverlayWindowController.storedLastSelection(defaults: defaults) == display)
    }

    @Test func testRestoreClipsToRealDisplaysAndIgnoresGapWithoutChangingSelection() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let left = CGRect(x: -120, y: 0, width: 100, height: 100)
        let right = CGRect(x: 20, y: 0, width: 100, height: 100)
        let gap = CGRect(x: -20, y: 10, width: 40, height: 70)
        let image = try makeTestImage(width: 100, height: 100)
        let controller = OverlayWindowController(prepareUI: false, defaults: defaults)
        controller.seedForTesting(frames: [DisplayFrame(frame: gap, image: image)], selection: gap)
        controller.confirm(textOnly: false)
        controller.seedForTesting(frames: [DisplayFrame(frame: left, image: image),
                                           DisplayFrame(frame: right, image: image)], selection: left)
        #expect(!controller.hasLastSelection)
        #expect(!controller.handleLastSelectionKey())
        #expect(controller.selection == left)
        #expect(!controller.canUndo)
        let across = CGRect(x: -45, y: 10, width: 115, height: 70)
        #expect(SelectionGeometry.restored(across, on: [left, right]) == across.intersection(right))
        let adjacent = left.offsetBy(dx: 40, dy: 0)
        #expect(SelectionGeometry.restored(across, on: [adjacent, right]) == across)
        #expect(SelectionGeometry.restored(across, on: [adjacent.offsetBy(dx: 0, dy: 60), right])
                == across.intersection(right))
    }
}
