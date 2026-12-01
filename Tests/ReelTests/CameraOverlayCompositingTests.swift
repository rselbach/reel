import CoreImage
import CoreVideo
import XCTest

@testable import Reel

final class CameraOverlayCompositingTests: XCTestCase {
    private let screenSize = (width: 400, height: 300)

    func testRoundedSquareAndCircleShowTheCameraOnlyInsideTheirShape() throws {
        // A 100 px bubble centered on the frame spans x 150...250 and, in
        // Core Image's bottom-up coordinates, y 100...200.
        for (shape, cornerInset) in [(AppSettings.CameraOverlayShape.roundedSquare, 2), (.circle, 6)] {
            let frame = try composite(shape: shape, pixelsPerPoint: 1)

            XCTAssertTrue(frame.pixel(x: 200, y: 150).isRed, "\(shape) center")
            XCTAssertFalse(frame.pixel(x: 150 + cornerInset, y: 100 + cornerInset).isRed, "\(shape) corner")
            XCTAssertTrue(frame.pixel(x: 200, y: 102).isRed, "\(shape) bottom edge")
        }
    }

    func testCameraShadowFallsBelowTheBubbleAndScalesWithPoints() throws {
        let frame = try composite(shape: .roundedSquare, pixelsPerPoint: 1)
        let below = frame.pixel(x: 200, y: 96)
        let above = frame.pixel(x: 200, y: 204)
        let far = frame.pixel(x: 200, y: 20)

        XCTAssertEqual(far.red, 255)
        XCTAssertLessThan(below.red, far.red)
        XCTAssertLessThan(below.red, above.red, "the shadow drops below the bubble")

        let retina = try composite(shape: .roundedSquare, pixelsPerPoint: 2)
        XCTAssertLessThan(retina.pixel(x: 200, y: 75).red, frame.pixel(x: 200, y: 75).red)
    }

    func testUnrenderableCameraOverlayIsSkippedInsteadOfFailingFramedComposite() throws {
        let screen = try makeSolidBuffer(width: screenSize.width, height: screenSize.height, bgra: (255, 255, 255))
        let camera = try makeSolidBuffer(width: 64, height: 48, bgra: (0, 0, 255))
        let compositor = FrameCompositor(ciContext: CIContext(options: [.workingColorSpace: NSNull()]))
        let windowFrame = FrameCompositor.WindowFrame(
            canvasSize: CGSize(width: 440, height: 340),
            contentOrigin: CGPoint(x: 20, y: 20),
            cornerRadius: 8,
            shadowBlur: 0,
            background: .solid(CIColor(red: 0, green: 0, blue: 0, alpha: 1))
        )
        let invalidCamera = FrameCompositor.CameraOverlay(
            buffer: camera,
            x: 0.5,
            y: 0.5,
            sizeFraction: 0,
            shape: .circle,
            mirrored: false,
            pixelsPerPoint: 1
        )

        let framedOutput = compositor.composite(
            screenBuffer: screen,
            camera: invalidCamera,
            text: nil,
            click: nil,
            windowFrame: windowFrame,
            bufferPool: nil
        )
        let rendered = RenderedFrame(buffer: try XCTUnwrap(framedOutput))
        XCTAssertEqual(CVPixelBufferGetWidth(rendered.buffer), 440)
        XCTAssertEqual(CVPixelBufferGetHeight(rendered.buffer), 340)
        // Center shows the white screen content instead of the skipped red camera.
        XCTAssertEqual(rendered.pixel(x: 220, y: 170).red, 255)
        XCTAssertEqual(rendered.pixel(x: 220, y: 170).green, 255)
        XCTAssertEqual(rendered.pixel(x: 220, y: 170).blue, 255)

        // With no other overlay or window frame, skipping the camera returns nil
        // so the caller can fall back to the untouched screen buffer.
        let screenOnlyOutput = compositor.composite(
            screenBuffer: screen,
            camera: invalidCamera,
            text: nil,
            click: nil,
            windowFrame: nil,
            bufferPool: nil
        )
        XCTAssertNil(screenOnlyOutput)
    }

