import AppKit
import XCTest

@testable import Reel

final class CaptureOverlaysTests: XCTestCase {
    @MainActor
    func testRegionSelectorReturnsNilImmediatelyWhenTaskAlreadyCancelled() async {
        let selector = RegionSelector()
        let task = Task { @MainActor in
            await selector.select()
        }
        task.cancel()

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(selector.windows.isEmpty)
    }

    @MainActor
    func testRegionSelectorCancellingInFlightTaskClosesOverlaysAndReturnsNil() async {
        let selector = RegionSelector()
        let task = Task { @MainActor in
            await selector.select()
        }

        // Let select() present its overlay windows before cancelling.
        await Task.yield()
        let presentedWindows = selector.windows
        task.cancel()

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(selector.windows.isEmpty)
        for window in presentedWindows {
            XCTAssertFalse(window.isVisible)
        }
    }

    @MainActor
    func testRatioLockedResizeAgainstEdgeAlignedAnchorDoesNotCollapse() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let cases: [(CGRect, RegionAdjustment.Handle, CGPoint)] = [
            (CGRect(x: 0, y: 0, width: 160, height: 90), .topRight, CGPoint(x: -200, y: -120)),
            (CGRect(x: 640, y: 0, width: 160, height: 90), .topLeft, CGPoint(x: 200, y: -120)),
            (CGRect(x: 0, y: 510, width: 160, height: 90), .bottomRight, CGPoint(x: -200, y: 120)),
            (CGRect(x: 640, y: 510, width: 160, height: 90), .bottomLeft, CGPoint(x: 200, y: 120)),
            // Anchor near edge with less room than the 16:9 minimum width.
            (CGRect(x: 10, y: 10, width: 160, height: 90), .topRight, CGPoint(x: -200, y: -120)),
        ]

