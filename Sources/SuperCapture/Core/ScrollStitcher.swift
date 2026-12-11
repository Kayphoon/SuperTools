import Foundation

/// One frame of a scroll-capture region reduced to 8-bit grayscale rows
/// (top row first, row-major). Used only for offset detection between
/// consecutive frames; the color frames themselves are composited by the
/// capture session, never by this type.
public struct GrayFrame: Equatable {
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(width > 0 && height > 0 && pixels.count == width * height,
                     "GrayFrame pixel count must equal width * height")
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

/// Pure vertical-overlap matching for manual scroll capture.
///
/// The user scrolls the target window by hand; the session photographs the
/// region several times per second and asks here how far the content moved
/// between two photographs.
///
/// Real pages are not a uniform scrolling strip, so matching works in three
/// steps:
/// 1. **Fixed bars.** Rows at the top and bottom that are pixel-identical at
///    the same position in both frames (a sticky header, toolbar or footer)
///    did not scroll; they are left out of matching entirely. Before this,
///    a sticky header landed inside the compared rows on any scroll larger
///    than about a quarter of the region, every such frame failed to match,
///    and the session stopped growing for good.
/// 2. **Textured rows only.** Sample rows are taken from the whole scrolling
///    body, but only rows that actually carry detail. Blank rows match every
///    shift equally; a fixed band in the middle of the frame that happened to
///    fall on whitespace used to "match" a wrong offset with a perfect score
///    and silently drop or repeat a slice of the page.
/// 3. **Robust, unique minimum.** Each shift is scored by the mean absolute
///    difference of its best nine tenths of sample rows (so a few rows under
///    a translucent bar or an animation cannot sink the true shift), and the
///    winner must beat every shift that is not its immediate neighbour by a
///    clear margin. Discarding more rows than that hurts repetitive layouts
///    such as chat bubbles and lists: there the only rows that tell two
///    bubbles apart are their few text rows, and a trimmed mean that drops
///    them sees every bubble as the same and can no longer pick one. Immediate neighbours are excluded from
///    that comparison because live scrolling routinely leaves content between
///    two pixel rows, where the shifts on either side match almost equally.
public enum ScrollStitcher {
    /// Full outcome of an offset search: the accepted shift (nil when no
    /// alignment is reliable) plus the winning and runner-up scores, so a
    /// caller can log *why* a pair of frames did or did not stitch.
    public struct Match {
        public let dy: Int?
        public let bestScore: Double
        public let runnerUpScore: Double
        /// Rows at the top of both frames that did not move (sticky header).
        public let fixedTop: Int
        /// Rows at the bottom of both frames that did not move (sticky footer).
        public let fixedBottom: Int
        /// Leading rows of `current` that must not be painted over content
        /// already captured: the fixed header, or rows at the top that do not
        /// agree with `previous` at the found shift (a translucent bar).
        public let paintTop: Int
        /// Trailing rows of `current` that must not be painted over content
        /// already captured: the fixed footer (a chat input box, a toolbar),
        /// or rows at the bottom that disagree with `previous` at the shift.
        public let paintBottom: Int

        public init(dy: Int?, bestScore: Double, runnerUpScore: Double,
                    fixedTop: Int = 0, fixedBottom: Int = 0, paintTop: Int = 0, paintBottom: Int = 0) {
            self.dy = dy
            self.bestScore = bestScore
            self.runnerUpScore = runnerUpScore
            self.fixedTop = fixedTop
            self.fixedBottom = fixedBottom
            self.paintTop = paintTop
            self.paintBottom = paintBottom
        }
    }

    /// How far the content moved from `previous` to `current`, in pixels.
    ///
    /// A positive result means the user scrolled down: the content moved up
    /// inside the region, so `current` shows what sat `dy` pixels lower in
    /// `previous`. A negative result is an upward scroll. Returns 0 when the
    /// frames are effectively identical and nil when no alignment is reliable
    /// (blank region, unrelated frames, or a jump larger than the overlap).
    public static func verticalOffset(previous: GrayFrame, current: GrayFrame) -> Int? {
        match(previous: previous, current: current).dy
    }

    /// A row's mean difference at or below this counts as "unchanged".
    static let fixedRowTolerance = 1.0
    /// A sample row needs at least this much contrast to be used for matching.
    static let texturedRowRange = 24
    /// Per-row mean difference above which a top row counts as an overlay.
    static let overlayRowTolerance = 6.0

