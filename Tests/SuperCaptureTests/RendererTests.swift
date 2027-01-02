import AppKit
import Testing
@testable import SuperCapture

struct RendererTests {
    private func image(width: Int = 32, height: Int = 32, checker: Bool = false) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for y in 0..<height {
            for x in 0..<width {
                context.setFillColor((checker && (x + y) % 2 == 0 ? NSColor.white : NSColor.black).cgColor)
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        return try #require(context.makeImage())
    }

    @Test func testMosaicRemovesOriginalCheckerboardPixels() throws {
        let source = try image(checker: true)
        let rect = CGRect(x: 0, y: 0, width: 32, height: 32)
        let result = try AnnotationRenderer.render(frames: [DisplayFrame(frame: rect, image: source)],
                                                   selection: rect,
                                                   annotations: [CaptureAnnotation(kind: .mosaic, rect: rect,
                                                                                   color: .red, lineWidth: 2)])
        let bytes = try #require(result.dataProvider?.data)
        let pointer = try #require(CFDataGetBytePtr(bytes))
        // 16x16 pixelation cells must be flat; the source alternates every pixel.
        #expect(pointer[0] == pointer[4])
        #expect(pointer[0] == pointer[15 * 4])
        #expect(result.width == 32)
    }

    @Test func testSeparateAndOverlappingMosaicsAllRemoveOriginalPixels() throws {
        // Several mosaics share one snapshot of the output unless they overlap;
        // every one of them must still come out flat.
        let source = try image(width: 64, height: 64, checker: true)
        let rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        let marks = [CGRect(x: 0, y: 0, width: 32, height: 32),
                     CGRect(x: 32, y: 32, width: 32, height: 32),
                     CGRect(x: 16, y: 16, width: 32, height: 32)]
        let result = try AnnotationRenderer.render(
            frames: [DisplayFrame(frame: rect, image: source)], selection: rect,
            annotations: marks.map { CaptureAnnotation(kind: .mosaic, rect: $0, color: .red, lineWidth: 2) })
        let bytes = try #require(result.dataProvider?.data)
        let pointer = try #require(CFDataGetBytePtr(bytes))
        let stride = result.bytesPerRow
        func pixel(_ x: Int, _ y: Int) -> UInt8 { pointer[y * stride + x * 4] }
        // Memory rows are top-first; each probe is a 16x16 cell inside one of
        // the three marks, whose neighbouring pixels the checkerboard would
        // otherwise make differ.
        for (x, y) in [(0, 32), (48, 0), (24, 24)] {
            let cellX = x - x % 16, cellY = y - y % 16
            #expect(pixel(cellX, cellY) == pixel(cellX + 1, cellY))
            #expect(pixel(cellX, cellY) == pixel(cellX, cellY + 1))
        }
    }

    @Test func testMixedScaleDisplaysComposeAtHighestScale() throws {
        let first = DisplayFrame(frame: CGRect(x: -16, y: 0, width: 16, height: 16),
                                 image: try image(width: 32, height: 32))
        let second = DisplayFrame(frame: CGRect(x: 0, y: 0, width: 16, height: 16),
                                  image: try image(width: 16, height: 16))
        let result = try AnnotationRenderer.render(frames: [first, second],
                                                   selection: CGRect(x: -8, y: 0, width: 16, height: 16),
                                                   annotations: [])
        #expect(result.width == 32)
        #expect(result.height == 32)
    }

    @Test func testSelectionOnNonRetinaDisplayKeepsItsOwnScale() throws {
        let retina = DisplayFrame(frame: CGRect(x: 0, y: 0, width: 16, height: 16),
                                  image: try image(width: 32, height: 32))
        let plain = DisplayFrame(frame: CGRect(x: 16, y: 0, width: 16, height: 16),
                                 image: try image(width: 16, height: 16))
        let result = try AnnotationRenderer.render(frames: [retina, plain],
                                                   selection: CGRect(x: 16, y: 0, width: 16, height: 16),
                                                   annotations: [])
        // The selection only touches the 1x display, so the Retina display must not
        // force a 2x bitmap (4x the pixels) that then goes into OCR.
        #expect(result.width == 16)
        #expect(result.height == 16)
    }

    @Test func testSelectionJustOverPixelBudgetIsRejected() {
        let selection = CGRect(x: 0, y: 0, width: 8000, height: 8000.5)
        #expect(throws: CaptureError.invalidSelection) {
            try AnnotationRenderer.render(frames: [], selection: selection, annotations: [])
        }
    }

    @Test func testEmptySelectionIsRejected() {
        #expect(throws: (any Error).self) {
            try AnnotationRenderer.render(frames: [], selection: .null, annotations: [])
        }
    }
}