        for (rect, handle, delta) in cases {
            let resized = RegionAdjustment.adjusted(
                rect: rect,
                handle: handle,
                delta: delta,
                bounds: bounds,
                minimumSize: RegionMath.minimumSelectionSize,
                lockedRatio: RegionAspectConstraint.ratio
            )
            XCTAssertGreaterThanOrEqual(resized.width, RegionMath.minimumSelectionSize)
            XCTAssertGreaterThanOrEqual(resized.height, RegionMath.minimumSelectionSize)
            XCTAssertEqual(resized.width / resized.height, RegionAspectConstraint.ratio, accuracy: 0.001)
            XCTAssertTrue(bounds.contains(resized))
        }
    }

    @MainActor
    func testNonRatioLockedResizePreservesAnchoredEdgeWhenDraggedOffScreenOrPastMinimum() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        let topRightOffScreen = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topRight,
            delta: CGPoint(x: 5000, y: 5000),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(topRightOffScreen, CGRect(x: 100, y: 100, width: 1820, height: 980))

        let bottomLeftOffScreen = RegionAdjustment.adjusted(
            rect: rect,
            handle: .bottomLeft,
            delta: CGPoint(x: -500, y: -500),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(bottomLeftOffScreen, CGRect(x: 0, y: 0, width: 500, height: 400))

        let topLeftOffScreen = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topLeft,
            delta: CGPoint(x: -500, y: 5000),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(topLeftOffScreen, CGRect(x: 0, y: 100, width: 500, height: 980))

        let bottomRightOffScreen = RegionAdjustment.adjusted(
            rect: rect,
            handle: .bottomRight,
            delta: CGPoint(x: 5000, y: -500),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(bottomRightOffScreen, CGRect(x: 100, y: 0, width: 1820, height: 400))

        let topRightPastAnchor = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topRight,
            delta: CGPoint(x: -800, y: -800),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(topRightPastAnchor, CGRect(x: 100, y: 100, width: 20, height: 20))

        let bottomLeftPastAnchor = RegionAdjustment.adjusted(
            rect: rect,
            handle: .bottomLeft,
            delta: CGPoint(x: 800, y: 800),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(bottomLeftPastAnchor, CGRect(x: 480, y: 380, width: 20, height: 20))
    }

    @MainActor
    func testSmallSelectionCornerHitTestingResolvesAllFourCornersAndCenter() {
        for side: CGFloat in [20, 24, 28] {
            let rect = CGRect(x: 100, y: 100, width: side, height: side)
            XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.minX, y: rect.minY), in: rect), .bottomLeft)
            XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.maxX, y: rect.minY), in: rect), .bottomRight)
            XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.minX, y: rect.maxY), in: rect), .topLeft)
            XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.maxX, y: rect.maxY), in: rect), .topRight)
            XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.midX, y: rect.midY), in: rect), .move)
            XCTAssertNil(RegionAdjustment.handle(at: CGPoint(x: rect.maxX + 20, y: rect.maxY + 20), in: rect))
        }
    }

    @MainActor
    func testCameraOverlaySideBoundsClampsMinSideForWideShortBounds() {
        let wideShort = CGRect(x: 0, y: 0, width: 2000, height: 100)
        let limits = CameraOverlayResizeLogic.sideBounds(for: wideShort)
        XCTAssertEqual(limits.maxSide, 100)
        XCTAssertLessThanOrEqual(limits.minSide, limits.maxSide)
        XCTAssertEqual(limits.minSide, 100)

        let resized = CameraOverlayResizeLogic.resizedFrame(
            corner: .topRight,
            initialFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            deltaX: 50,
            deltaY: 50,
            minSide: limits.minSide,
            maxSide: limits.maxSide
        )
        XCTAssertEqual(resized.width, 100)
        XCTAssertEqual(resized.height, 100)

        let standard = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let standardLimits = CameraOverlayResizeLogic.sideBounds(for: standard)
        XCTAssertEqual(standardLimits.minSide, 80)
        XCTAssertEqual(standardLimits.maxSide, 500)

        let empty = CameraOverlayResizeLogic.sideBounds(for: .zero)
        XCTAssertEqual(empty.minSide, 0)
        XCTAssertEqual(empty.maxSide, 0)
    }

    @MainActor
    func testCameraOverlayStationaryCornerClickDoesNotFireSizeChangeEnded() throws {
        let dragBounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let window = CameraOverlayWindow(
            contentRect: CGRect(x: 100, y: 100, width: 200, height: 200),
            dragBounds: dragBounds,
            overlaySize: 200
        )
        var endedCalls = 0
        window.onSizeChangeEnded = { _ in
            endedCalls += 1
        }

        let downEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 5, y: 5),
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let upEvent = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: NSPoint(x: 5, y: 5),
                modifierFlags: [],
                timestamp: 0.05,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 0
            )
        )

        window.mouseDown(with: downEvent)
        window.mouseUp(with: upEvent)

        XCTAssertEqual(endedCalls, 0)
    }

    @MainActor
    func testCountdownHUDFrameClampsToContainingScreenEdges() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let hud = CountdownLayout.hudSize

        let centered = CountdownLayout.hudFrame(
            referenceFrame: CGRect(x: 400, y: 300, width: 400, height: 300),
            screenFrame: screen
        )
        XCTAssertEqual(centered.midX, 600, accuracy: 0.001)
        XCTAssertEqual(centered.midY, 450, accuracy: 0.001)

        let offBottomLeft = CountdownLayout.hudFrame(
            referenceFrame: CGRect(x: -100, y: -100, width: 120, height: 120),
            screenFrame: screen
        )
        XCTAssertEqual(offBottomLeft.minX, screen.minX)
        XCTAssertEqual(offBottomLeft.minY, screen.minY)
        XCTAssertTrue(screen.contains(offBottomLeft))

        let offTopRight = CountdownLayout.hudFrame(
            referenceFrame: CGRect(x: 1380, y: 840, width: 160, height: 160),
            screenFrame: screen
        )
        XCTAssertEqual(offTopRight.maxX, screen.maxX)
        XCTAssertEqual(offTopRight.maxY, screen.maxY)
        XCTAssertEqual(offTopRight.width, hud)
        XCTAssertEqual(offTopRight.height, hud)
        XCTAssertTrue(screen.contains(offTopRight))

        let secondaryScreen = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let picked = CountdownLayout.containingScreenFrame(
            for: CGRect(x: 1500, y: 100, width: 300, height: 200),
            screens: [screen, secondaryScreen]
        )
        XCTAssertEqual(picked, secondaryScreen)

        let overlapping = CountdownLayout.containingScreenFrame(
            for: CGRect(x: -400, y: 100, width: 500, height: 200),
            screens: [screen, secondaryScreen]
        )
        XCTAssertEqual(overlapping, screen)
    }

    @MainActor
    func testCountdownRejectsOverlappingShowAndDisplaysCancelFeedbackWhenTaskCancelled() async {
        let cancelDisplayDuration: Duration = .milliseconds(80)
        let overlay = CountdownOverlay(
            tickDuration: .seconds(5),
            cancelDisplayDuration: cancelDisplayDuration
        )

        let firstTask = Task { @MainActor in
            await overlay.show(duration: 3)
        }

        await Task.yield()

        let overlappingResult = await overlay.show(duration: 3)
        XCTAssertFalse(overlappingResult)

        let clock = ContinuousClock()
        let cancelStart = clock.now
        // Mirror AppDelegate.cancelPendingRecordingStart(): parent Task is
        // cancelled right before cancel() runs.
        firstTask.cancel()
        overlay.cancel()

        let firstResult = await firstTask.value
        let elapsed = cancelStart.duration(to: clock.now)

        XCTAssertFalse(firstResult)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(60))
        XCTAssertLessThan(elapsed, .seconds(2))
    }

    @MainActor
    func testRecordingDialogVisibleWindowSelectionRejectsFilteredOutWindow() {
        let visibleIDs: [CGWindowID] = [101, 202, 303]

        XCTAssertEqual(
            RecordingDialogLogic.visibleWindowSelection(selectedWindowID: 202, visibleWindowIDs: visibleIDs),
            202
        )
        XCTAssertNil(
            RecordingDialogLogic.visibleWindowSelection(selectedWindowID: 404, visibleWindowIDs: visibleIDs),
            "a window hidden by search must not remain startable"
        )
        XCTAssertNil(
            RecordingDialogLogic.visibleWindowSelection(selectedWindowID: 101, visibleWindowIDs: [])
        )
        XCTAssertNil(
            RecordingDialogLogic.visibleWindowSelection(selectedWindowID: nil, visibleWindowIDs: visibleIDs)
        )
    }

    @MainActor
    func testCameraOverlayCornerHandlesSitInsideVisibleClipShapeForAllShapes() {
        for shape in AppSettings.CameraOverlayShape.allCases {
            for side: CGFloat in [120, 200, 288, 360] {
                let bounds = CGRect(x: 0, y: 0, width: side, height: side)
                let clipPath = CameraOverlayClipShape(shape: shape).path(in: bounds)

                for corner in CameraOverlayResizeLogic.Corner.allCases {
                    let center = CameraOverlayResizeLogic.cornerHandleCenter(
                        for: corner,
                        in: bounds,
                        shape: shape
                    )
                    XCTAssertTrue(
                        clipPath.contains(center),
                        "handle center \(center) must sit inside \(shape) clip shape of side \(side)"
                    )
                    XCTAssertEqual(
                        CameraOverlayResizeLogic.corner(at: center, in: bounds, shape: shape),
                        corner
                    )
                }

                XCTAssertNil(
                    CameraOverlayResizeLogic.corner(
                        at: CGPoint(x: bounds.midX, y: bounds.midY),
                        in: bounds,
                        shape: shape
                    )
                )
                XCTAssertNil(
                    CameraOverlayResizeLogic.corner(
                        at: CGPoint(x: bounds.midX, y: bounds.minY + 4),
                        in: bounds,
                        shape: shape
                    )
                )
            }

            let tinyBounds = CGRect(x: 0, y: 0, width: 32, height: 32)
            XCTAssertNil(
                CameraOverlayResizeLogic.corner(
                    at: CGPoint(x: 8, y: 8),
                    in: tinyBounds,
                    shape: shape
                )
            )
        }
    }
}