    public static func match(previous: GrayFrame, current: GrayFrame) -> Match {
        let rejected = Match(dy: nil, bestScore: .infinity, runnerUpScore: .infinity)
        guard previous.width == current.width, previous.height == current.height else { return rejected }
        let width = previous.width, height = previous.height
        guard width >= 8, height >= 40 else { return rejected }

        let colCount = min(120, width)
        var cols: [Int] = []
        cols.reserveCapacity(colCount)
        for index in 0..<colCount {
            cols.append(index * width / colCount)
        }
        let prev = previous.pixels, cur = current.pixels

        // Mean difference between row `a` of previous and row `b` of current
        // over the sampled columns.
        func rowDifference(_ a: Int, _ b: Int) -> Double {
            let baseA = a * width, baseB = b * width
            var sum = 0
            for col in cols {
                sum += abs(Int(prev[baseA + col]) - Int(cur[baseB + col]))
            }
            return Double(sum) / Double(colCount)
        }

        // 1. Fixed bars: rows identical at the same position in both frames.
        let barCap = height / 3
        var unchangedRows = 0
        var fixedTop = 0
        var fixedBottom = 0
        var sameRow = [Bool](repeating: false, count: height)
        for row in 0..<height where rowDifference(row, row) <= fixedRowTolerance {
            sameRow[row] = true
            unchangedRows += 1
        }
        if unchangedRows == height {
            return Match(dy: 0, bestScore: 0, runnerUpScore: .infinity)
        }
        while fixedTop < barCap, sameRow[fixedTop] { fixedTop += 1 }
        while fixedBottom < barCap, sameRow[height - 1 - fixedBottom] { fixedBottom += 1 }
        let bodyTop = fixedTop, bodyBottom = height - fixedBottom
        let bodyHeight = bodyBottom - bodyTop

        func reject(_ best: Double = .infinity, _ second: Double = .infinity) -> Match {
            Match(dy: nil, bestScore: best, runnerUpScore: second,
                  fixedTop: fixedTop, fixedBottom: fixedBottom, paintTop: fixedTop, paintBottom: fixedBottom)
        }

        // 2. Textured sample rows from the scrolling body of `previous`.
        var textured: [Int] = []
        for row in bodyTop..<bodyBottom {
            let base = row * width
            var low = 255, high = 0
            for col in cols {
                let value = Int(prev[base + col])
                low = min(low, value)
                high = max(high, value)
            }
            if high - low >= texturedRowRange { textured.append(row) }
        }
        guard textured.count >= 4 else { return reject() }
        let sampleCount = min(96, textured.count)
        var rows: [Int] = []
        rows.reserveCapacity(sampleCount)
        for index in 0..<sampleCount {
            rows.append(textured[index * textured.count / sampleCount])
        }

        // 3. Score every shift that keeps a real overlap inside the body.
        // A quarter of the body: thinner overlaps hold too few rows to tell
        // one chat message from the next.
        let minOverlap = max(24, bodyHeight / 4)
        let maxShift = bodyHeight - minOverlap
        guard maxShift >= 1 else { return reject() }
        let minValid = min(rows.count, max(6, rows.count / 8))
        var perRow = [Int](repeating: 0, count: rows.count)
        var scores = [Double](repeating: .infinity, count: 2 * maxShift + 1)
        for dy in -maxShift...maxShift {
            var valid = 0
            for row in rows {
                let currentRow = row - dy
                guard currentRow >= bodyTop, currentRow < bodyBottom else { continue }
                let baseA = row * width, baseB = currentRow * width
                var sum = 0
                for col in cols {
                    sum += abs(Int(prev[baseA + col]) - Int(cur[baseB + col]))
                }
                perRow[valid] = sum
                valid += 1
            }
            guard valid >= minValid else { continue }
            // Mean of the best nine tenths: a few rows under an overlay or an
            // animation must not sink the true alignment, yet the text rows
            // that tell repeated bubbles or list items apart must stay in.
            let keep = max(minValid, (valid * 9 + 9) / 10)
            var kept = Array(perRow[0..<valid])
            kept.sort()
            var total = 0
            for index in 0..<min(keep, valid) { total += kept[index] }
            scores[dy + maxShift] = Double(total) / Double(min(keep, valid) * colCount)
        }
        var bestIndex = 0
        for index in scores.indices where scores[index] < scores[bestIndex] { bestIndex = index }
        let best = scores[bestIndex]
        guard best.isFinite else { return reject() }
        let bestDy = bestIndex - maxShift
        var second = Double.infinity
        for index in scores.indices where abs(index - bestIndex) >= 2 {
            second = min(second, scores[index])
        }
        // The winner must be near-exact and clearly better than any other
        // alignment; uniform, truly repeated or unrelated content fails here.
        // On screen content the true shift usually scores exactly 0, so even
        // a small absolute lead is decisive there; a blurrier winner (content
        // resting between pixel rows) must lead in proportion to its score.
        let margin = max(0.75, best * 0.6)
        guard best <= 20, second - best >= margin else { return reject(best, second) }

        // The rows that agreed must not also agree somewhere else inside
        // either frame. A chat repeats a sender's avatar and name row every
        // few messages, so after a fast scroll that left no real overlap, a
        // thin band of avatar and name rows can line up with a different
        // message at the edge of the search range and still beat every other
        // shift by a wide margin. If that band repeats inside the frame
        // itself, the match says nothing about where the content went.
        let overlapRows = rows.filter { $0 - bestDy >= bodyTop && $0 - bestDy < bodyBottom }
        let limit = best + margin
        if bandRepeats(prev, width: width, rows: overlapRows, cols: cols,
                       bodyTop: bodyTop, bodyBottom: bodyBottom, limit: limit)
            || bandRepeats(cur, width: width, rows: overlapRows.map { $0 - bestDy }, cols: cols,
                           bodyTop: bodyTop, bodyBottom: bodyBottom, limit: limit) {
            return reject(best, second)
        }
        // A thin overlap is only trusted when it agrees almost exactly. Real
        // scrolled content scores 0 there; a blurrier fit over so few rows is
        // more often two different messages that look alike.
        if (bodyHeight - abs(bestDy)) * 2 < bodyHeight, best > 1.5 { return reject(best, second) }

        // Rows at the top of `current` that disagree with `previous` at the
        // found shift sit on top of the content (a sticky or translucent bar)
        // and must not be painted into the canvas. Only measurable when the
        // content moved up, so those rows overlap `previous`.
        var paintTop = fixedTop
        if bestDy > 0 {
            let cap = min(height / 3, height - bestDy)
            var lastMismatch = 0
            if cap > 0 {
                for row in 0..<cap where rowDifference(row + bestDy, row) > overlayRowTolerance {
                    lastMismatch = row + 1
                }
            }
            paintTop = max(fixedTop, lastMismatch)
        }
        // The same at the bottom when the content moved down (scrolling up):
        // a chat input box or a translucent bottom bar.
        var paintBottom = fixedBottom
        if bestDy < 0 {
            let cap = min(height / 3, height + bestDy)
            var lastMismatch = 0
            if cap > 0 {
                for offset in 0..<cap {
                    let row = height - 1 - offset
                    if rowDifference(row + bestDy, row) > overlayRowTolerance { lastMismatch = offset + 1 }
                }
            }
            paintBottom = max(fixedBottom, lastMismatch)
        }
        return Match(dy: bestDy, bestScore: best, runnerUpScore: second,
                     fixedTop: fixedTop, fixedBottom: fixedBottom, paintTop: paintTop, paintBottom: paintBottom)
    }