    func testLetterboxedActiveContentRectAlignsClickHighlightAndFramedWindow() throws {
        // 400x300 buffer with black pillarbox bars on left/right and white active window in x=100..<300.
        let screen = try makeSolidBuffer(width: 400, height: 300, bgra: (0, 0, 0))
        CVPixelBufferLockBaseAddress(screen, [])
        if let base = CVPixelBufferGetBaseAddress(screen)?.assumingMemoryBound(to: UInt8.self) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(screen)
            for row in 0..<300 {
                for col in 100..<300 {
                    let offset = row * bytesPerRow + col * 4
                    base[offset] = 255
                    base[offset + 1] = 255
                    base[offset + 2] = 255
                    base[offset + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(screen, [])

        let compositor = FrameCompositor(ciContext: CIContext(options: [.workingColorSpace: NSNull()]))
        let activeRect = CGRect(x: 100, y: 0, width: 200, height: 300)
        // Click at normalized (0.0, 0.5) of the active window should land near x=100, NOT x=0.
        let click = FrameCompositor.ClickHighlight(normalized: CGPoint(x: 0.0, y: 0.5), diameterFraction: 0.1)
        let unframedOutput = try XCTUnwrap(
            compositor.composite(
                screenBuffer: screen,
                camera: nil,
                text: nil,
                click: click,
                windowFrame: nil,
                bufferPool: nil,
                activeContentRect: activeRect
            )
        )
        let unframed = RenderedFrame(buffer: unframedOutput)
        // At x=102, y=150 (just inside active left edge), yellow click tint lowers blue channel relative to red.
        let hitPixel = unframed.pixel(x: 102, y: 150)
        XCTAssertGreaterThan(hitPixel.red, hitPixel.blue)
        // At x=2, y=150 (left pillarbox bar), no click highlight should appear.
        let barPixel = unframed.pixel(x: 2, y: 150)
        XCTAssertEqual(barPixel.red, 0)

        // Framed window should crop out the black pillarbox bars and show the green background outside x=120..320.
        let windowFrame = FrameCompositor.WindowFrame(
            canvasSize: CGSize(width: 440, height: 340),
            contentOrigin: CGPoint(x: 20, y: 20),
            cornerRadius: 8,
            shadowBlur: 0,
            background: .solid(CIColor(red: 0, green: 1, blue: 0, alpha: 1))
        )
        let framedOutput = try XCTUnwrap(
            compositor.composite(
                screenBuffer: screen,
                camera: nil,
                text: nil,
                click: nil,
                windowFrame: windowFrame,
                bufferPool: nil,
                activeContentRect: activeRect
            )
        )
        let framed = RenderedFrame(buffer: framedOutput)
        // Canvas is 440 wide, active window is 200 wide -> centered at x=120..<320.
        // So x=60, y=170 must be the green background, not a black pillarbox bar!
        let bgPixel = framed.pixel(x: 60, y: 170)
        XCTAssertGreaterThan(bgPixel.green, 200)
        XCTAssertLessThan(bgPixel.red, 50)
        // Center x=220, y=170 is the white window content.
        let contentPixel = framed.pixel(x: 220, y: 170)
        XCTAssertEqual(contentPixel.red, 255)
        XCTAssertEqual(contentPixel.green, 255)
        XCTAssertEqual(contentPixel.blue, 255)
    }

    private func composite(
        shape: AppSettings.CameraOverlayShape,
        pixelsPerPoint: CGFloat
    ) throws -> RenderedFrame {
        let screen = try makeSolidBuffer(width: screenSize.width, height: screenSize.height, bgra: (255, 255, 255))
        let camera = try makeSolidBuffer(width: 64, height: 48, bgra: (0, 0, 255))
        let compositor = FrameCompositor(ciContext: CIContext(options: [.workingColorSpace: NSNull()]))
        let output = try XCTUnwrap(
            compositor.composite(
                screenBuffer: screen,
                camera: FrameCompositor.CameraOverlay(
                    buffer: camera,
                    x: 0.5,
                    y: 0.5,
                    sizeFraction: 0.25,
                    shape: shape,
                    mirrored: false,
                    pixelsPerPoint: pixelsPerPoint
                ),
                text: nil,
                click: nil,
                windowFrame: nil,
                bufferPool: nil
            )
        )
        return RenderedFrame(buffer: output)
    }

    private func makeSolidBuffer(width: Int, height: Int, bgra: (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let pixelBuffer = try XCTUnwrap(buffer)
        XCTAssertEqual(status, kCVReturnSuccess)

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixelBuffer)).assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for row in 0..<height {
            for column in 0..<width {
                let offset = row * bytesPerRow + column * 4
                base[offset] = bgra.0
                base[offset + 1] = bgra.1
                base[offset + 2] = bgra.2
                base[offset + 3] = 255
            }
        }
        return pixelBuffer
    }
}

private struct RenderedFrame {
    struct Pixel {
        let red: UInt8
        let green: UInt8
        let blue: UInt8

        var isRed: Bool { red > 200 && green < 60 && blue < 60 }
    }

    let buffer: CVPixelBuffer

    /// Reads a pixel in Core Image's bottom-up coordinates, which is how the
    /// compositor places the bubble.
    func pixel(x: Int, y: Int) -> Pixel {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else {
            return Pixel(red: 0, green: 0, blue: 0)
        }
        let offset = (height - 1 - y) * bytesPerRow + x * 4
        return Pixel(red: base[offset + 2], green: base[offset + 1], blue: base[offset])
    }
}
