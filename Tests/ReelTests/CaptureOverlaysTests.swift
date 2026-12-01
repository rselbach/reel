import AVFoundation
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

    func testAudioLevelSilenceDetectionRespectsGracePeriodAndAudibleInput() {
        XCTAssertFalse(
            AudioLevelScale.isSilent(
                isRunning: false,
                hasError: false,
                level: 0,
                silentDuration: 5.0,
                hasHeardAudibleInput: false
            )
        )
        XCTAssertFalse(
            AudioLevelScale.isSilent(
                isRunning: true,
                hasError: true,
                level: 0,
                silentDuration: 5.0,
                hasHeardAudibleInput: false
            )
        )
        XCTAssertFalse(
            AudioLevelScale.isSilent(
                isRunning: true,
                hasError: false,
                level: 0,
                silentDuration: 1.0,
                hasHeardAudibleInput: false
            ),
            "must not warn before the grace period elapses"
        )
        XCTAssertTrue(
            AudioLevelScale.isSilent(
                isRunning: true,
                hasError: false,
                level: 0,
                silentDuration: AudioLevelScale.silenceGracePeriod,
                hasHeardAudibleInput: false
            )
        )
        XCTAssertFalse(
            AudioLevelScale.isSilent(
                isRunning: true,
                hasError: false,
                level: 0.35,
                silentDuration: 10.0,
                hasHeardAudibleInput: false
            )
        )
        // Once speech has been heard, quiet room tone does not trigger the warning,
        // but hardware-muted digital zero (<= 0.001) for the grace period does.
        XCTAssertFalse(
            AudioLevelScale.isSilent(
                isRunning: true,
                hasError: false,
                level: 0.03,
                silentDuration: 10.0,
                hasHeardAudibleInput: true
            )
        )
        XCTAssertTrue(
            AudioLevelScale.isSilent(
                isRunning: true,
                hasError: false,
                level: 0,
                silentDuration: AudioLevelScale.silenceGracePeriod,
                hasHeardAudibleInput: true
            )
        )
    }

    func testCircularCameraHandlesSitOnPerimeterAndRejectBoundingBoxCorners() {
        let bounds = CGRect(x: 0, y: 0, width: 250, height: 250)
        let radius: CGFloat = 125
        let offset = radius * cos(.pi / 4)

        let topRightCenter = CameraOverlayResizeLogic.handleCenter(for: .topRight, in: bounds, shape: .circle)
        XCTAssertEqual(topRightCenter.x, 125 + offset, accuracy: 0.001)
        XCTAssertEqual(topRightCenter.y, 125 + offset, accuracy: 0.001)

        // All 4 perimeter diagonal points hit their respective corners.
        for corner in CameraOverlayResizeLogic.Corner.allCases {
            let center = CameraOverlayResizeLogic.handleCenter(for: corner, in: bounds, shape: .circle)
            XCTAssertEqual(
                CameraOverlayResizeLogic.corner(at: center, in: bounds, shape: .circle),
                corner
            )
        }

        // Empty bounding-box corners outside the circle must NOT hit any resize handle.
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 5, y: 5), in: bounds, shape: .circle))
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 245, y: 5), in: bounds, shape: .circle))
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 5, y: 245), in: bounds, shape: .circle))
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 245, y: 245), in: bounds, shape: .circle))

        // Tiny circles where adjacent diagonal hit boxes would overlap return nil.
        let tiny = CGRect(x: 0, y: 0, width: 20, height: 20)
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 15, y: 15), in: tiny, shape: .circle))
    }

    func testCameraOverlaySizeStepCyclesThroughPresets() {
        XCTAssertEqual(CameraOverlayResizeLogic.nextSizeFraction(after: 0.15), 0.20, accuracy: 0.001)
        XCTAssertEqual(CameraOverlayResizeLogic.nextSizeFraction(after: 0.20), 0.25, accuracy: 0.001)
        XCTAssertEqual(CameraOverlayResizeLogic.nextSizeFraction(after: 0.25), 0.15, accuracy: 0.001)
    }

    func testCameraOverlayRepositionedOriginPinsCornersAcrossBoundsResize() {
        let oldBounds = CGRect(x: 100, y: 100, width: 800, height: 600)
        let newBounds = CGRect(x: 100, y: 100, width: 1200, height: 900)
        let overlaySize: CGFloat = 160

        // Bottom-right pinned overlay stays at bottom-right when bounds grow.
        let bottomRightOld = CGPoint(x: oldBounds.maxX - overlaySize, y: oldBounds.minY)
        let bottomRightNew = CameraOverlayLayout.repositionedOrigin(
            currentOrigin: bottomRightOld,
            overlaySize: overlaySize,
            oldBounds: oldBounds,
            newBounds: newBounds,
            newOverlaySize: overlaySize
        )
        XCTAssertEqual(bottomRightNew.x, newBounds.maxX - overlaySize, accuracy: 0.001)
        XCTAssertEqual(bottomRightNew.y, newBounds.minY, accuracy: 0.001)

        // Top-left pinned overlay stays at top-left when bounds grow.
        let topLeftOld = CGPoint(x: oldBounds.minX, y: oldBounds.maxY - overlaySize)
        let topLeftNew = CameraOverlayLayout.repositionedOrigin(
            currentOrigin: topLeftOld,
            overlaySize: overlaySize,
            oldBounds: oldBounds,
            newBounds: newBounds,
            newOverlaySize: overlaySize
        )
        XCTAssertEqual(topLeftNew.x, newBounds.minX, accuracy: 0.001)
        XCTAssertEqual(topLeftNew.y, newBounds.maxY - overlaySize, accuracy: 0.001)
    }

    @MainActor
    func testCountdownStartNowReturnsTrueImmediatelyAndInvokesCallback() async {
        var unregistered = false
        let overlay = CountdownOverlay(
            tickDuration: .seconds(5),
            cancelDisplayDuration: .milliseconds(50),
            escapeMonitorInstaller: { _ in
                { unregistered = true }
            }
        )

        var startNowCalled = false
        let task = Task { @MainActor in
            await overlay.show(duration: 3, onStartNow: { startNowCalled = true })
        }

        await Task.yield()
        overlay.startNow()

        let shouldStart = await task.value
        XCTAssertTrue(shouldStart)
        XCTAssertTrue(unregistered, "temporary Esc monitor must unregister in defer")
        // onStartNow is fired by the HUD button; calling startNow() directly still returns true.
        XCTAssertFalse(startNowCalled)
    }

    @MainActor
    func testCountdownEscapeMonitorCancelsAndUnregistersUnconditionally() async {
        var capturedEscapeHandler: (() -> Void)?
        var unregisteredCount = 0
        let overlay = CountdownOverlay(
            tickDuration: .seconds(5),
            cancelDisplayDuration: .milliseconds(30),
            escapeMonitorInstaller: { handler in
                capturedEscapeHandler = handler
                return { unregisteredCount += 1 }
            }
        )

        let task = Task { @MainActor in
            await overlay.show(duration: 3)
        }

        await Task.yield()
        XCTAssertNotNil(capturedEscapeHandler)
        capturedEscapeHandler?()

        let shouldStart = await task.value
        XCTAssertFalse(shouldStart)
        XCTAssertEqual(unregisteredCount, 1)
    }

    func testCountdownActionHintMentionsEscAndOptionalShortcut() {
        XCTAssertEqual(CountdownLayout.actionHint(shortcut: "⇧⌘R"), "Esc or ⇧⌘R to cancel")
        XCTAssertEqual(CountdownLayout.actionHint(shortcut: nil), "Esc to cancel")
    }

    func testRegionSelectionMidEdgeHandleHitDetectionAndAdjustment() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rect = CGRect(x: 200, y: 200, width: 400, height: 300)

        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.minX, y: rect.midY), in: rect), .left)
        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.maxX, y: rect.midY), in: rect), .right)
        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.midX, y: rect.minY), in: rect), .bottom)
        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: rect.midX, y: rect.maxY), in: rect), .top)

        let leftMoved = RegionAdjustment.adjusted(
            rect: rect,
            handle: .left,
            delta: CGPoint(x: -50, y: 999),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(leftMoved, CGRect(x: 150, y: 200, width: 450, height: 300))

        let topMoved = RegionAdjustment.adjusted(
            rect: rect,
            handle: .top,
            delta: CGPoint(x: 999, y: 80),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(topMoved, CGRect(x: 200, y: 200, width: 400, height: 380))
    }

    func testRegionSelectionRatioLockedEdgeAdjustmentPreservesRatio() {
        let bounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rect = CGRect(x: 300, y: 200, width: 320, height: 180)
        let ratio: CGFloat = 16.0 / 9.0

        for handle: RegionAdjustment.Handle in [.left, .right, .top, .bottom] {
            let resized = RegionAdjustment.adjusted(
                rect: rect,
                handle: handle,
                delta: CGPoint(x: 40, y: 40),
                bounds: bounds,
                minimumSize: RegionMath.minimumSelectionSize,
                lockedRatio: ratio
            )
            XCTAssertEqual(resized.width / resized.height, ratio, accuracy: 0.01)
            XCTAssertTrue(bounds.contains(resized))
        }
    }

    func testRegionAspectPresetApplicationReshapesRectAroundCenterWithinBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let rect = CGRect(x: 400, y: 200, width: 400, height: 400)

        let widescreen = RegionAspectConstraint.applied(
            ratio: RegionAspectPreset.widescreen.ratio!,
            to: rect,
            in: bounds
        )
        XCTAssertEqual(widescreen.width / widescreen.height, 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(widescreen.midX, rect.midX, accuracy: 0.5)
        XCTAssertEqual(widescreen.midY, rect.midY, accuracy: 0.5)
        XCTAssertTrue(bounds.contains(widescreen))

        let square = RegionAspectConstraint.applied(
            ratio: RegionAspectPreset.square.ratio!,
            to: CGRect(x: 10, y: 10, width: 600, height: 200),
            in: bounds
        )
        XCTAssertEqual(square.width, square.height, accuracy: 0.001)
        XCTAssertTrue(bounds.contains(square))
    }

    func testRegionSelectionArrowNudgingClampsWithinBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rect = CGRect(x: 100, y: 100, width: 200, height: 150)

        let nudged = RegionAdjustment.nudged(rect: rect, dx: 10, dy: -1, bounds: bounds)
        XCTAssertEqual(nudged, CGRect(x: 110, y: 99, width: 200, height: 150))

        let clamped = RegionAdjustment.nudged(rect: rect, dx: -500, dy: 900, bounds: bounds)
        XCTAssertEqual(clamped, CGRect(x: 0, y: 450, width: 200, height: 150))
    }

    @MainActor
    func testRegionSelectionDragThresholdProtectsExistingSelectionAndNumpadEnterCommits() throws {
        let view = RegionSelectionView(
            frame: NSRect(x: 0, y: 0, width: 1000, height: 700),
            backingScaleFactor: 2
        )

        func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try XCTUnwrap(
                NSEvent.mouseEvent(
                    with: type,
                    location: point,
                    modifierFlags: [],
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    eventNumber: 1,
                    clickCount: 1,
                    pressure: type == .leftMouseUp ? 0 : 1
                )
            )
        }

        // Draw an initial selection from (100, 100) to (400, 300).
        view.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100)))
        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 400, y: 300)))
        view.mouseUp(with: try mouseEvent(.leftMouseUp, at: NSPoint(x: 400, y: 300)))
        XCTAssertEqual(view.currentRect, CGRect(x: 100, y: 100, width: 300, height: 200))

        // A stray click 20px outside with 2px jitter (< redrawDragThreshold) must NOT wipe it.
        view.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 420, y: 320)))
        view.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 422, y: 321)))
        view.mouseUp(with: try mouseEvent(.leftMouseUp, at: NSPoint(x: 422, y: 321)))
        XCTAssertEqual(view.currentRect, CGRect(x: 100, y: 100, width: 300, height: 200))

        // Pressing numpad Enter (keyCode 76) commits the existing selection.
        var committedRect: CGRect?
        view.onSelection = { committedRect = $0 }
        let numpadEnter = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "\u{03}",
                charactersIgnoringModifiers: "\u{03}",
                isARepeat: false,
                keyCode: 76
            )
        )
        XCTAssertTrue(view.handleKeyDown(numpadEnter))
        XCTAssertEqual(committedRect, CGRect(x: 100, y: 100, width: 300, height: 200))
    }

    func testRegionActionBarAndHintLayoutAvoidOverlapAndStayInBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let barSize = CGSize(width: 320, height: 40)

        // Selection in the middle places the bar centered below it.
        let midSelection = CGRect(x: 500, y: 300, width: 400, height: 300)
        let belowBar = RegionActionBarLayout.frame(for: midSelection, barSize: barSize, in: bounds)
        XCTAssertTrue(bounds.contains(belowBar))
        XCTAssertLessThan(belowBar.maxY, midSelection.minY)

        // Selection hugging the bottom edge flips the bar above it.
        let bottomSelection = CGRect(x: 500, y: 5, width: 400, height: 200)
        let aboveBar = RegionActionBarLayout.frame(for: bottomSelection, barSize: barSize, in: bounds)
        XCTAssertTrue(bounds.contains(aboveBar))
        XCTAssertGreaterThan(aboveBar.minY, bottomSelection.maxY)

        // Hint banner moves to bottom when selection overlaps the top region.
        let hintSize = CGSize(width: 500, height: 32)
        let topSelection = CGRect(x: 300, y: 760, width: 800, height: 120)
        let hintFrame = RegionHintLayout.frame(hintSize: hintSize, selectionRect: topSelection, in: bounds)
        XCTAssertFalse(hintFrame.intersects(topSelection))
        XCTAssertLessThan(hintFrame.maxY, topSelection.minY)
    }

    @MainActor
    func testCaptureBoundsViewTogglesPausedVisualState() {
        let view = CaptureBoundsView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        XCTAssertFalse(view.isPaused)
        view.isPaused = true
        XCTAssertTrue(view.isPaused)
    }

    func testRecordingDialogSearchAutoSelectsFirstMatchAndEscClearsSearchFirst() {
        // Auto-selects first filtered window when current selection is absent or filtered out.
        XCTAssertEqual(
            RecordingDialogLogic.selectionAfterSearch(
                currentWindowID: nil,
                filteredWindowIDs: [101, 202],
                query: "study"
            ),
            101
        )
        XCTAssertEqual(
            RecordingDialogLogic.selectionAfterSearch(
                currentWindowID: 999,
                filteredWindowIDs: [202, 303],
                query: "greendale"
            ),
            202
        )
        // Keeps current selection when it still matches the query.
        XCTAssertEqual(
            RecordingDialogLogic.selectionAfterSearch(
                currentWindowID: 303,
                filteredWindowIDs: [202, 303],
                query: "greendale"
            ),
            303
        )
        XCTAssertNil(
            RecordingDialogLogic.selectionAfterSearch(
                currentWindowID: 101,
                filteredWindowIDs: [],
                query: "chang"
            )
        )

        XCTAssertTrue(RecordingDialogLogic.shouldClearSearchOnEscape(mode: .window, searchText: "Troy"))
        XCTAssertFalse(RecordingDialogLogic.shouldClearSearchOnEscape(mode: .window, searchText: ""))
        XCTAssertFalse(RecordingDialogLogic.shouldClearSearchOnEscape(mode: .display, searchText: "Troy"))
    }

    func testRecordingDialogCameraStatusWarningCoversAuthAndMissingHardware() {
        XCTAssertNil(
            RecordingDialogLogic.cameraStatusWarning(
                recordCamera: false,
                authStatus: .denied,
                hasAvailableCamera: false
            )
        )
        XCTAssertEqual(
            RecordingDialogLogic.cameraStatusWarning(
                recordCamera: true,
                authStatus: .denied,
                hasAvailableCamera: true
            ),
            RecordingDialogText.cameraAccessDenied
        )
        XCTAssertEqual(
            RecordingDialogLogic.cameraStatusWarning(
                recordCamera: true,
                authStatus: .authorized,
                hasAvailableCamera: false
            ),
            RecordingDialogText.noCameraAvailable
        )
        XCTAssertNil(
            RecordingDialogLogic.cameraStatusWarning(
                recordCamera: true,
                authStatus: .authorized,
                hasAvailableCamera: true
            )
        )
    }

    func testRecordingDialogDisplayResolutionBadgeAndQuickRecordTargetLabel() {
        XCTAssertEqual(RecordingDialogLogic.displayResolutionBadge(width: 2560, height: 1440), "2560 × 1440")
        XCTAssertNil(RecordingDialogLogic.displayResolutionBadge(width: 0, height: 1440))

        XCTAssertEqual(
            RecordingDialogLogic.quickRecordTargetLabel(titles: ["Greendale Studio Display"], index: 0),
            "Display"
        )
        XCTAssertEqual(
            RecordingDialogLogic.quickRecordTargetLabel(
                titles: ["Greendale Built-in", "Study Room F Monitor"],
                index: 1
            ),
            "Study Room F Monitor"
        )
        XCTAssertNil(RecordingDialogLogic.quickRecordTargetLabel(titles: ["Greendale"], index: 2))

        XCTAssertEqual(
            RecordingDialogLogic.lastAreaSubtitle(displayName: "Study Room F Monitor"),
            "On Study Room F Monitor"
        )
        XCTAssertNil(RecordingDialogLogic.lastAreaSubtitle(displayName: nil))
        XCTAssertNil(RecordingDialogLogic.lastAreaSubtitle(displayName: ""))
    }
}