    /// Where one matched frame goes on the stitched canvas.
    ///
    /// All values are rows in placement space (0 = top of the first frame).
    public struct Layout: Equatable {
        /// Rows trimmed off the top of the old canvas, and how many of its
        /// rows are kept below that (scrolling back against the capture
        /// direction trims what was captured past the current viewport).
        public let keptCanvasTop: Int
        public let keptCanvasHeight: Int
        /// Top and height of the new canvas.
        public let canvasTop: Int
        public let canvasHeight: Int
        /// Where the new frame's top row sits.
        public let frameTop: Int
        /// Rows at the top and bottom of the new frame that are not painted:
        /// bars covering content that is already on the canvas.
        public let frameSourceTop: Int
        public let frameSourceBottom: Int
        /// Capture direction after this frame: +1 down, -1 up, 0 not yet known.
        public let direction: Int

        public init(keptCanvasTop: Int = 0, keptCanvasHeight: Int, canvasTop: Int, canvasHeight: Int,
                    frameTop: Int, frameSourceTop: Int, frameSourceBottom: Int = 0, direction: Int) {
            self.keptCanvasTop = keptCanvasTop
            self.keptCanvasHeight = keptCanvasHeight
            self.canvasTop = canvasTop
            self.canvasHeight = canvasHeight
            self.frameTop = frameTop
            self.frameSourceTop = frameSourceTop
            self.frameSourceBottom = frameSourceBottom
            self.direction = direction
        }
    }

    /// How far the viewport must move from where the session started before
    /// the capture direction is taken as known; smaller moves are jitter.
    static let directionThreshold = 16

