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
///    difference of its best three quarters of sample rows (so a few rows
///    under a translucent bar or an animation cannot sink the true shift),
///    and the winner must beat every shift that is not its immediate
///    neighbour by a clear margin. Immediate neighbours are excluded from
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

        public init(dy: Int?, bestScore: Double, runnerUpScore: Double,
                    fixedTop: Int = 0, fixedBottom: Int = 0, paintTop: Int = 0) {
            self.dy = dy
            self.bestScore = bestScore
            self.runnerUpScore = runnerUpScore
            self.fixedTop = fixedTop
            self.fixedBottom = fixedBottom
            self.paintTop = paintTop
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
                  fixedTop: fixedTop, fixedBottom: fixedBottom, paintTop: fixedTop)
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
        let minOverlap = max(24, bodyHeight / 5)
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
            // Mean of the best three quarters: a few rows under an overlay
            // or an animation must not sink the true alignment.
            let keep = max(minValid, (valid * 3 + 3) / 4)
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
        // alignment; uniform, repetitive or unrelated content fails here.
        guard best <= 20, second - best >= max(3, best * 0.6) else { return reject(best, second) }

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
        return Match(dy: bestDy, bestScore: best, runnerUpScore: second,
                     fixedTop: fixedTop, fixedBottom: fixedBottom, paintTop: paintTop)
    }

    /// Where one matched frame goes on the stitched canvas.
    ///
    /// All values are rows in placement space (0 = top of the first frame).
    public struct Layout: Equatable {
        /// Rows of the old canvas to keep, from its top (scrolling back up
        /// trims what was captured below the current viewport).
        public let keptCanvasHeight: Int
        /// Top and height of the new canvas.
        public let canvasTop: Int
        public let canvasHeight: Int
        /// Where the new frame's top row sits.
        public let frameTop: Int
        /// First row of the new frame that is painted; rows above it are
        /// sticky/translucent bars covering content already on the canvas.
        public let frameSourceTop: Int
    }

    /// Plans how the next frame is composited. Pure arithmetic, so the
    /// session's CoreGraphics step stays trivial and this stays testable.
    public static func layout(canvasTop: Int, canvasHeight: Int, lastFrameTop: Int,
                              frameHeight: Int, dy: Int, paintTop: Int) -> Layout {
        let frameTop = lastFrameTop + dy
        var kept = canvasHeight
        // Scrolling back up undoes overshoot: everything captured below the
        // current viewport's bottom edge is trimmed off the canvas, so the
        // user can back out of an unwanted tail instead of restarting.
        if dy < 0 {
            let currentBottom = frameTop + frameHeight
            if currentBottom > canvasTop, currentBottom < canvasTop + canvasHeight {
                kept = currentBottom - canvasTop
            }
        }
        let newTop = min(canvasTop, frameTop)
        let newBottom = max(canvasTop + kept, frameTop + frameHeight)
        // A frame at or above the canvas top brings its header along: that is
        // where a header belongs. Anywhere lower, the frame's top bar would
        // cover content captured earlier, so it is skipped — but never past
        // the old canvas bottom, or a slice would be left empty.
        var sourceTop = 0
        if frameTop > canvasTop {
            let covered = max(0, canvasTop + kept - frameTop)
            sourceTop = min(max(0, paintTop), covered, frameHeight)
        }
        return Layout(keptCanvasHeight: kept, canvasTop: newTop, canvasHeight: newBottom - newTop,
                      frameTop: frameTop, frameSourceTop: sourceTop)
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
