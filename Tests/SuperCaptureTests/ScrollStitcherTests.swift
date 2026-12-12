import CoreGraphics
import Foundation
import Testing
@testable import SuperCapture

struct ScrollStitcherTests {
    /// Deterministic pseudo-random page content: every row is generated from
    /// its own LCG seed, so a row matches another row only at the true offset.
    private func content(width: Int, height: Int, seedBase: UInt32 = 0) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height)
        for row in 0..<height {
            var state = (UInt32(row) &+ seedBase) &* 2_654_435_761 &+ 2_246_822_519
            for col in 0..<width {
                state = state &* 1_664_525 &+ 1_013_904_223
                pixels[row * width + col] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        return pixels
    }

    private func frame(from content: [UInt8], width: Int, height: Int, startRow: Int) -> GrayFrame {
        let slice = Array(content[(startRow * width)..<((startRow + height) * width)])
        return GrayFrame(width: width, height: height, pixels: slice)
    }

    @Test func testDetectsDownwardScroll() {
        let width = 160, frameHeight = 300
        let page = content(width: width, height: 900)
        let previous = frame(from: page, width: width, height: frameHeight, startRow: 100)
        let current = frame(from: page, width: width, height: frameHeight, startRow: 237)
        #expect(ScrollStitcher.verticalOffset(previous: previous, current: current) == 137)
    }

    @Test func testDetectsUpwardScroll() {
        let width = 160, frameHeight = 300
        let page = content(width: width, height: 900)
        let previous = frame(from: page, width: width, height: frameHeight, startRow: 300)
        let current = frame(from: page, width: width, height: frameHeight, startRow: 236)
        #expect(ScrollStitcher.verticalOffset(previous: previous, current: current) == -64)
    }

    @Test func testIdenticalFramesReportZero() {
        let width = 160, frameHeight = 300
        let page = content(width: width, height: 900)
        let frame = frame(from: page, width: width, height: frameHeight, startRow: 42)
        #expect(ScrollStitcher.verticalOffset(previous: frame, current: frame) == 0)
        #expect(ScrollStitcher.meanAbsoluteDifference(frame, frame) == 0)
    }

    @Test func testUnrelatedFramesReportNil() {
        let width = 160, frameHeight = 300
        let first = frame(from: content(width: width, height: frameHeight, seedBase: 7),
                          width: width, height: frameHeight, startRow: 0)
        let second = frame(from: content(width: width, height: frameHeight, seedBase: 999_331),
                           width: width, height: frameHeight, startRow: 0)
        #expect(ScrollStitcher.verticalOffset(previous: first, current: second) == nil)
    }

    @Test func testSizeMismatchReportsNil() {
        let small = GrayFrame(width: 160, height: 300, pixels: [UInt8](repeating: 3, count: 160 * 300))
        let large = GrayFrame(width: 160, height: 301, pixels: [UInt8](repeating: 3, count: 160 * 301))
        #expect(ScrollStitcher.verticalOffset(previous: small, current: large) == nil)
    }

    /// Text-like page: white background, dark glyph runs on a fixed line
    /// pitch, lightly blurred vertically the way rendered text is. Unlike
    /// the noise page above, rows repeat structurally (same pitch, similar
    /// density) — what real articles and chat logs actually look like.
    private func textPage(width: Int, height: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 255, count: width * height)
        var line = 0
        var y = 24
        while y + 11 < height {
            var state = UInt32(line &+ 1) &* 2_654_435_761 &+ 2_246_822_519
            func next() -> UInt32 {
                state = state &* 1_664_525 &+ 1_013_904_223
                return state >> 24
            }
            var x = Int(next() % 12)
            while x < width - 16 {
                let segment = 10 + Int(next() % 30)
                for row in y..<(y + 11) {
                    for col in x..<min(x + segment, width) where next() % 5 != 0 {
                        pixels[row * width + col] = UInt8(30 + next() % 80)
                    }
                }
                x += segment + 5 + Int(next() % 12)
            }
            y += 30
            line += 1
        }
        // One vertical 3-tap blur pass, mimicking anti-aliased text edges.
        var blurred = pixels
        for row in 1..<(height - 1) {
            for col in 0..<width {
                let i = row * width + col
                blurred[i] = UInt8((Int(pixels[i - width]) + 2 * Int(pixels[i]) + Int(pixels[i + width])) / 4)
            }
        }
        return blurred
    }

    private func blended(_ a: GrayFrame, _ b: GrayFrame) -> GrayFrame {
        GrayFrame(width: a.width, height: a.height,
                  pixels: zip(a.pixels, b.pixels).map { UInt8((Int($0) + Int($1)) / 2) })
    }

    @Test func testTextLikePageScrollsDown() {
        let width = 160, frameHeight = 300
        let page = textPage(width: width, height: 900)
        let previous = frame(from: page, width: width, height: frameHeight, startRow: 100)
        let current = frame(from: page, width: width, height: frameHeight, startRow: 190)
        #expect(ScrollStitcher.verticalOffset(previous: previous, current: current) == 90)
    }

    @Test func testHalfPixelOffsetStillStitches() {
        let width = 160, frameHeight = 300
        let page = textPage(width: width, height: 900)
        let previous = frame(from: page, width: width, height: frameHeight, startRow: 100)
        let at60 = frame(from: page, width: width, height: frameHeight, startRow: 160)
        let at61 = frame(from: page, width: width, height: frameHeight, startRow: 161)
        // Content resting half a pixel past the 60-row shift matches the 60
        // and 61 shifts almost equally well; the uniqueness gate used to
        // reject that outright, so no slice ever stitched.
        let dy = ScrollStitcher.verticalOffset(previous: previous, current: blended(at60, at61))
        #expect(dy == 60 || dy == 61)
    }

    /// Paints a sticky bar over the top `rows` rows: opaque (solid with a
    /// title block) or translucent (dimmed, horizontally smeared copy of the
    /// content underneath, like a frosted toolbar).
    private func withTopBar(_ frame: GrayFrame, rows: Int, translucent: Bool) -> GrayFrame {
        var pixels = frame.pixels
        let width = frame.width
        for row in 0..<rows {
            let base = row * width
            for col in 0..<width {
                if translucent {
                    var sum = 0
                    for dx in -3...3 { sum += Int(frame.pixels[base + min(max(col + dx, 0), width - 1)]) }
                    pixels[base + col] = UInt8(sum / 7 * 6 / 10 + 60)
                } else {
                    pixels[base + col] = (row > 8 && row < 20 && col > 10 && col < 90) ? 230 : 40
                }
            }
        }
        return GrayFrame(width: width, height: frame.height, pixels: pixels)
    }

    @Test func testStickyHeaderDoesNotBlockLargeScroll() {
        let width = 160, frameHeight = 300
        let page = textPage(width: width, height: 900)
        let previous = withTopBar(frame(from: page, width: width, height: frameHeight, startRow: 100),
                                  rows: 40, translucent: false)
        let current = withTopBar(frame(from: page, width: width, height: frameHeight, startRow: 250),
                                 rows: 40, translucent: false)
        // A 150-row scroll pushed the old fixed middle band into the header
        // of `current`, so this pair never matched and the session stalled.
        let match = ScrollStitcher.match(previous: previous, current: current)
        #expect(match.dy == 150)
        #expect(match.fixedTop >= 40)
        // The header must not be painted over content captured earlier.
        #expect(match.paintTop >= 40)
    }

    @Test func testTranslucentHeaderIsNotPainted() {
        let width = 160, frameHeight = 300
        let page = textPage(width: width, height: 900)
        let previous = withTopBar(frame(from: page, width: width, height: frameHeight, startRow: 100),
                                  rows: 45, translucent: true)
        let current = withTopBar(frame(from: page, width: width, height: frameHeight, startRow: 220),
                                 rows: 45, translucent: true)
        let match = ScrollStitcher.match(previous: previous, current: current)
        #expect(match.dy == 120)
        #expect(match.paintTop >= 45)
        #expect(match.paintTop < 300 - 120)
    }

    @Test func testBlankMiddleDoesNotFakeAnOffset() {
        let width = 160, frameHeight = 300
        // Text, then a 200-row blank gap, then text again.
        var page = textPage(width: width, height: 900)
        for row in 300..<500 {
            for col in 0..<width { page[row * width + col] = 250 }
        }
        let previous = frame(from: page, width: width, height: frameHeight, startRow: 230)
        let current = frame(from: page, width: width, height: frameHeight, startRow: 300)
        // The old middle band sat entirely on the blank gap in both frames,
        // scored a perfect 0 at the wrong shift and dropped a slice silently.
        let dy = ScrollStitcher.verticalOffset(previous: previous, current: current)
        #expect(dy == 70)
    }

    @Test func testFullyBlankFramesNeverMatchAShift() {
        let width = 160, frameHeight = 300
        var top = [UInt8](repeating: 250, count: width * frameHeight)
        var bottom = top
        for col in 0..<width { top[col] = 0; bottom[(frameHeight - 1) * width + col] = 0 }
        let dy = ScrollStitcher.verticalOffset(previous: GrayFrame(width: width, height: frameHeight, pixels: top),
                                               current: GrayFrame(width: width, height: frameHeight, pixels: bottom))
        #expect(dy == nil)
    }

    @Test func testLayoutSkipsHeaderWhenAppendingBelow() {
        let plan = ScrollStitcher.layout(canvasTop: 0, canvasHeight: 300, lastFrameTop: 0,
                                         frameHeight: 300, dy: 120, paintTop: 40)
        #expect(plan == ScrollStitcher.Layout(keptCanvasHeight: 300, canvasTop: 0, canvasHeight: 420,
                                              frameTop: 120, frameSourceTop: 40, direction: 1))
    }

    @Test func testLayoutNeverLeavesAGap() {
        // A skipped top band larger than the overlap would leave rows empty;
        // it is clamped to the part the old canvas already covers.
        let plan = ScrollStitcher.layout(canvasTop: 0, canvasHeight: 300, lastFrameTop: 0,
                                         frameHeight: 300, dy: 280, paintTop: 90)
        #expect(plan.frameSourceTop == 20)
        #expect(plan.canvasHeight == 580)
    }

    @Test func testLayoutScrollBackTrimsAndKeepsHeaderOff() {
        // Canvas covers rows 0..<700, last frame at 400; scroll back up 150.
        let plan = ScrollStitcher.layout(canvasTop: 0, canvasHeight: 700, lastFrameTop: 400,
                                         frameHeight: 300, dy: -150, paintTop: 40)
        #expect(plan == ScrollStitcher.Layout(keptCanvasHeight: 550, canvasTop: 0, canvasHeight: 550,
                                              frameTop: 250, frameSourceTop: 40, direction: 1))
    }

    @Test func testLayoutAboveCanvasPaintsWholeFrame() {
        let plan = ScrollStitcher.layout(canvasTop: 0, canvasHeight: 300, lastFrameTop: 0,
                                         frameHeight: 300, dy: -100, paintTop: 40)
        // The first move is upward, so this is an upward capture: nothing is
        // trimmed and the frame, header included, extends the canvas upward.
        #expect(plan == ScrollStitcher.Layout(keptCanvasHeight: 300, canvasTop: -100, canvasHeight: 400,
                                              frameTop: -100, frameSourceTop: 0, direction: -1))
    }

    @Test func testUpwardCaptureKeepsGrowing() {
        // Scrolling up from the start, frame after frame. Every upward move
        // used to trim the bottom by as much as it added on top, so the canvas
        // stayed one frame tall for the whole session.
        var canvasTop = 0, canvasHeight = 300, lastFrameTop = 0, direction = 0
        for _ in 0..<5 {
            let plan = ScrollStitcher.layout(canvasTop: canvasTop, canvasHeight: canvasHeight,
                                             lastFrameTop: lastFrameTop, frameHeight: 300, dy: -90,
                                             paintTop: 0, paintBottom: 50, direction: direction)
            canvasTop = plan.canvasTop
            canvasHeight = plan.canvasHeight
            lastFrameTop = plan.frameTop
            direction = plan.direction
            // The input box at the bottom of each new frame is not painted
            // over the messages captured before it.
            #expect(plan.frameSourceBottom == 50)
        }
        #expect(direction == -1)
        #expect(canvasTop == -450)
        #expect(canvasHeight == 750)
    }

    @Test func testUpwardCaptureUndoesOvershootFromTheTop() {
        // Upward capture at rows -300..<300; scrolling back down 100 trims the
        // top 100 rows instead of the bottom.
        let plan = ScrollStitcher.layout(canvasTop: -300, canvasHeight: 600, lastFrameTop: -300,
                                         frameHeight: 300, dy: 100, paintTop: 0, paintBottom: 0, direction: -1)
        #expect(plan == ScrollStitcher.Layout(keptCanvasTop: 100, keptCanvasHeight: 500, canvasTop: -200,
                                              canvasHeight: 500, frameTop: -200, frameSourceTop: 0,
                                              frameSourceBottom: 0, direction: -1))
    }

    @Test func testSmallJitterDoesNotSetTheDirection() {
        let plan = ScrollStitcher.layout(canvasTop: 0, canvasHeight: 300, lastFrameTop: 0,
                                         frameHeight: 300, dy: -4, paintTop: 0)
        #expect(plan.direction == 0)
        #expect(plan.keptCanvasHeight == 300)
        #expect(plan.canvasHeight == 304)
    }

    /// Chat-like page: alternating left and right bubbles of the same few
    /// heights, each holding a line or two of distinct text. Rows repeat
    /// structurally everywhere except in the text.
    private func chatPage(width: Int, height: Int, identicalText: Bool = false) -> [UInt8] {
        var pixels = [UInt8](repeating: 245, count: width * height)
        var y = 0
        var index = 0
        while y < height {
            let bubble = index % 3 == 0 ? 96 : 64
            let left = index % 2 == 0
            let x0 = left ? width / 8 : width * 3 / 8
            let x1 = left ? width * 5 / 8 : width * 7 / 8
            var state = UInt32(identicalText ? 7 : index &+ 1) &* 2_654_435_761 &+ 2_246_822_519
            func next() -> UInt32 {
                state = state &* 1_664_525 &+ 1_013_904_223
                return state >> 24
            }
            for row in (y + 8)..<min(y + bubble - 8, height) {
                let textRow = (row - y - 14) % 32 < 12 && row - y >= 14
                for col in x0..<x1 {
                    var value: UInt8 = left ? 255 : 150
                    if textRow, col > x0 + 8, col < x1 - 8, next() % 3 == 0 { value = UInt8(20 + next() % 90) }
                    pixels[row * width + col] = value
                }
                let avatar = left ? (width / 32)..<(width / 10) : (width * 9 / 10)..<(width * 31 / 32)
                for col in avatar { pixels[row * width + col] = 120 }
            }
            y += bubble
            index += 1
        }
        return pixels
    }

    @Test func testChatBubblesMatchTheTrueShiftOnly() {
        let width = 240, frameHeight = 300
        let page = chatPage(width: width, height: 1200)
        for (start, dy) in [(100, 120), (400, 40), (700, -132), (500, -64)] {
            let previous = frame(from: page, width: width, height: frameHeight, startRow: start)
            let current = frame(from: page, width: width, height: frameHeight, startRow: start + dy)
            // The old matcher accepted the wrong bubble whenever two shifts
            // scored within a few levels of each other.
            #expect(ScrollStitcher.verticalOffset(previous: previous, current: current) == dy)
        }
    }

    /// Group-chat page: every message starts with its sender's avatar and
    /// name row, identical for every message from that sender (runs of three
    /// and two), followed by a bubble of one to three lines of distinct text.
    private func groupChatPage(width: Int, height: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 245, count: width * height)
        var y = 0
        var index = 0
        while y < height {
            let sender = index % 5 < 3 ? 0 : 1
            let lines = 1 + (index * 5) % 3
            let bubble = 20 * lines + 12
            let (rowFactor, colFactor) = sender == 0 ? (7, 3) : (11, 5)
            for row in stride(from: y, to: min(y + 36, height), by: 1) {
                for col in 8..<32 {
                    pixels[row * width + col] = UInt8(((row - y) * rowFactor + col * colFactor) % 200 + 30)
                }
            }
            for row in stride(from: y + 2, to: min(y + 12, height), by: 1) {
                for col in 44..<100 where (col * 13 + (row - y) * (3 + sender * 4)) % 5 == 0 {
                    pixels[row * width + col] = 60
                }
            }
            var state = UInt32(truncatingIfNeeded: index + 1) &* 2_654_435_761 &+ 2_246_822_519
            func next() -> Int {
                state = state &* 1_664_525 &+ 1_013_904_223
                return Int(state >> 24)
            }
            let right = width - 20 - (index * 37) % 60
            for row in stride(from: y + 18, to: min(y + 18 + bubble, height), by: 1) {
                let line = row - y - 24
                let textRow = line >= 0 && line % 20 < 10 && line / 20 < lines
                for col in 44..<right {
                    var value = 236
                    if textRow, col > 50, col < right - 6, next() % 3 == 0 { value = 40 + next() % 120 }
                    pixels[row * width + col] = UInt8(value)
                }
            }
            y += 18 + bubble + 16
            index += 1
        }
        return pixels
    }

    // Exercise the color-to-gray conversion and compositing together. Both
    // longer sequences undo an overshoot before continuing in the same direction.
    @Test(arguments: [
        [0, 84], [84, 0],
        [0, 84, 160, 112, 240, 300, 420],
        [420, 300, 240, 288, 160, 84, 0]
    ])
    func testStitchedImagePreservesEveryRow(starts: [Int]) throws {
        let width = 544, height = 720, frameHeight = 300
        let chat = groupChatPage(width: width, height: height)
        let context = try #require(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: width * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        for (index, value) in chat.enumerated() {
            pixels[index * 4] = value
            pixels[index * 4 + 1] = value
            pixels[index * 4 + 2] = value
            pixels[index * 4 + 3] = 255
        }
        // Tag even blank rows so a repeated strip cannot hide a missing one.
        for row in 0..<height {
            pixels[row * width * 4] = UInt8(truncatingIfNeeded: row)
            pixels[row * width * 4 + 1] = UInt8(row >> 8)
        }
        let page = try #require(context.makeImage())
        let original = try #require(page.dataProvider?.data) as Data
        var state = ScrollCaptureController.StitchState()
        for start in starts {
            let frame = try #require(page.cropping(to: CGRect(x: 0, y: start, width: width, height: frameHeight)))
            guard case .updated(let next, _, _) = ScrollCaptureController.stitch(state, frame: frame) else {
                Issue.record("Failed to stitch frame at row \(start)")
                return
            }
            state = next
            guard start != starts[0] else { continue }

            let result = try #require(state.canvasImage)
            let actual = try #require(result.dataProvider?.data) as Data
            let top = min(starts[0], start)
            try #require(result.height == frameHeight + abs(start - starts[0]))
            let mismatch = (0..<result.height).first { row in
                let source = (top + row) * page.bytesPerRow
                let output = row * result.bytesPerRow
                return actual[output..<(output + width * 4)] != original[source..<(source + width * 4)]
            }
            #expect(mismatch == nil, "Incorrect image after scrolling to row \(start)")
        }
    }

    @Test func testFastScrollInAGroupChatNeverJoinsTheWrongMessage() {
        // After a scroll faster than the overlap, a thin band of one sender's
        // avatar and name rows lined up with another of their messages and
        // was accepted, stitching a stretch of the chat in twice.
        let width = 240, frameHeight = 300
        let page = groupChatPage(width: width, height: 1600)
        var matched = 0
        for start in stride(from: 0, to: 1300, by: 260) {
            for next in stride(from: 0, to: 1300, by: 110) {
                let previous = frame(from: page, width: width, height: frameHeight, startRow: start)
                let current = frame(from: page, width: width, height: frameHeight, startRow: next)
                guard let dy = ScrollStitcher.verticalOffset(previous: previous, current: current) else { continue }
                #expect(dy == next - start, "start \(start) next \(next) matched \(dy)")
                if dy == next - start { matched += 1 }
            }
        }
        // Real overlaps still match.
        #expect(matched >= 15)
    }

    @Test func testBandThatRepeatsInsideTheFrameIsAmbiguous() {
        // Rows 10, 20 and 30 of a frame whose content repeats every 10 rows.
        var pixels = [UInt8](repeating: 0, count: 64 * 60)
        for row in 0..<60 {
            for col in 0..<64 { pixels[row * 64 + col] = UInt8((row % 10) * 20 + col % 3) }
        }
        let cols = Array(stride(from: 0, to: 64, by: 2))
        #expect(ScrollStitcher.bandRepeats(pixels, width: 64, rows: [10, 13, 20, 26, 30], cols: cols,
                                           bodyTop: 0, bodyBottom: 60, limit: 0.5))
        var unique = pixels
        for row in 0..<60 {
            for col in 0..<64 { unique[row * 64 + col] = UInt8((row * 37 + col * 11) % 251) }
        }
        #expect(!ScrollStitcher.bandRepeats(unique, width: 64, rows: [10, 13, 20, 26, 30], cols: cols,
                                            bodyTop: 0, bodyBottom: 60, limit: 0.5))
    }

    @Test func testIdenticalRepeatsAreRejectedNotGuessed() {
        let width = 240, frameHeight = 300
        let page = chatPage(width: width, height: 1200, identicalText: true)
        let previous = frame(from: page, width: width, height: frameHeight, startRow: 192)
        let current = frame(from: page, width: width, height: frameHeight, startRow: 192 + 64)
        // Every bubble pair repeats exactly, so no shift is trustworthy; the
        // only wrong answer is a confident wrong number.
        let dy = ScrollStitcher.verticalOffset(previous: previous, current: current)
        #expect(dy == nil || dy == 64)
    }
}