    /// Plans how the next frame is composited. Pure arithmetic, so the
    /// session's CoreGraphics step stays trivial and this stays testable.
    ///
    /// The capture grows in either direction. The first clear move away from
    /// the starting position sets the direction: scrolling down captures
    /// downward, scrolling up (a chat history, a page read from its end)
    /// captures upward. Moving back against that direction undoes overshoot:
    /// what was captured past the current viewport is trimmed, and moving on
    /// again re-appends it. Before this, moving up always trimmed the bottom,
    /// so a capture made by scrolling up never grew past one frame.
    public static func layout(canvasTop: Int, canvasHeight: Int, lastFrameTop: Int,
                              frameHeight: Int, dy: Int, paintTop: Int, paintBottom: Int = 0,
                              direction: Int = 0) -> Layout {
        let frameTop = lastFrameTop + dy
        let frameBottom = frameTop + frameHeight
        var direction = direction
        if direction == 0, abs(frameTop) >= directionThreshold {
            direction = frameTop > 0 ? 1 : -1
        }
        var keptTop = canvasTop
        var keptBottom = canvasTop + canvasHeight
        if direction > 0, dy < 0, frameBottom > keptTop, frameBottom < keptBottom {
            keptBottom = frameBottom
        }
        if direction < 0, dy > 0, frameTop > keptTop, frameTop < keptBottom {
            keptTop = frameTop
        }
        let newTop = min(keptTop, frameTop)
        let newBottom = max(keptBottom, frameBottom)
        // A frame that reaches past an end of the canvas brings that end's
        // bar along: that is where a header or footer belongs. Elsewhere its
        // bars would cover content captured earlier, so they are skipped,
        // but never past what the kept canvas covers, or a slice would be
        // left empty.
        var sourceTop = 0
        if frameTop > keptTop {
            sourceTop = min(max(0, paintTop), max(0, keptBottom - frameTop), frameHeight)
        }
        var sourceBottom = 0
        if frameBottom < keptBottom {
            sourceBottom = min(max(0, paintBottom), max(0, frameBottom - keptTop), frameHeight - sourceTop)
        }
        return Layout(keptCanvasTop: keptTop - canvasTop, keptCanvasHeight: keptBottom - keptTop,
                      canvasTop: newTop, canvasHeight: newBottom - newTop, frameTop: frameTop,
                      frameSourceTop: sourceTop, frameSourceBottom: sourceBottom, direction: direction)
    }

    /// Whether the band made of `rows` of one frame matches the same frame at
    /// another offset, scored like a shift in `match` (trimmed mean of the
    /// best nine tenths of rows) over offsets that keep at least four fifths
    /// of the band inside the body.
    static func bandRepeats(_ pixels: [UInt8], width: Int, rows: [Int], cols: [Int],
                            bodyTop: Int, bodyBottom: Int, limit: Double) -> Bool {
        guard !rows.isEmpty else { return false }
        let needed = max(4, (rows.count * 4 + 4) / 5)
        guard needed <= rows.count else { return false }
        let colCount = cols.count
        // `rows` ascends, so only offsets inside these bounds can keep
        // `needed` of them in the body.
        let lowest = bodyTop - rows[rows.count - needed]
        let highest = bodyBottom - 1 - rows[needed - 1]
        guard lowest <= highest else { return false }
        var perRow = [Int](repeating: 0, count: rows.count)
        for offset in lowest...highest where abs(offset) >= 2 {
            var valid = 0
            for row in rows {
                let other = row + offset
                guard other >= bodyTop, other < bodyBottom else { continue }
                let baseA = row * width, baseB = other * width
                var sum = 0
                for col in cols {
                    sum += abs(Int(pixels[baseA + col]) - Int(pixels[baseB + col]))
                }
                perRow[valid] = sum
                valid += 1
            }
            guard valid >= needed else { continue }
            let keep = min(valid, max(1, (valid * 9 + 9) / 10))
            perRow[0..<valid].sort()
            var total = 0
            for index in 0..<keep { total += perRow[index] }
            if Double(total) / Double(keep * colCount) <= limit { return true }
        }
        return false
    }

    /// Mean absolute pixel difference over a sparse sample grid.
    /// Used by the session as a cheap "nothing moved" check before matching.
    public static func meanAbsoluteDifference(_ lhs: GrayFrame, _ rhs: GrayFrame) -> Double {
        guard lhs.width == rhs.width, lhs.height == rhs.height else { return .infinity }
        let width = lhs.width, height = lhs.height
        let rowStep = max(1, height / 24)
        let colStep = max(1, width / 48)
        var sum = 0
        var count = 0
        var row = 0
        while row < height {
            let base = row * width
            var col = 0
            while col < width {
                sum += abs(Int(lhs.pixels[base + col]) - Int(rhs.pixels[base + col]))
                count += 1
                col += colStep
            }
            row += rowStep
        }
        return count == 0 ? .infinity : Double(sum) / Double(count)
    }
}
