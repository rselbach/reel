import AVFoundation
import Carbon
import SwiftUI
import XCTest

@testable import Reel

private final class RestoreFailingFileManager: FileManager, @unchecked Sendable {
    private var moveCount = 0

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        moveCount += 1
        if moveCount == 3 {
            throw CocoaError(.fileWriteUnknown)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

private final class BackupCleanupFailingFileManager: FileManager, @unchecked Sendable {
    override func removeItem(at URL: URL) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}

private final class PartialDestinationFailingFileManager: FileManager, @unchecked Sendable {
    private var moveCount = 0

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        moveCount += 1
        if moveCount == 2 {
            try Data("partial".utf8).write(to: dstURL)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

final class AppSettingsTests: XCTestCase {
    @MainActor
    private var h264Limits: CGSize { AppSettings.VideoCodec.h264.maxDimensions }

    @MainActor
    func testCameraOverlayPositionNormalizedCoordinates() {
        XCTAssertEqual(AppSettings.CameraOverlayPosition.bottomLeft.normalizedCoordinates.x, 0.0)
        XCTAssertEqual(AppSettings.CameraOverlayPosition.bottomLeft.normalizedCoordinates.y, 0.0)

        XCTAssertEqual(AppSettings.CameraOverlayPosition.topRight.normalizedCoordinates.x, 1.0)
        XCTAssertEqual(AppSettings.CameraOverlayPosition.topRight.normalizedCoordinates.y, 1.0)
    }

    @MainActor
    func testRememberedTargetSurvivesACodingRoundTrip() throws {
        let targets: [RememberedTarget] = [
            .display(7),
            .window(bundleID: "com.greendale.study", title: "Spanish 101"),
            .window(bundleID: "com.greendale.study", title: nil),
            .region(displayID: 2, x: 10, y: 20, width: 640, height: 360),
        ]

        for target in targets {
            let data = try JSONEncoder().encode(target)
            let decoded = try JSONDecoder().decode(RememberedTarget.self, from: data)
            XCTAssertEqual(decoded, target)
        }
    }

    @MainActor
    func testRememberedWindowRequiresOneExactAppAndTitleMatch() {
        let bundleIDs: [String?] = [
            "com.greendale.study",
            "com.greendale.study",
            "com.greendale.dean",
            "com.greendale.study",
        ]
        let titles: [String?] = ["Spanish 101", "Biology 101", "Dean's Office", nil]

        XCTAssertEqual(
            RememberedTargetMatching.bestMatchIndex(
                bundleIDs: bundleIDs,
                titles: titles,
                wantedBundleID: "com.greendale.study",
                wantedTitle: "Biology 101"
            ),
            1
        )

        XCTAssertNil(
            RememberedTargetMatching.bestMatchIndex(
                bundleIDs: bundleIDs,
                titles: titles,
                wantedBundleID: "com.greendale.study",
                wantedTitle: "Anthropology 101"
            )
        )

        XCTAssertEqual(
            RememberedTargetMatching.bestMatchIndex(
                bundleIDs: bundleIDs,
                titles: titles,
                wantedBundleID: "com.greendale.study",
                wantedTitle: nil
            ),
            3
        )

        XCTAssertNil(
            RememberedTargetMatching.bestMatchIndex(
                bundleIDs: bundleIDs,
                titles: titles,
                wantedBundleID: "com.greendale.cafeteria",
                wantedTitle: nil
            )
        )

        XCTAssertNil(
            RememberedTargetMatching.bestMatchIndex(
                bundleIDs: [
                    "com.greendale.study",
                    "com.greendale.study",
                ],
                titles: ["Spanish 101", "Spanish 101"],
                wantedBundleID: "com.greendale.study",
                wantedTitle: "Spanish 101"
            ),
            "duplicate titles are ambiguous and must not select either window"
        )
    }

    @MainActor
    func testRecordingOptionsSnapshotMatchesSettingsAtStart() {
        let settings = AppSettings.shared
        let options = RecordingOptions(settings: settings)

        XCTAssertEqual(options.frameRate, settings.frameRate)
        XCTAssertEqual(options.showCursor, settings.showCursor)
        XCTAssertEqual(options.videoQuality, settings.videoQuality)
        XCTAssertEqual(options.outputDirectory, settings.outputDirectory)
        XCTAssertEqual(options.askWhereToSave, settings.askWhereToSave)
        XCTAssertEqual(options.recordAudio, settings.recordAudio)
        XCTAssertEqual(options.recordCamera, settings.recordCamera)
        XCTAssertEqual(options.cameraShape, settings.cameraShape)
        XCTAssertEqual(options.cameraSizeFraction, settings.cameraSizeFraction)
        XCTAssertEqual(options.textOverlay?.text, settings.activeTextOverlayText)
    }

    @MainActor
    func testRecordingOptionsDoNotFollowLaterSettingsEdits() {
        let settings = AppSettings.shared
        let originalQuality = settings.videoQuality
        let originalCursor = settings.showCursor
        defer {
            settings.videoQuality = originalQuality
            settings.showCursor = originalCursor
        }

        settings.videoQuality = .low
        settings.showCursor = true
        let options = RecordingOptions(settings: settings)

        settings.videoQuality = .maximum
        settings.showCursor = false

        XCTAssertEqual(options.videoQuality, .low)
        XCTAssertTrue(options.showCursor)
    }

    @MainActor
    func testRecordingOptionsOnlyMirrorFrontFacingCameras() {
        var options = RecordingOptions(settings: AppSettings.shared)
        options.recordCamera = false
        options.cameraDevice = nil
        XCTAssertFalse(options.mirrorCamera)

        // Without a device the position is unknown, which must not be treated
        // as front-facing: external and continuity cameras report
        // .unspecified and are never mirrored.
        options.recordCamera = true
        XCTAssertFalse(options.mirrorCamera)
    }

    @MainActor
    func testDiskSpaceRequirementScalesWithBitrate() {
        let medium = 10_000_000
        let maximum = 50_000_000

        XCTAssertEqual(RecordingDiskSpace.bytesPerSecond(bitrate: medium), 1_375_000)
        XCTAssertGreaterThan(
            RecordingDiskSpace.requiredBytes(bitrate: maximum),
            RecordingDiskSpace.requiredBytes(bitrate: medium)
        )
        XCTAssertEqual(
            RecordingDiskSpace.requiredBytes(bitrate: medium),
            RecordingDiskSpace.bytesPerSecond(bitrate: medium) * 120
        )
    }

    @MainActor
    func testDiskSpaceShortfallOnlyReportedBelowTheFloor() {
        let bitrate = 10_000_000
        let required = RecordingDiskSpace.requiredBytes(bitrate: bitrate)
        let directory = URL(fileURLWithPath: "/Users/troy/Movies", isDirectory: true)

        XCTAssertNil(
            RecordingDiskSpace.shortfallMessage(
                availableBytes: required,
                bitrate: bitrate,
                directory: directory
            )
        )
        XCTAssertNil(
            RecordingDiskSpace.shortfallMessage(
                availableBytes: required * 10,
                bitrate: bitrate,
                directory: directory
            )
        )

        let message = RecordingDiskSpace.shortfallMessage(
            availableBytes: required - 1,
            bitrate: bitrate,
            directory: directory
        )
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.contains("Movies") ?? false)
        XCTAssertTrue(message?.contains("video quality") ?? false)
    }

    @MainActor
    func testDiskSpaceRecordableSecondsHandlesEmptyVolume() {
        let bitrate = 20_000_000
        XCTAssertEqual(
            RecordingDiskSpace.recordableSeconds(availableBytes: 0, bitrate: bitrate),
            0
        )
        XCTAssertEqual(
            RecordingDiskSpace.recordableSeconds(availableBytes: -100, bitrate: bitrate),
            0
        )
        XCTAssertEqual(
            RecordingDiskSpace.recordableSeconds(
                availableBytes: RecordingDiskSpace.bytesPerSecond(bitrate: bitrate) * 30,
                bitrate: bitrate
            ),
            30,
            accuracy: 0.001
        )
    }

    @MainActor
    func testLowSpaceStopTriggersBeforeTheWriterRunsOut() {
        let bitrate = 10_000_000
        let perSecond = RecordingDiskSpace.bytesPerSecond(bitrate: bitrate)

        XCTAssertFalse(
            RecordingDiskSpace.isCriticallyLow(availableBytes: perSecond * 60, bitrate: bitrate)
        )
        XCTAssertTrue(
            RecordingDiskSpace.isCriticallyLow(availableBytes: perSecond * 10, bitrate: bitrate)
        )
        XCTAssertTrue(
            RecordingDiskSpace.isCriticallyLow(availableBytes: 0, bitrate: bitrate)
        )

        // The stop floor has to sit below the start floor, otherwise every
        // recording that is allowed to start stops itself immediately.
        XCTAssertLessThan(
            RecordingDiskSpace.stopSeconds,
            RecordingDiskSpace.minimumMinutes * 60
        )
    }

    @MainActor
    func testLowSpaceReasonNamesRemainingSpace() {
        let reason = RecordingDiskSpace.lowSpaceReason(availableBytes: 5_000_000)
        XCTAssertTrue(reason.contains("disk is almost full"))
        XCTAssertTrue(reason.contains("MB"))
    }

    @MainActor
    func testRatioLockedDragFollowsTheDominantAxis() {
        let anchor = CGPoint(x: 100, y: 100)

        // Wide drag: width wins, height derived from it.
        let wide = RegionAspectConstraint.rect(anchor: anchor, current: CGPoint(x: 1060, y: 200))
        XCTAssertEqual(wide.width, 960, accuracy: 0.001)
        XCTAssertEqual(wide.height, 540, accuracy: 0.001)

        // Tall drag: height wins.
        let tall = RegionAspectConstraint.rect(anchor: anchor, current: CGPoint(x: 200, y: 640))
        XCTAssertEqual(tall.height, 540, accuracy: 0.001)
        XCTAssertEqual(tall.width, 960, accuracy: 0.001)

        XCTAssertEqual(wide.width / wide.height, RegionAspectConstraint.ratio, accuracy: 0.001)
    }

    @MainActor
    func testRatioLockedDragWorksInEveryDirection() {
        let anchor = CGPoint(x: 1000, y: 800)

        // Up and to the left of the anchor.
        let rect = RegionAspectConstraint.rect(anchor: anchor, current: CGPoint(x: 40, y: 200))
        XCTAssertEqual(rect.maxX, 1000, accuracy: 0.001)
        XCTAssertEqual(rect.maxY, 800, accuracy: 0.001)
        XCTAssertEqual(rect.width / rect.height, RegionAspectConstraint.ratio, accuracy: 0.001)
    }

    @MainActor
    func testRatioLockedDragPreservesItsShapeAtScreenEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rect = RegionAspectConstraint.rect(
            anchor: CGPoint(x: 700, y: 500),
            current: CGPoint(x: 1200, y: 900),
            in: bounds
        )

        XCTAssertTrue(bounds.contains(rect))
        XCTAssertEqual(rect.width / rect.height, RegionAspectConstraint.ratio, accuracy: 0.001)
        XCTAssertEqual(rect.maxX, bounds.maxX, accuracy: 0.001)
    }

    @MainActor
    func testRatioLockedResizeKeepsTheRatio() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rect = CGRect(x: 100, y: 100, width: 960, height: 540)

        let resized = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topRight,
            delta: CGPoint(x: 320, y: 0),
            bounds: screen,
            minimumSize: RegionMath.minimumSelectionSize,
            lockedRatio: RegionAspectConstraint.ratio
        )
        XCTAssertEqual(resized.width / resized.height, RegionAspectConstraint.ratio, accuracy: 0.01)

        // Without the lock the ratio is free to change.
        let unlocked = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topRight,
            delta: CGPoint(x: 320, y: 0),
            bounds: screen,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(unlocked.height, 540)
        XCTAssertEqual(unlocked.width, 1280)
    }

    @MainActor
    func testRatioLockedResizePreservesItsShapeAtScreenEdges() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let rect = CGRect(x: 500, y: 300, width: 160, height: 90)
        let resized = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topRight,
            delta: CGPoint(x: 500, y: 500),
            bounds: bounds,
            minimumSize: RegionMath.minimumSelectionSize,
            lockedRatio: RegionAspectConstraint.ratio
        )

        XCTAssertTrue(bounds.contains(resized))
        XCTAssertEqual(resized.width / resized.height, RegionAspectConstraint.ratio, accuracy: 0.001)
        XCTAssertEqual(resized.maxX, bounds.maxX, accuracy: 0.001)
    }

    @MainActor
    func testSelectionHandleHitTesting() {
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: 100, y: 100), in: rect), .bottomLeft)
        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: 500, y: 100), in: rect), .bottomRight)
        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: 100, y: 400), in: rect), .topLeft)
        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: 500, y: 400), in: rect), .topRight)
        XCTAssertEqual(RegionAdjustment.handle(at: CGPoint(x: 300, y: 250), in: rect), .move)
        XCTAssertNil(RegionAdjustment.handle(at: CGPoint(x: 900, y: 250), in: rect))
    }

    @MainActor
    func testSelectionMoveStaysOnScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        let moved = RegionAdjustment.adjusted(
            rect: rect,
            handle: .move,
            delta: CGPoint(x: 50, y: -30),
            bounds: screen,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(moved, CGRect(x: 150, y: 70, width: 400, height: 300))

        // Dragged past the edge: clamped, not pushed off screen.
        let clamped = RegionAdjustment.adjusted(
            rect: rect,
            handle: .move,
            delta: CGPoint(x: -500, y: -500),
            bounds: screen,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(clamped.minX, 0)
        XCTAssertEqual(clamped.minY, 0)
        XCTAssertEqual(clamped.size, rect.size, "moving must not resize")
    }

    @MainActor
    func testSelectionResizeAnchorsTheOppositeCornerAndEnforcesAMinimum() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let rect = CGRect(x: 100, y: 100, width: 400, height: 300)

        let grown = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topRight,
            delta: CGPoint(x: 100, y: 50),
            bounds: screen,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertEqual(grown, CGRect(x: 100, y: 100, width: 500, height: 350))

        // Dragged back past the anchor: standardized and held at the minimum
        // rather than becoming negative.
        let collapsed = RegionAdjustment.adjusted(
            rect: rect,
            handle: .topRight,
            delta: CGPoint(x: -800, y: -800),
            bounds: screen,
            minimumSize: RegionMath.minimumSelectionSize
        )
        XCTAssertGreaterThanOrEqual(collapsed.width, RegionMath.minimumSelectionSize)
        XCTAssertGreaterThanOrEqual(collapsed.height, RegionMath.minimumSelectionSize)
        XCTAssertTrue(screen.contains(collapsed))
    }

    @MainActor
    func testSelectionReadoutReportsPixelDimensions() {
        XCTAssertEqual(
            RegionSelectionLabel.text(
                for: CGRect(x: 10, y: 20, width: 640, height: 360),
                backingScaleFactor: 2,
                maxHeight: nil,
                codec: .h264
            ),
            "1280 × 720 px"
        )
        XCTAssertEqual(
            RegionSelectionLabel.text(
                for: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                backingScaleFactor: 2,
                maxHeight: 1080,
                codec: .h264
            ),
            "1920 × 1080 px"
        )
    }

    @MainActor
    func testSelectionReadoutStaysOnScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let labelSize = CGSize(width: 90, height: 24)

        // Normal case: centered just above the selection.
        let above = RegionSelectionLabel.origin(
            for: CGRect(x: 800, y: 400, width: 300, height: 200),
            labelSize: labelSize,
            in: screen
        )
        XCTAssertEqual(above.y, 600 + RegionSelectionLabel.margin)
        XCTAssertEqual(above.x, 950 - 45)

        // Selection against the top edge: flipped inside rather than clipped.
        let flipped = RegionSelectionLabel.origin(
            for: CGRect(x: 800, y: 900, width: 300, height: 180),
            labelSize: labelSize,
            in: screen
        )
        XCTAssertLessThanOrEqual(flipped.y + labelSize.height, screen.maxY)

        // Selection against the left edge: kept inside horizontally.
        let clampedLeft = RegionSelectionLabel.origin(
            for: CGRect(x: 0, y: 400, width: 40, height: 40),
            labelSize: labelSize,
            in: screen
        )
        XCTAssertGreaterThanOrEqual(clampedLeft.x, screen.minX)
    }

    @MainActor
    func testGIFSamplingHitsTargetFrameRateForShortClips() {
        let firstID = UUID()
        var edit = TimelineEdit(sourceDuration: 7, initialClipID: firstID)!
        XCTAssertNotNil(edit.splitClip(at: 2))
        XCTAssertTrue(edit.deleteClip(id: firstID))
        let sampling = GIFExport.frames(edit: edit)
        XCTAssertEqual(sampling.times.count, 60, "5 seconds at 12 fps")
        XCTAssertEqual(sampling.times.first ?? -1, 2, accuracy: 0.0001)
        XCTAssertEqual(sampling.delay, 1.0 / GIFExport.frameRate, accuracy: 0.0001)
        XCTAssertLessThan(sampling.times.last ?? .infinity, 7)
    }

    @MainActor
    func testGIFSamplingThinsLongClipsRatherThanTruncatingThem() {
        let sampling = GIFExport.frames(edit: TimelineEdit(sourceDuration: 600)!)
        XCTAssertEqual(sampling.times.count, GIFExport.maxFrames)
        XCTAssertGreaterThan(sampling.times.last ?? 0, 590)
        XCTAssertEqual(sampling.delay, 600 / Double(GIFExport.maxFrames), accuracy: 0.0001)
    }

    @MainActor
    func testGIFSamplingSkipsDeletedClips() {
        var edit = TimelineEdit(sourceDuration: 10)!
        let middleID = edit.splitClip(at: 4)!
        XCTAssertNotNil(edit.splitClip(at: 6))
        XCTAssertTrue(edit.deleteClip(id: middleID))
        let sampling = GIFExport.frames(edit: edit)
        XCTAssertFalse(sampling.times.contains { $0 >= 4 && $0 < 6 })
        XCTAssertEqual(sampling.delay, edit.editedDuration / Double(sampling.times.count), accuracy: 0.0001)
    }

    func testExportsUseHiddenSiblingFilesBeforeAtomicReplacement() {
        let videoOutput = URL(fileURLWithPath: "/tmp/Greendale/demo.mp4")
        let gifOutput = URL(fileURLWithPath: "/tmp/Greendale/demo.gif")

        let videoTemp = ExportFileNaming.temporaryURL(
            for: videoOutput,
            identifier: "Troy"
        )
        let gifTemp = ExportFileNaming.temporaryURL(
            for: gifOutput,
            identifier: "Abed"
        )

        XCTAssertEqual(videoTemp.path(), "/tmp/Greendale/.demo-Troy.mp4")
        XCTAssertEqual(gifTemp.path(), "/tmp/Greendale/.demo-Abed.gif")
        XCTAssertNotEqual(videoTemp, videoOutput)
        XCTAssertNotEqual(gifTemp, gifOutput)
    }

    @MainActor
    func testPerTakeOverridesReplaceOnlyWhatTheyName() {
        let settings = AppSettings.shared
        let originalAudio = settings.recordAudio
        let originalCamera = settings.recordCamera
        defer {
            settings.recordAudio = originalAudio
            settings.recordCamera = originalCamera
        }

        settings.recordAudio = false
        settings.recordCamera = false

        let audioOnly = RecordingOptions(
            settings: settings,
            overrides: RecordingOverrides(recordAudio: true, recordCamera: nil)
        )
        XCTAssertTrue(audioOnly.recordAudio)
        XCTAssertFalse(audioOnly.recordCamera, "an unset override must fall through to the setting")

        settings.recordCamera = true
        let cameraOff = RecordingOptions(
            settings: settings,
            overrides: RecordingOverrides(recordAudio: nil, recordCamera: false)
        )
        XCTAssertFalse(cameraOff.recordCamera)
        XCTAssertNil(cameraOff.cameraDevice, "no camera is opened for a take that turned it off")
    }

    @MainActor
    func testEmptyOverridesLeaveTheSavedDefaultsAlone() {
        let settings = AppSettings.shared
        let plain = RecordingOptions(settings: settings)
        let explicit = RecordingOptions(settings: settings, overrides: .none)

        XCTAssertTrue(RecordingOverrides.none.isEmpty)
        XCTAssertEqual(plain.recordAudio, settings.recordAudio)
        XCTAssertEqual(explicit.recordCamera, settings.recordCamera)
    }

    @MainActor
    func testUnavailableExplicitDevicesDoNotSilentlyUseDefaults() {
        let settings = AppSettings.shared
        let originalAudioID = settings.audioDeviceID
        let originalCameraID = settings.cameraDeviceID
        defer {
            settings.audioDeviceID = originalAudioID
            settings.cameraDeviceID = originalCameraID
        }

        settings.audioDeviceID = "com.greendale.missing-microphone"
        settings.cameraDeviceID = "com.greendale.missing-camera"

        XCTAssertNil(settings.selectedAudioDevice)
        XCTAssertNil(settings.selectedCamera)
    }

    @MainActor
    func testFailedRecordingStartReturnsFalseAndReleasesItsOptions() async {
        let recorder = ScreenRecorder()
        recorder.recordingMode = .display
        recorder.selectedDisplayID = nil

        let started = await recorder.startRecording()

        XCTAssertFalse(started)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.isStarting)
        XCTAssertNil(recorder.activeRecordingOptions)
        XCTAssertEqual(recorder.errorMessage, "No display selected")
    }

    func testRecordingSourceFailuresDescribeTheMissingTrack() {
        XCTAssertEqual(
            RecordingSourceError.cannotConnectInput("microphone").errorDescription,
            "Could not connect the selected microphone."
        )
        XCTAssertEqual(
            RecordingSourceError.cannotConnectOutput("camera").errorDescription,
            "Could not connect the camera output."
        )
        XCTAssertEqual(
            RecordingSourceError.cannotAddAudioTrack.errorDescription,
            "Could not add an audio track to the recording."
        )
        XCTAssertEqual(
            RecordingSourceError.failedToStart(["microphone", "camera"]).errorDescription,
            "Microphone and camera failed to start."
        )
    }

    func testPauseTimelineCutsThePauseEvenWhenNoFramesArriveDuringIt() {
        var pauses = PauseTimeline()
        XCTAssertEqual(pauses.outputTime(forCaptureTime: seconds(5)), seconds(5))

        // A still screen delivers no frames between these presses.
        pauses.pause(at: seconds(10))
        pauses.resume(at: seconds(20))

        XCTAssertEqual(pauses.outputTime(forCaptureTime: seconds(20)), seconds(10))
        XCTAssertEqual(pauses.outputTime(forCaptureTime: seconds(30)), seconds(20))
    }

    func testPauseTimelineDropsSamplesCapturedWhilePaused() {
        var pauses = PauseTimeline()
        pauses.pause(at: seconds(10))

        XCTAssertEqual(pauses.outputTime(forCaptureTime: seconds(9)), seconds(9))
        XCTAssertNil(pauses.outputTime(forCaptureTime: seconds(10)))
        XCTAssertNil(pauses.outputTime(forCaptureTime: seconds(15)))

        pauses.resume(at: seconds(20))

        XCTAssertNil(pauses.outputTime(forCaptureTime: seconds(9)))
        XCTAssertNil(pauses.outputTime(forCaptureTime: seconds(15)))
    }

    func testPauseTimelineAccumulatesPausesAndIgnoresRepeatedPresses() {
        var pauses = PauseTimeline()
        pauses.resume(at: seconds(1))
        XCTAssertEqual(pauses.pausedDuration, .zero)

        pauses.pause(at: seconds(10))
        pauses.pause(at: seconds(12))
        pauses.resume(at: seconds(20))
        pauses.resume(at: seconds(25))
        pauses.pause(at: seconds(30))
        pauses.resume(at: seconds(35))

        XCTAssertEqual(pauses.pausedDuration, seconds(15))
        XCTAssertEqual(pauses.outputTime(forCaptureTime: seconds(40)), seconds(25))
    }

    private func seconds(_ value: Double) -> CMTime {
        CMTime(seconds: value, preferredTimescale: 600)
    }

    @MainActor
    func testAudioLevelScaleMapsDecibelsOntoTheMeter() {
        XCTAssertEqual(AudioLevelScale.normalized(decibels: 0), 1, accuracy: 0.0001)
        XCTAssertEqual(AudioLevelScale.normalized(decibels: -30), 0.5, accuracy: 0.0001)
        XCTAssertEqual(AudioLevelScale.normalized(decibels: AudioLevelScale.floorDecibels), 0, accuracy: 0.0001)

        // Below the floor and out of range readings clamp rather than
        // producing a negative or oversized bar.
        XCTAssertEqual(AudioLevelScale.normalized(decibels: -120), 0, accuracy: 0.0001)
        XCTAssertEqual(AudioLevelScale.normalized(decibels: 12), 1, accuracy: 0.0001)
        XCTAssertEqual(AudioLevelScale.normalized(decibels: -.infinity), 0)
        XCTAssertEqual(AudioLevelScale.normalized(decibels: .nan), 0)
    }

    @MainActor
    func testAudioLevelAudibilityDistinguishesSilenceFromSpeech() {
        // Room tone sits near the floor; speech is well above it.
        XCTAssertFalse(AudioLevelScale.isAudible(level: AudioLevelScale.normalized(decibels: -58)))
        XCTAssertTrue(AudioLevelScale.isAudible(level: AudioLevelScale.normalized(decibels: -20)))
    }

    @MainActor
    func testBackgroundPresetsCoverSolidAndGradientFills() {
        var solids = 0
        var gradients = 0
        var keys = Set<String>()

        for background in AppSettings.WindowBackground.allCases {
            switch background.fill {
            case .solid: solids += 1
            case .linearGradient: gradients += 1
            }
            keys.insert(background.fill.cacheKey)
        }

        XCTAssertGreaterThan(solids, 0)
        XCTAssertGreaterThan(gradients, 0)
        // Distinct cache keys, or one background would render as another.
        XCTAssertEqual(keys.count, AppSettings.WindowBackground.allCases.count)
    }

    @MainActor
    func testFramedWindowCanvasIsPaddedCenteredAndEvenSized() {
        let content = CGSize(width: 1440, height: 900)
        let padding = WindowFrameLayout.padding(contentSize: content)
        let canvas = WindowFrameLayout.canvasSize(contentSize: content)
        let origin = WindowFrameLayout.contentOrigin(contentSize: content)

        XCTAssertEqual(canvas.width.truncatingRemainder(dividingBy: 2), 0, "encoders reject odd dimensions")
        XCTAssertEqual(canvas.height.truncatingRemainder(dividingBy: 2), 0)
        XCTAssertGreaterThan(canvas.width, content.width)
        XCTAssertGreaterThan(canvas.height, content.height)
        XCTAssertEqual(canvas.width, (content.width + padding * 2).rounded())

        // Centered: the same margin on both sides.
        XCTAssertEqual(origin.x, (canvas.width - content.width) / 2, accuracy: 1)
        XCTAssertEqual(origin.y, (canvas.height - content.height) / 2, accuracy: 1)
    }

    @MainActor
    func testFramedWindowCanvasHandlesOddContentSizes() {
        let canvas = WindowFrameLayout.canvasSize(contentSize: CGSize(width: 1001, height: 667))
        XCTAssertEqual(canvas.width.truncatingRemainder(dividingBy: 2), 0)
        XCTAssertEqual(canvas.height.truncatingRemainder(dividingBy: 2), 0)
    }

    @MainActor
    func testFramedWindowContentFitsTheFinalCanvasWithinCodecLimits() {
        let dimensions = ScreenRecorder.framedContentDimensionsFitting(
            width: 4096,
            height: 2304,
            maxSize: h264Limits
        )
        let canvas = WindowFrameLayout.canvasSize(
            contentSize: CGSize(width: dimensions.width, height: dimensions.height)
        )

        XCTAssertLessThan(dimensions.width, 4096)
        XCTAssertLessThanOrEqual(canvas.width, h264Limits.width)
        XCTAssertLessThanOrEqual(canvas.height, h264Limits.height)
        XCTAssertEqual(dimensions.width % 2, 0)
        XCTAssertEqual(dimensions.height % 2, 0)
        XCTAssertEqual(
            Double(dimensions.width) / Double(dimensions.height),
            16.0 / 9.0,
            accuracy: 0.01
        )

        let p1080Dimensions = ScreenRecorder.framedContentDimensionsFitting(
            width: 1920,
            height: 1080,
            maxSize: CGSize(width: h264Limits.width, height: 1080)
        )
        let p1080Canvas = WindowFrameLayout.canvasSize(
            contentSize: CGSize(
                width: p1080Dimensions.width,
                height: p1080Dimensions.height
            )
        )
        XCTAssertLessThanOrEqual(p1080Canvas.height, 1080)
    }

    func testRawFrameFallbackIsRejectedForFramedOutput() {
        XCTAssertTrue(FrameFallbackLogic.canAppendRawFrame(hasWindowFrame: false))
        XCTAssertFalse(FrameFallbackLogic.canAppendRawFrame(hasWindowFrame: true))
    }

    @MainActor
    func testFramingAppliesOnlyToWindowRecordings() {
        var options = RecordingOptions(settings: AppSettings.shared)
        options.frameWindowRecordings = true

        XCTAssertNotNil(
            ScreenRecorder.windowFrame(for: .window, captureWidth: 1280, captureHeight: 720, options: options)
        )
        XCTAssertNil(
            ScreenRecorder.windowFrame(for: .display, captureWidth: 1280, captureHeight: 720, options: options)
        )
        XCTAssertNil(
            ScreenRecorder.windowFrame(for: .region, captureWidth: 1280, captureHeight: 720, options: options)
        )

        options.frameWindowRecordings = false
        XCTAssertNil(
            ScreenRecorder.windowFrame(for: .window, captureWidth: 1280, captureHeight: 720, options: options)
        )
    }

    @MainActor
    func testCursorMapsFromGlobalScreenSpaceIntoTheFrame() {
        // A capture area on a second display, offset from the global origin.
        let bounds = CGRect(x: 1440, y: 200, width: 1280, height: 720)

        let centre = CursorHighlightLayout.framePoint(
            cursor: CGPoint(x: 1440 + 640, y: 200 + 360),
            bounds: bounds,
            frameWidth: 2560,
            frameHeight: 1440
        )
        XCTAssertEqual(centre?.x ?? 0, 1280, accuracy: 0.001)
        XCTAssertEqual(centre?.y ?? 0, 720, accuracy: 0.001)

        let origin = CursorHighlightLayout.framePoint(
            cursor: CGPoint(x: 1440, y: 200),
            bounds: bounds,
            frameWidth: 2560,
            frameHeight: 1440
        )
        XCTAssertEqual(origin?.x ?? -1, 0, accuracy: 0.001)
        XCTAssertEqual(origin?.y ?? -1, 0, accuracy: 0.001)
    }

    @MainActor
    func testCursorOutsideTheCaptureAreaIsNotHighlighted() {
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 720)
        XCTAssertNil(
            CursorHighlightLayout.framePoint(
                cursor: CGPoint(x: 2000, y: 360),
                bounds: bounds,
                frameWidth: 1280,
                frameHeight: 720
            )
        )
        XCTAssertNil(
            CursorHighlightLayout.framePoint(
                cursor: CGPoint(x: 100, y: 100),
                bounds: .zero,
                frameWidth: 1280,
                frameHeight: 720
            )
        )
    }

    @MainActor
    func testClickHighlightScalesWithFrameHeightButHasAFloor() {
        XCTAssertEqual(CursorHighlightLayout.diameter(frameHeight: 1080), 59)
        XCTAssertGreaterThan(
            CursorHighlightLayout.diameter(frameHeight: 2160),
            CursorHighlightLayout.diameter(frameHeight: 1080)
        )
        // Tiny area recordings still get a visible mark.
        XCTAssertEqual(
            CursorHighlightLayout.diameter(frameHeight: 100),
            CursorHighlightLayout.minimumDiameter
        )
    }

    @MainActor
    func testResolutionCapPreservesAspectRatioAndEvenDimensions() {
        // A Retina 16:10 display captured at 2x, capped to 1080p.
        let capped = ScreenRecorder.outputDimensions(width: 3456, height: 2160, maxHeight: 1080, codec: .h264)
        XCTAssertEqual(capped.height, 1080)
        XCTAssertEqual(capped.width, 1728)
        XCTAssertEqual(capped.width % 2, 0)
        XCTAssertEqual(capped.height % 2, 0)

        // Already below the cap: left alone.
        let small = ScreenRecorder.outputDimensions(width: 1280, height: 720, maxHeight: 1080, codec: .h264)
        XCTAssertEqual(small.width, 1280)
        XCTAssertEqual(small.height, 720)

        // Native: only the encoder's own limits apply.
        let native = ScreenRecorder.outputDimensions(width: 5120, height: 2880, maxHeight: nil, codec: .h264)
        XCTAssertEqual(
            native.width,
            ScreenRecorder.dimensionsFitting(
                width: 5120,
                height: 2880,
                maxSize: AppSettings.VideoCodec.h264.maxDimensions
            ).width
        )
    }

    @MainActor
    func testResolutionCapStillObeysEncoderLimits() {
        // 1440p on an ultra-wide is still within the H.264 width ceiling only
        // because the cap runs first; verify both limits are applied.
        let wide = ScreenRecorder.outputDimensions(width: 10240, height: 2880, maxHeight: 1440, codec: .h264)
        XCTAssertLessThanOrEqual(wide.width, 4096)
        XCTAssertLessThanOrEqual(wide.height, 1440)
        XCTAssertEqual(wide.width % 2, 0)
        XCTAssertEqual(wide.height % 2, 0)
    }

    @MainActor
    func testHevcAllowsLargerFramesThanH264() {
        let h264 = AppSettings.VideoCodec.h264.maxDimensions
        let hevc = AppSettings.VideoCodec.hevc.maxDimensions
        XCTAssertGreaterThan(hevc.width, h264.width)
        XCTAssertGreaterThan(hevc.height, h264.height)

        // A 5K display fits natively under HEVC but is scaled down for H.264.
        let underHevc = ScreenRecorder.outputDimensions(width: 5120, height: 2880, maxHeight: nil, codec: .hevc)
        let underH264 = ScreenRecorder.outputDimensions(width: 5120, height: 2880, maxHeight: nil, codec: .h264)
        XCTAssertEqual(underHevc.width, 5120)
        XCTAssertLessThan(underH264.width, 5120)
    }

    @MainActor
    func testOnlyH264CarriesAnExplicitProfileLevel() {
        // AVVideoProfileLevelH264HighAutoLevel is not a valid value for HEVC,
        // so HEVC must be left to choose its own.
        XCTAssertEqual(AppSettings.VideoCodec.h264.profileLevel, AVVideoProfileLevelH264HighAutoLevel)
        XCTAssertNil(AppSettings.VideoCodec.hevc.profileLevel)
        XCTAssertEqual(AppSettings.VideoCodec.hevc.avCodec, .hevc)
    }

    @MainActor
    func testVideoResolutionHeights() {
        XCTAssertNil(AppSettings.VideoResolution.native.maxHeight)
        XCTAssertEqual(AppSettings.VideoResolution.p720.maxHeight, 720)
        XCTAssertEqual(AppSettings.VideoResolution.p1080.maxHeight, 1080)
        XCTAssertEqual(AppSettings.VideoResolution.p1440.maxHeight, 1440)
    }

    @MainActor
    func testVideoQualityIsNamedByOutcomeAndScalesWithTheFrame() {
        let levels = AppSettings.VideoQuality.allCases
        XCTAssertEqual(levels.map(\.displayName), ["Smaller file", "Balanced", "High", "Best"])
        XCTAssertEqual(levels.map(\.encoderQuality), levels.map(\.encoderQuality).sorted())

        let balanced = AppSettings.VideoQuality.medium
        let at1080p = balanced.estimatedBitrate(width: 1920, height: 1080, frameRate: 30)
        XCTAssertEqual(balanced.estimatedBitrate(width: 3840, height: 2160, frameRate: 30), at1080p * 4)
        XCTAssertEqual(balanced.estimatedBitrate(width: 1920, height: 1080, frameRate: 60), at1080p * 2)
        XCTAssertLessThan(
            AppSettings.VideoQuality.low.estimatedBitrate(width: 1920, height: 1080, frameRate: 30),
            at1080p
        )
        XCTAssertEqual(balanced.estimatedBitrate(width: 0, height: 1080, frameRate: 30), 0)
    }

    func testVideoEncoderSettingsTargetQualityWithABitrateFallback() throws {
        let targeted = VideoEncoderSettings.output(
            width: 1920, height: 1080, codec: .h264, quality: .high, estimatedBitrate: 9_000_000, targetsQuality: true)
        let targetedCompression = try XCTUnwrap(targeted[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(targetedCompression[AVVideoQualityKey] as? Double, AppSettings.VideoQuality.high.encoderQuality)
        XCTAssertNil(targetedCompression[AVVideoAverageBitRateKey])
        XCTAssertEqual(targetedCompression[AVVideoProfileLevelKey] as? String, AVVideoProfileLevelH264HighAutoLevel)

        let fallback = VideoEncoderSettings.output(
            width: 1920, height: 1080, codec: .hevc, quality: .high, estimatedBitrate: 9_000_000, targetsQuality: false)
        let fallbackCompression = try XCTUnwrap(fallback[AVVideoCompressionPropertiesKey] as? [String: Any])
        XCTAssertEqual(fallbackCompression[AVVideoAverageBitRateKey] as? Int, 9_000_000)
        XCTAssertNil(fallbackCompression[AVVideoQualityKey])
        XCTAssertNil(fallbackCompression[AVVideoProfileLevelKey])
        XCTAssertEqual(fallback[AVVideoWidthKey] as? Int, 1920)
    }

    @MainActor
    func testStoredSettingRawValuesAreStableKeys() {
        XCTAssertEqual(AppSettings.VideoQuality.medium.rawValue, "medium")
        XCTAssertEqual(AppSettings.AudioSource.systemAudio.rawValue, "systemAudio")
        XCTAssertEqual(AppSettings.CameraOverlayPosition.bottomRight.rawValue, "bottomRight")
        XCTAssertEqual(AppSettings.CameraOverlaySize.large.rawValue, "large")
        XCTAssertEqual(AppSettings.CameraOverlayShape.circle.rawValue, "circle")
        XCTAssertEqual(AppSettings.TextOverlayPosition.center.rawValue, "center")
    }

    @MainActor
    func testStoredSettingDecodingAcceptsStableKeysAndLegacyLabels() {
        XCTAssertEqual(AppSettings.VideoQuality.fromStored("medium"), .medium)
        XCTAssertEqual(AppSettings.VideoQuality.fromStored("Medium (10 Mbps)"), .medium)
        XCTAssertEqual(AppSettings.VideoQuality.fromStored("Low (5 Mbps)"), .low)
        XCTAssertEqual(AppSettings.VideoQuality.fromStored("Best"), .maximum)
        XCTAssertNil(AppSettings.VideoQuality.fromStored("bogus"))
        XCTAssertNil(AppSettings.VideoQuality.fromStored(nil))

        XCTAssertEqual(AppSettings.CameraOverlayPosition.fromStored("Bottom Right"), .bottomRight)
        XCTAssertEqual(AppSettings.CameraOverlaySize.fromStored("Large"), .large)
        XCTAssertEqual(AppSettings.CameraOverlayShape.fromStored("Circle"), .circle)
        XCTAssertEqual(AppSettings.CameraOverlayShape.fromStored("rectangle"), .roundedSquare)
        XCTAssertEqual(AppSettings.CameraOverlayShape.fromStored("Rectangle"), .roundedSquare)
        XCTAssertEqual(AppSettings.CameraOverlayShape.roundedSquare.displayName, "Rounded Square")
        XCTAssertEqual(AppSettings.TextOverlayPosition.fromStored("Center"), .center)
        XCTAssertEqual(AppSettings.AudioSource.fromStored("System Audio"), .systemAudio)
        XCTAssertEqual(AppSettings.AudioSource.fromStored("microphone"), .microphone)
    }

    @MainActor
    func testHotkeyActionIdentifiersAreDistinctAndNonZero() {
        let ids = HotkeyAction.allCases.map(\.rawValue)
        XCTAssertEqual(Set(ids).count, ids.count, "Carbon needs a distinct id per hot key")
        XCTAssertFalse(ids.contains(0), "0 is reserved as an unset EventHotKeyID")
        XCTAssertEqual(HotkeyAction.toggleRecording.rawValue, 1)
        XCTAssertEqual(HotkeyAction.discardRecording.rawValue, 2)
        XCTAssertEqual(HotkeyAction.pauseRecording.rawValue, 3)
        XCTAssertEqual(HotkeyAction.openRecordingPicker.rawValue, 4)
        XCTAssertNil(HotkeyAction.openRecordingPicker.defaultCombo)
    }

    @MainActor
    func testDefaultShortcutsDoNotCollide() {
        let defaults = HotkeyAction.allCases.compactMap(\.defaultCombo)
        XCTAssertEqual(Set(defaults.map(\.displayString)).count, defaults.count)
        XCTAssertTrue(defaults.allSatisfy(\.isUsableGlobalShortcut))
    }

    @MainActor
    func testAssigningATakenShortcutIsRefused() {
        let settings = AppSettings.shared
        let originalToggle = settings.recordingHotkey
        let originalDiscard = settings.discardHotkey
        defer {
            settings.recordingHotkey = originalToggle
            settings.discardHotkey = originalDiscard
            settings.hotkeyError = nil
        }

        settings.setHotkey(.default, for: .toggleRecording)
        settings.setHotkey(.discardDefault, for: .discardRecording)
        XCTAssertNil(settings.hotkeyError)

        // Carbon would refuse the second registration and leave one shortcut
        // silently dead, so the assignment is rejected up front instead.
        settings.setHotkey(.default, for: .discardRecording)
        XCTAssertEqual(settings.discardHotkey, .discardDefault)
        XCTAssertNotNil(settings.hotkeyError)
        XCTAssertTrue(settings.hotkeyError?.contains("toggle recording") ?? false)
    }

    @MainActor
    func testTurnedOffShortcutSurvivesReloadButMissingOneUsesTheDefault() throws {
        let suiteName = "com.rselbach.reel.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let custom = AppSettings.HotkeyCombo(keyCode: KeyCode.f5, modifiers: 0x100000)

        XCTAssertEqual(AppSettings.loadHotkey(from: defaults, key: "missing", fallback: .default), .default)

        defaults.set(try JSONEncoder().encode(AppSettings.HotkeyCombo?.none), forKey: "off")
        XCTAssertNil(AppSettings.loadHotkey(from: defaults, key: "off", fallback: .default))

        defaults.set(try JSONEncoder().encode(custom), forKey: "custom")
        XCTAssertEqual(AppSettings.loadHotkey(from: defaults, key: "custom", fallback: .default), custom)

        defaults.set(Data("not json".utf8), forKey: "garbage")
        XCTAssertEqual(AppSettings.loadHotkey(from: defaults, key: "garbage", fallback: .default), .default)
    }

    @MainActor
    func testTurningOffAShortcutUnregistersItUntilDefaultsAreRestored() {
        let settings = AppSettings.shared
        let originals = HotkeyAction.allCases.map { ($0, settings.hotkey(for: $0)) }
        defer {
            settings.recordingHotkey = originals[0].1
            settings.discardHotkey = originals[1].1
            settings.pauseHotkey = originals[2].1
            settings.openPickerHotkey = originals[3].1
            settings.hotkeyError = nil
        }
        settings.resetHotkeys { _ in true }

        var registered: [AppSettings.HotkeyCombo?] = []
        settings.setHotkey(nil, for: .discardRecording) { combo, _ in
            registered.append(combo)
            return true
        }

        XCTAssertEqual(registered, [nil])
        XCTAssertNil(settings.discardHotkey)
        XCTAssertNil(settings.hotkeyError)
        XCTAssertFalse(settings.usesDefaultHotkeys)

        settings.setHotkey(.discardDefault, for: .toggleRecording) { _, _ in true }
        XCTAssertEqual(settings.recordingHotkey, .discardDefault, "a turned-off shortcut frees its combination")

        settings.resetHotkeys { _ in true }
        XCTAssertTrue(settings.usesDefaultHotkeys)
    }

    @MainActor
    func testFailedHotkeyRegistrationDoesNotSaveTheShortcut() {
        let settings = AppSettings.shared
        let original = settings.recordingHotkey
        defer {
            settings.recordingHotkey = original
            settings.hotkeyError = nil
        }

        let replacement = AppSettings.HotkeyCombo(
            keyCode: KeyCode.f12,
            modifiers: 0x100000
        )
        settings.setHotkey(replacement, for: .toggleRecording) { _, _ in false }

        XCTAssertEqual(settings.recordingHotkey, original)
        XCTAssertEqual(
            settings.hotkeyError,
            "Could not register ⌘F12. It may already be used by macOS or another app."
        )
    }

    @MainActor
    func testRestoringDefaultHotkeysRegistersAndSavesAllActions() {
        let settings = AppSettings.shared
        let originals = HotkeyAction.allCases.map { ($0, settings.hotkey(for: $0)) }
        defer {
            settings.recordingHotkey = originals[0].1
            settings.discardHotkey = originals[1].1
            settings.pauseHotkey = originals[2].1
            settings.openPickerHotkey = originals[3].1
            settings.hotkeyError = nil
        }

        settings.recordingHotkey = .init(keyCode: KeyCode.f1, modifiers: 0x100000)
        settings.discardHotkey = .init(keyCode: KeyCode.f2, modifiers: 0x100000)
        settings.pauseHotkey = .init(keyCode: KeyCode.f3, modifiers: 0x100000)
        settings.openPickerHotkey = .init(keyCode: KeyCode.f4, modifiers: 0x100000)
        var registered: [HotkeyAction: AppSettings.HotkeyCombo] = [:]

        settings.resetHotkeys {
            registered = $0
            return true
        }

        XCTAssertTrue(settings.usesDefaultHotkeys)
        XCTAssertNil(settings.openPickerHotkey)
        XCTAssertEqual(
            registered,
            Dictionary(
                uniqueKeysWithValues: HotkeyAction.allCases.compactMap { action in
                    action.defaultCombo.map { (action, $0) }
                }
            )
        )
    }

    @MainActor
    func testFailedDefaultHotkeyRestoreLeavesEveryShortcutUntouched() {
        let settings = AppSettings.shared
        let originals = HotkeyAction.allCases.map { ($0, settings.hotkey(for: $0)) }
        defer {
            settings.recordingHotkey = originals[0].1
            settings.discardHotkey = originals[1].1
            settings.pauseHotkey = originals[2].1
            settings.openPickerHotkey = originals[3].1
            settings.hotkeyError = nil
        }

        settings.recordingHotkey = .init(keyCode: KeyCode.f1, modifiers: 0x100000)
        settings.discardHotkey = .init(keyCode: KeyCode.f2, modifiers: 0x100000)
        settings.pauseHotkey = .init(keyCode: KeyCode.f3, modifiers: 0x100000)
        let customized = HotkeyAction.allCases.map { settings.hotkey(for: $0) }

        settings.resetHotkeys { _ in false }

        XCTAssertEqual(HotkeyAction.allCases.map { settings.hotkey(for: $0) }, customized)
        XCTAssertEqual(settings.hotkeyError, HotkeyRegistrationText.defaultsMessage)
    }

    @MainActor
    func testHotkeyDisplayStringForDefaultShortcut() {
        XCTAssertEqual(AppSettings.HotkeyCombo.default.displayString, "⇧⌘R")
    }

    @MainActor
    func testHotkeyDisplayStringUsesFallbackForUnknownKeyCode() {
        let combo = AppSettings.HotkeyCombo(keyCode: 255, modifiers: 0x100000)
        XCTAssertEqual(combo.displayString, "⌘Key 255")
        XCTAssertFalse(combo.isUsableGlobalShortcut)
    }

    @MainActor
    func testHotkeyRequiresCommandControlOrOptionModifier() {
        XCTAssertTrue(AppSettings.HotkeyCombo(keyCode: KeyCode.r, modifiers: 0x100000).isUsableGlobalShortcut)
        XCTAssertTrue(AppSettings.HotkeyCombo(keyCode: KeyCode.r, modifiers: 0x40000).isUsableGlobalShortcut)
        XCTAssertTrue(AppSettings.HotkeyCombo(keyCode: KeyCode.r, modifiers: 0x80000).isUsableGlobalShortcut)
        XCTAssertTrue(AppSettings.HotkeyCombo.default.isUsableGlobalShortcut)
    }

    @MainActor
    func testHotkeyRejectsShiftOnlyShortcut() {
        XCTAssertFalse(AppSettings.HotkeyCombo(keyCode: KeyCode.r, modifiers: 0x20000).isUsableGlobalShortcut)
        XCTAssertFalse(AppSettings.HotkeyCombo(keyCode: KeyCode.r, modifiers: 0).isUsableGlobalShortcut)
    }

    @MainActor
    func testHotkeyRecorderDecisionCancelsOnEscape() {
        XCTAssertEqual(
            HotkeyRecorderLogic.decision(keyCode: KeyCode.escape, modifierFlags: []),
            .cancel
        )
    }

    @MainActor
    func testHotkeyRecorderDecisionPassesThroughPlainKeys() {
        XCTAssertEqual(
            HotkeyRecorderLogic.decision(keyCode: KeyCode.r, modifierFlags: []),
            .passThrough
        )
    }

    @MainActor
    func testHotkeyRecorderDecisionRejectsShiftOnlyShortcut() {
        XCTAssertEqual(
            HotkeyRecorderLogic.decision(keyCode: KeyCode.r, modifierFlags: [.shift]),
            .reject
        )
    }

    @MainActor
    func testHotkeyRecorderDecisionRejectsUnsupportedKeys() {
        XCTAssertEqual(
            HotkeyRecorderLogic.decision(keyCode: 255, modifierFlags: [.command]),
            .reject
        )
    }

    @MainActor
    func testHotkeyRecorderDecisionRecordsUsableShortcutWithMaskedModifiers() {
        XCTAssertEqual(
            HotkeyRecorderLogic.decision(keyCode: KeyCode.r, modifierFlags: [.command, .shift, .capsLock]),
            .record(keyCode: KeyCode.r, modifiers: 0x120000)
        )
    }

    @MainActor
    func testFrameRateSanitizationUsesSafeFallback() {
        XCTAssertEqual(AppSettings.sanitizedFrameRate(0), 30)
        XCTAssertEqual(AppSettings.sanitizedFrameRate(30), 30)
        XCTAssertEqual(AppSettings.sanitizedFrameRate(60), 60)
        XCTAssertEqual(AppSettings.sanitizedFrameRate(45), 30)
        XCTAssertEqual(AppSettings.defaultFrameRate, 30)
    }

    func testGitInfoURLValidation() {
        XCTAssertNotNil(GitInfo.commitURL(for: "abc1234"))
        XCTAssertNil(GitInfo.commitURL(for: "dev"))
        XCTAssertNil(GitInfo.commitURL(for: ""))
        XCTAssertNil(GitInfo.commitURL(for: "zzzzzzzz"))
        XCTAssertNil(GitInfo.commitURL(for: "   dev   \n"))
    }

    func testGitInfoNormalizesWhitespaceBeforeValidation() {
        let url = GitInfo.commitURL(for: "   deadbeef   ")
        XCTAssertNotNil(url)
        XCTAssertEqual(url?.absoluteString, "https://github.com/rselbach/reel/commit/deadbeef")
    }

    func testPrivacySettingsLinksTargetEachPane() {
        let prefix = "x-apple.systempreferences:com.apple.preference.security?"
        XCTAssertEqual(PrivacyPermission.screenRecording.settingsURL?.absoluteString, prefix + "Privacy_ScreenCapture")
        XCTAssertEqual(PrivacyPermission.microphone.settingsURL?.absoluteString, prefix + "Privacy_Microphone")
        XCTAssertEqual(PrivacyPermission.camera.settingsURL?.absoluteString, prefix + "Privacy_Camera")
        XCTAssertEqual(PrivacyPermission.allCases.filter(\.acceptsDroppedApp), [.screenRecording])
    }

    func testPermissionTextNamesEachWayOutOfAMissingPermission() {
        XCTAssertEqual(PermissionText.required, "Screen Recording Permission Required")
        XCTAssertEqual(PermissionText.grantAccess, "Grant Access...")
        XCTAssertEqual(PermissionText.grant, "Grant...")
        XCTAssertEqual(PermissionText.relaunch, "Relaunch Reel")
        XCTAssertTrue(PermissionText.dragHint.contains("Drag the Reel icon"))
        XCTAssertTrue(PermissionText.relaunchHint.contains("Relaunch Reel"))
        XCTAssertEqual(PermissionText.openSettingsFailedTitle, "Could not open System Settings")
        XCTAssertEqual(PermissionText.relaunchFailedTitle, "Could not relaunch Reel")
        XCTAssertEqual(
            PermissionError.systemSettingsUnavailable(.microphone).errorDescription,
            "Open System Settings, then go to Privacy & Security → Microphone."
        )
    }

    func testAppMenuTextMatchesRecordingAndStandardMenuItems() {
        XCTAssertEqual(AppMenuText.startRecording, "Start Recording...")
        XCTAssertEqual(AppMenuText.recordingInProgress, "● Recording...")
        XCTAssertEqual(AppMenuText.stopRecording, "Stop Recording")
        XCTAssertEqual(AppMenuText.aboutReel, "About Reel")
        XCTAssertEqual(AppMenuText.settings, "Settings...")
        XCTAssertEqual(AppMenuText.quitReel, "Quit Reel")
        XCTAssertEqual(AppMenuText.hotkeyError, "Hotkey Error")
    }

    func testAppMenuTextMatchesWindowTitlesAndPreviewWarnings() {
        XCTAssertEqual(AppMenuText.newRecordingTitle, "New Recording")
        XCTAssertEqual(AppMenuText.settingsWindowTitle, "Reel Settings")
        XCTAssertEqual(AppMenuText.couldNotRevealRecording, "Could not reveal recording")
        XCTAssertEqual(AppMenuText.couldNotDeleteRecording, "Could not move recording to Trash")
    }

    func testPostRecordingTextMatchesPreviewActions() {
        XCTAssertEqual(PostRecordingText.loading, "Loading...")
        XCTAssertEqual(PostRecordingText.revealInFinder, "Reveal in Finder")
        XCTAssertEqual(PostRecordingText.delete, "Move to Trash...")
        XCTAssertEqual(PostRecordingText.confirmDelete, "Move to Trash")
        XCTAssertEqual(PostRecordingText.export, "Export")
        XCTAssertEqual(PostRecordingText.exportEdited, "Edited Video...")
        XCTAssertEqual(PostRecordingText.exportSmaller, "Smaller Copy (720p)...")
        XCTAssertEqual(PostRecordingText.exportGIF, "Animated GIF...")
        XCTAssertEqual(PostRecordingText.share, "Share")
        XCTAssertEqual(PostRecordingText.timeline, "Timeline")
        XCTAssertEqual(PostRecordingText.zoomSettings, "Zoom Settings...")
        XCTAssertEqual(PostRecordingText.splitClipAtPlayhead, "Split Clip at Playhead")
        XCTAssertEqual(PostRecordingText.split, "Split")
        XCTAssertEqual(PostRecordingText.splitHelp, "Split the clip at the playhead (⌘B)")
        XCTAssertEqual(PostRecordingText.deleteClip, "Delete Clip")
        XCTAssertEqual(PostRecordingText.restoreClip, "Restore Clip")
        XCTAssertEqual(PostRecordingText.backFiveSeconds, "Back 5 seconds")
        XCTAssertEqual(PostRecordingText.forwardFiveSeconds, "Forward 5 seconds")
        XCTAssertEqual(PostRecordingText.play, "Play")
        XCTAssertEqual(PostRecordingText.pause, "Pause")
        XCTAssertEqual(PostRecordingText.done, "Done")
        XCTAssertEqual(PostRecordingText.recordAgain, "Record Again")
        XCTAssertEqual(PostRecordingText.changeTarget, "Change Target...")
        XCTAssertEqual(PostRecordingText.deleteConfirmationTitle, "Move recording to Trash?")
        XCTAssertEqual(PostRecordingText.deleteConfirmationMessage, "You can recover it from the Trash.")
    }

    func testSettingsTextMatchesGeneralRecordingAndShortcutControls() {
        XCTAssertEqual(SettingsText.launchAtLogin, "Launch at login")
        XCTAssertEqual(SettingsText.saveRecordingsTo, "Save recordings to")
        XCTAssertEqual(SettingsText.askEachTime, "Ask each time")
        XCTAssertEqual(SettingsText.fixedFolder, "Fixed folder")
        XCTAssertEqual(
            SettingsText.outputDirectoryNotWritable, "Cannot write to selected folder. Pick another location.")
        XCTAssertEqual(SettingsText.whenRecordingEnds, "When a recording ends")
        XCTAssertEqual(SettingsText.recordAudio, "Record audio")
        XCTAssertEqual(SettingsText.recordCamera, "Record camera overlay")
        XCTAssertEqual(SettingsText.addTextOverlay, "Add text overlay")
        XCTAssertEqual(SettingsText.defaultDevice, "Default")
        XCTAssertEqual(SettingsText.unavailableDevice, "Unavailable device")
        XCTAssertEqual(SettingsText.pressShortcut, "Press shortcut...")
        XCTAssertEqual(SettingsText.restoreDefaultShortcuts, "Restore Default Shortcuts")
    }

    func testPermissionStateFollowsWhatTheUserMustDoNext() {
        XCTAssertTrue(WelcomeText.menuBarExplainer.contains("choose what to record"))
        XCTAssertEqual(PermissionState.screenRecording(inEffect: true, allowedInSettings: false), .granted)
        XCTAssertEqual(PermissionState.screenRecording(inEffect: true, allowedInSettings: true), .granted)
        XCTAssertEqual(PermissionState.screenRecording(inEffect: false, allowedInSettings: true), .needsRelaunch)
        XCTAssertEqual(PermissionState.screenRecording(inEffect: false, allowedInSettings: false), .missing)
        XCTAssertEqual(PermissionState(.authorized), .granted)
        XCTAssertEqual(PermissionState(.notDetermined), .notRequested)
        XCTAssertEqual(PermissionState(.denied), .missing)
        XCTAssertEqual(PermissionState(.restricted), .missing)
    }

    func testGuidePlacesTheWindowBesideSystemSettings() {
        let visible = NSRect(x: 0, y: 0, width: 1800, height: 1100)
        let size = NSSize(width: 480, height: 600)

        let roomOnRight = GuideLayout.frame(
            for: size, beside: NSRect(x: 200, y: 300, width: 700, height: 650), in: visible)
        XCTAssertEqual(roomOnRight, NSRect(x: 916, y: 350, width: 480, height: 600))

        let roomOnLeft = GuideLayout.frame(
            for: size, beside: NSRect(x: 1000, y: 300, width: 700, height: 650), in: visible)
        XCTAssertEqual(roomOnLeft.maxX, 1000 - GuideLayout.gap)

        let noRoom = GuideLayout.frame(
            for: size, beside: NSRect(x: 400, y: 0, width: 1000, height: 400), in: visible)
        XCTAssertEqual(noRoom, NSRect(x: 1320, y: 0, width: 480, height: 600))

        let target = GuideLayout.dropTarget(in: NSRect(x: 100, y: 100, width: 1000, height: 1000))
        XCTAssertEqual(target, NSPoint(x: 720, y: 650))
    }

    func testAfterRecordingActionMatchesWhatFinalizationDoes() {
        for action in AfterRecordingAction.allCases {
            XCTAssertEqual(
                AfterRecordingAction(showPreview: action.showsPreview, openFinder: action.revealsInFinder),
                action
            )
        }
        XCTAssertEqual(AfterRecordingAction(showPreview: true, openFinder: true), .showPreview)
        XCTAssertEqual(AfterRecordingAction(showPreview: false, openFinder: true), .revealInFinder)
        XCTAssertEqual(AfterRecordingAction(showPreview: false, openFinder: false), .nothing)
        for showPreview in [true, false] {
            for openFinder in [true, false] {
                let action = AfterRecordingAction(showPreview: showPreview, openFinder: openFinder)
                XCTAssertEqual(
                    action.revealsInFinder,
                    RecordingFinalizationLogic.shouldRevealInFinder(
                        openFinderAfterRecording: openFinder,
                        showPreviewAfterRecording: showPreview
                    )
                )
            }
        }
    }

    @MainActor
    func testSettingsPanesSplitRecordingIntoFocusedTabs() throws {
        XCTAssertEqual(
            SettingsPane.allCases.map(\.title),
            ["General", "Video", "Audio", "Overlays", "Shortcuts"]
        )
        for pane in SettingsPane.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: pane.symbolName, accessibilityDescription: nil), pane.title)
        }

        let tabs = SettingsPane.makeTabViewController()
        XCTAssertEqual(tabs.tabStyle, .toolbar)
        XCTAssertEqual(tabs.tabViewItems.map(\.label), SettingsPane.allCases.map(\.title))

        let recordingTabs = SettingsPane.makeTabViewController(
            isRecording: true,
            failedHotkeyActions: [.toggleRecording]
        )
        XCTAssertEqual(recordingTabs.tabViewItems.count, SettingsPane.allCases.count)
    }

    @MainActor
    func testSettingsErrorTextMatchesLaunchAtLoginFailure() {
        XCTAssertEqual(SettingsErrorText.launchAtLoginUpdateFailed, "Failed to update launch at login")
    }

    func testSparkleInfoPlistConfigurationIsPresent() throws {
        let plist = try loadSourceInfoPlist()
        XCTAssertEqual(plist["SUFeedURL"] as? String, "https://rselbach.github.io/reel/appcast.xml")
        let publicKey = try XCTUnwrap(plist["SUPublicEDKey"] as? String)
        XCTAssertFalse(publicKey.isEmpty)
        XCTAssertNotEqual(publicKey, "SPARKLE_PUBLIC_KEY_PLACEHOLDER")
        XCTAssertEqual(plist["SUEnableAutomaticChecks"] as? Bool, true)
        XCTAssertEqual(AppMenuText.checkForUpdates, "Check for Updates...")
    }

    func testWelcomeReturnsUntilScreenRecordingIsGranted() {
        XCTAssertTrue(LaunchLogic.showsWelcome(hasShownWelcome: false, hasScreenRecordingAccess: false))
        XCTAssertTrue(LaunchLogic.showsWelcome(hasShownWelcome: false, hasScreenRecordingAccess: true))
        XCTAssertTrue(LaunchLogic.showsWelcome(hasShownWelcome: true, hasScreenRecordingAccess: false))
        XCTAssertFalse(LaunchLogic.showsWelcome(hasShownWelcome: true, hasScreenRecordingAccess: true))
    }

    func testScreenCaptureKitIsAskedOnlyOnceAccessIsKnown() async {
        let cases: [(name: String, hasPermission: Bool, preflight: Bool, probe: Bool, want: Bool, wantProbed: Bool)] = [
            ("already capturing", true, false, false, true, false),
            ("allowed at launch", false, true, false, true, false),
            ("allowed since launch", false, false, true, true, true),
            ("not allowed: no system prompt", false, false, false, false, true),
        ]
        for tc in cases {
            var probed = false
            let got = await ScreenCaptureGate.mayAskScreenCaptureKit(
                hasPermission: tc.hasPermission,
                preflight: { tc.preflight },
                probe: {
                    probed = true
                    return tc.probe
                }
            )
            XCTAssertEqual(got, tc.want, tc.name)
            XCTAssertEqual(probed, tc.wantProbed, "\(tc.name): the probe starts a process")
        }
    }

    func testInfoPlistDeclaresMenuBarAppAndPermissionUsageDescriptions() throws {
        let plist = try loadSourceInfoPlist()

        XCTAssertEqual(plist["LSUIElement"] as? Bool, true)
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "com.rselbach.reel")
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "Reel")
        XCTAssertEqual(plist["LSMinimumSystemVersion"] as? String, "26.0")

        let microphoneUsage = try XCTUnwrap(plist["NSMicrophoneUsageDescription"] as? String)
        let cameraUsage = try XCTUnwrap(plist["NSCameraUsageDescription"] as? String)
        let screenUsage = try XCTUnwrap(plist["NSScreenCaptureUsageDescription"] as? String)
        XCTAssertFalse(microphoneUsage.isEmpty)
        XCTAssertFalse(cameraUsage.isEmpty)
        XCTAssertFalse(screenUsage.isEmpty)
    }

    func testEntitlementsAllowConfiguredAudioCameraAndHardenedRuntime() throws {
        let entitlements = try loadPropertyList(at: repoRoot().appendingPathComponent("Reel.entitlements"))

        XCTAssertEqual(entitlements["com.apple.security.device.audio-input"] as? Bool, true)
        XCTAssertEqual(entitlements["com.apple.security.device.camera"] as? Bool, true)
        XCTAssertNil(entitlements["com.apple.security.hardened-runtime"])
    }

    func testPackageManifestPinsMacOSPlatformAndSparkleDependency() throws {
        let manifest = try String(
            contentsOf: repoRoot().appendingPathComponent("Package.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(manifest.contains(".macOS(.v26)"))
        XCTAssertTrue(manifest.contains("https://github.com/sparkle-project/Sparkle"))
        XCTAssertTrue(manifest.contains(".product(name: \"Sparkle\", package: \"Sparkle\")"))
        XCTAssertTrue(manifest.contains("exclude: [\"Info.plist\", \"AppIcon.icns\"]"))
    }

    func testReleaseWorkflowFetchesHistoryForChangelog() throws {
        let workflow = try String(
            contentsOf: repoRoot().appendingPathComponent(".github/workflows/release.yml"),
            encoding: .utf8
        )

        XCTAssertTrue(workflow.contains("fetch-depth: 0"))
    }

    func testReleaseWorkflowGatesReleaseAndNotarizesDMG() throws {
        let workflow = try String(
            contentsOf: repoRoot().appendingPathComponent(".github/workflows/release.yml"),
            encoding: .utf8
        )

        XCTAssertTrue(workflow.contains("just validate"))
        XCTAssertTrue(workflow.contains("just test-coverage"))
        XCTAssertFalse(workflow.contains("set-version.sh \"$VERSION\" Sources/Info.plist"))
        XCTAssertTrue(workflow.contains("VERSION=\"$VERSION\" just sign"))
        XCTAssertTrue(workflow.contains("security find-identity -v -p codesigning \"$KEYCHAIN_PATH\""))
        XCTAssertTrue(workflow.contains("secrets.SIGNING_IDENTITY"))
        XCTAssertTrue(workflow.contains("--keychain \"$KEYCHAIN_PATH\""))
        XCTAssertTrue(workflow.contains("_notarize-dmg"))
        XCTAssertTrue(workflow.contains("--ed-key-file -"))
    }

    func testJustfileSignsSparkleInsideOutWithTimestamp() throws {
        let justfile = try String(
            contentsOf: repoRoot().appendingPathComponent("justfile"),
            encoding: .utf8
        )

        XCTAssertFalse(justfile.contains("codesign --force --options runtime --deep"))
        XCTAssertTrue(justfile.contains("XPCServices/Installer.xpc"))
        XCTAssertTrue(justfile.contains("XPCServices/Downloader.xpc"))
        XCTAssertTrue(justfile.contains("Autoupdate"))
        XCTAssertTrue(justfile.contains("Updater.app"))
        XCTAssertTrue(justfile.contains("dmg-notarized: notarize _dmg-only _sign-dmg _notarize-dmg"))
    }

    func testReleaseTagValidatorRequiresNumericSemanticVersion() throws {
        let script = repoRoot().appendingPathComponent("scripts/release/validate-release-tag.sh")

        let valid = try runProcess("/bin/bash", [script.path(), "1.2.3"])
        XCTAssertEqual(valid.exitCode, 0)
        XCTAssertEqual(valid.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "1.2.3")

        for version in ["not-a-version", "1..2", "1_2", "1.2.3.4", "1.2.3-beta_1", "1.2.3;false"] {
            let invalid = try runProcess("/bin/bash", [script.path(), version])
            XCTAssertNotEqual(invalid.exitCode, 0, version)
            XCTAssertTrue(invalid.stderr.contains("Expected X.Y.Z"), version)
        }
    }

    func testGenerateAppcastWritesSanitizedVersionAndSignedEnclosure() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let outputURL = directory.appendingPathComponent("appcast.xml")
        let script = repoRoot().appendingPathComponent("scripts/release/generate-appcast.sh")
        let signature = #"sparkle:edSignature="abc123" length="42""#

        let result = try runProcess("/bin/bash", [script.path(), "1.2.3", signature, outputURL.path()])
        XCTAssertEqual(result.exitCode, 0, result.stdout + result.stderr)

        let appcast = try String(contentsOf: outputURL, encoding: .utf8)
        XCTAssertTrue(appcast.contains("<title>Version 1.2.3</title>"))
        XCTAssertTrue(appcast.contains("<sparkle:version>1.2.3</sparkle:version>"))
        XCTAssertTrue(appcast.contains("<sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>"))
        XCTAssertTrue(appcast.contains(#"url="https://github.com/rselbach/reel/releases/download/v1.2.3/Reel.dmg""#))
        XCTAssertTrue(appcast.contains(signature))
    }

    func testGenerateAppcastRejectsMalformedSignatureToStderr() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let outputURL = directory.appendingPathComponent("appcast.xml")
        let script = repoRoot().appendingPathComponent("scripts/release/generate-appcast.sh")
        let badSignature = #"sparkle:edSignature="abc123" length="42"/><injected/>"#

        let result = try runProcess("/bin/bash", [script.path(), "1.2.3", badSignature, outputURL.path()])
        XCTAssertNotEqual(result.exitCode, 0)
        XCTAssertTrue(result.stdout.isEmpty)
        XCTAssertTrue(result.stderr.contains("Invalid Sparkle signature"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path()))
    }

    func testReleaseScriptsWriteErrorsToStderr() throws {
        let setVersion = repoRoot().appendingPathComponent("scripts/release/set-version.sh")
        let setVersionMissing = try runProcess("/bin/bash", [setVersion.path()])
        XCTAssertNotEqual(setVersionMissing.exitCode, 0)
        XCTAssertTrue(setVersionMissing.stdout.isEmpty)
        XCTAssertTrue(setVersionMissing.stderr.contains("Usage:"))

        let notarize = repoRoot().appendingPathComponent("scripts/release/notarize-and-staple.sh")
        let notarizeMissing = try runProcess("/bin/bash", [notarize.path()])
        XCTAssertNotEqual(notarizeMissing.exitCode, 0)
        XCTAssertTrue(notarizeMissing.stdout.isEmpty)
        XCTAssertTrue(notarizeMissing.stderr.contains("Usage:"))
    }

    func testAboutGitHubRepositoryLinkTargetsProject() {
        XCTAssertEqual(AboutLinks.githubRepository?.absoluteString, "https://github.com/rselbach/reel")
    }

    func testRecordingDialogNamesDisplaysTheWayMacOSDoes() {
        XCTAssertEqual(
            RecordingDialogLogic.displayTitles(names: ["Built-in Retina Display", "Studio Display"]),
            ["Built-in Retina Display", "Studio Display"]
        )
        XCTAssertEqual(
            RecordingDialogLogic.displayTitles(names: ["DELL U2720Q", "Built-in Retina Display", "DELL U2720Q"]),
            ["DELL U2720Q 1", "Built-in Retina Display", "DELL U2720Q 2"]
        )
        XCTAssertEqual(RecordingDialogLogic.displayTitles(names: [nil]), ["Display"])
        XCTAssertEqual(RecordingDialogLogic.displayTitles(names: [nil, ""]), ["Display 1", "Display 2"])
    }

    func testQuickRecordCallsTheOnlyDisplayDisplay() {
        let one = ["Built-in Retina Display"]
        let two = ["Built-in Retina Display", "Studio Display"]
        XCTAssertEqual(RecordingDialogLogic.quickRecordTargetLabel(titles: one, index: 0), "Display")
        XCTAssertEqual(RecordingDialogLogic.quickRecordTargetLabel(titles: two, index: 1), "Studio Display")
        XCTAssertNil(RecordingDialogLogic.quickRecordTargetLabel(titles: two, index: 2))
    }

    func testRecordingSelectionUsesStableDisplayID() {
        XCTAssertEqual(RecordingSelection.display(10), .display(10))
        XCTAssertNotEqual(RecordingSelection.display(10), .display(20))
    }

    func testRecordingDialogWindowTitleFallbacks() {
        XCTAssertEqual(
            RecordingDialogLogic.windowTitle(appName: "Safari", windowTitle: "Apple"),
            "Apple — Safari"
        )
        XCTAssertEqual(
            RecordingDialogLogic.windowTitle(appName: "Safari", windowTitle: "Safari"),
            "Safari"
        )
        XCTAssertEqual(
            RecordingDialogLogic.windowTitle(appName: nil, windowTitle: nil),
            "Unknown"
        )
        XCTAssertEqual(
            RecordingDialogText.recordAudio(source: .microphone),
            "Microphone"
        )
        XCTAssertEqual(
            RecordingDialogText.recordAudio(source: .systemAudio),
            "System Audio"
        )
    }

    @MainActor
    func testRecordingCuesUseDistinctAvailableSystemSounds() {
        XCTAssertNotEqual(RecordingCue.start.soundName, RecordingCue.stop.soundName)
        XCTAssertNotNil(NSSound(named: RecordingCue.start.soundName))
        XCTAssertNotNil(NSSound(named: RecordingCue.stop.soundName))
    }

    @MainActor
    func testWindowTrackingPollsFastEnoughToLookAttached() {
        // Anything slower than a few frames reads as the overlay lagging
        // behind the window rather than being attached to it.
        XCTAssertLessThanOrEqual(WindowTracking.interval, 1.0 / 10)
        XCTAssertGreaterThan(WindowTracking.interval, 0)
    }

    @MainActor
    func testQuickRecordTitleNamesEachTargetKind() {
        XCTAssertEqual(
            QuickRecordTitle.text(
                mode: .display,
                displayLabel: "Display 2",
                windowLabel: nil,
                regionOutputSize: nil
            ),
            "Record Display 2"
        )
        XCTAssertEqual(
            QuickRecordTitle.text(
                mode: .window,
                displayLabel: nil,
                windowLabel: "Spanish 101",
                regionOutputSize: nil
            ),
            "Record Spanish 101"
        )
        XCTAssertEqual(
            QuickRecordTitle.text(
                mode: .region,
                displayLabel: nil,
                windowLabel: nil,
                regionOutputSize: CGSize(width: 1280, height: 720)
            ),
            "Record Area (1280 × 720 px)"
        )
    }

    func testPreviewsCascadeInsteadOfStacking() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let centered = CGRect(x: 330, y: 100, width: 780, height: 700)

        XCTAssertEqual(
            PreviewPlacement.cascadedFrame(centered, after: centered, within: visible),
            CGRect(x: 354, y: 76, width: 780, height: 700)
        )
        let nearBottom = CGRect(x: 330, y: 10, width: 780, height: 700)
        XCTAssertEqual(PreviewPlacement.cascadedFrame(centered, after: nearBottom, within: visible), centered)
    }

    func testStatusItemGivesAPausedTakeItsOwnSymbol() {
        XCTAssertEqual(StatusItemState(isRecording: false, isPaused: false), .idle)
        XCTAssertEqual(StatusItemState(isRecording: false, isPaused: true), .idle)
        XCTAssertEqual(StatusItemState(isRecording: true, isPaused: false), .recording)
        XCTAssertEqual(StatusItemState(isRecording: true, isPaused: true), .paused)

        let states: [StatusItemState] = [.idle, .recording, .paused]
        XCTAssertEqual(Set(states.map(\.symbolName)).count, states.count)
        for state in states {
            XCTAssertNotNil(
                NSImage(systemSymbolName: state.symbolName, accessibilityDescription: nil),
                state.symbolName
            )
        }
        XCTAssertNotEqual(StatusItemState.paused.tint, StatusItemState.recording.tint)
    }

    func testMenuShortcutShowsTheGlobalCombination() throws {
        let toggle = try XCTUnwrap(MenuShortcut(.default))
        XCTAssertEqual(toggle.key, "r")
        XCTAssertEqual(toggle.modifiers, [.command, .shift])

        let discard = try XCTUnwrap(MenuShortcut(.discardDefault))
        XCTAssertEqual(discard.key, "r")
        XCTAssertEqual(discard.modifiers, [.command, .option, .shift])

        let functionKey = try XCTUnwrap(MenuShortcut(.init(keyCode: KeyCode.f5, modifiers: 0x40000)))
        XCTAssertEqual(functionKey.key.unicodeScalars.first?.value, UInt32(NSF5FunctionKey))
        XCTAssertEqual(functionKey.modifiers, [.control])

        XCTAssertEqual(MenuShortcut(.init(keyCode: KeyCode.space, modifiers: 0x100000))?.key, " ")
        XCTAssertEqual(MenuShortcut(.init(keyCode: KeyCode.seven, modifiers: 0x100000))?.key, "7")
        XCTAssertNil(MenuShortcut(.init(keyCode: 200, modifiers: 0x100000)))
    }

    @MainActor
    func testQuickRecordTitleIsAbsentWithoutATarget() {
        // Nothing selected means the shortcut opens the picker, so promising
        // a target would be a lie.
        XCTAssertNil(
            QuickRecordTitle.text(
                mode: .display,
                displayLabel: nil,
                windowLabel: nil,
                regionOutputSize: nil
            )
        )
        XCTAssertNil(
            QuickRecordTitle.text(
                mode: .window,
                displayLabel: "Display 1",
                windowLabel: nil,
                regionOutputSize: nil
            )
        )
        XCTAssertNil(
            QuickRecordTitle.text(
                mode: .region,
                displayLabel: nil,
                windowLabel: nil,
                regionOutputSize: nil
            )
        )
    }

    @MainActor
    func testLastAreaLabelNamesTheRememberedSize() {
        XCTAssertEqual(
            RecordingDialogLogic.lastAreaLabel(size: CGSize(width: 1280, height: 720)),
            "Last Area (1280 × 720 px)"
        )
        XCTAssertEqual(
            RecordingDialogLogic.lastAreaLabel(size: CGSize(width: 640.4, height: 360.6)),
            "Last Area (640 × 361 px)"
        )
    }

    func testPickerOpensOnTheTabOfTheRememberedTarget() {
        XCTAssertEqual(RecordingPickerMode(selection: .display(1)), .display)
        XCTAssertEqual(RecordingPickerMode(selection: nil), .display)
        XCTAssertEqual(RecordingPickerMode(selection: .region), .area)
        XCTAssertEqual(RecordingPickerMode(selection: .lastRegion), .area)
        XCTAssertEqual(RecordingPickerMode.allCases.map(\.title), ["Display", "Window", "Area"])
    }

    func testPickerButtonSaysWhenAnAreaIsDrawnFirst() {
        XCTAssertEqual(RecordingDialogLogic.startTitle(for: .region), "Select Area...")
        XCTAssertEqual(RecordingDialogLogic.startTitle(for: .lastRegion), "Start Recording")
        XCTAssertEqual(RecordingDialogLogic.startTitle(for: .display(1)), "Start Recording")
        XCTAssertEqual(RecordingDialogLogic.startTitle(for: nil), "Start Recording")
    }

    @MainActor
    func testDrawingAnAreaIsDistinctFromReusingOne() {
        XCTAssertNotEqual(RecordingSelection.region, RecordingSelection.lastRegion)
        XCTAssertEqual(RecordingSelection.lastRegion, RecordingSelection.lastRegion)
    }

    @MainActor
    func testPickerColumnCountMatchesTheAdaptiveGrid() {
        // 508pt of usable width at a 160pt minimum and 12pt spacing fits three.
        XCTAssertEqual(
            PickerNavigation.columnCount(availableWidth: 508, minimum: 160, spacing: 12),
            3
        )
        XCTAssertEqual(
            PickerNavigation.columnCount(availableWidth: 160, minimum: 160, spacing: 12),
            1
        )
        // Degenerate inputs still yield a usable step.
        XCTAssertEqual(PickerNavigation.columnCount(availableWidth: 0, minimum: 160, spacing: 12), 1)
        XCTAssertEqual(PickerNavigation.columnCount(availableWidth: 508, minimum: 0, spacing: 12), 1)
    }

    @MainActor
    func testArrowKeysStepByOneAndByRowWithoutWrapping() {
        XCTAssertEqual(
            PickerNavigation.nextIndex(from: nil, direction: .right, count: 9, columns: 3),
            0,
            "the first arrow press selects the first visible card"
        )
        XCTAssertEqual(
            PickerNavigation.nextIndex(from: 0, direction: .right, count: 9, columns: 3),
            1
        )
        XCTAssertEqual(
            PickerNavigation.nextIndex(from: 4, direction: .down, count: 9, columns: 3),
            7
        )
        XCTAssertEqual(
            PickerNavigation.nextIndex(from: 4, direction: .up, count: 9, columns: 3),
            1
        )

        // Clamped at both ends: holding an arrow settles rather than cycling.
        XCTAssertEqual(
            PickerNavigation.nextIndex(from: 0, direction: .left, count: 9, columns: 3),
            0
        )
        XCTAssertEqual(
            PickerNavigation.nextIndex(from: 8, direction: .down, count: 9, columns: 3),
            8
        )
        XCTAssertEqual(
            PickerNavigation.nextIndex(from: 0, direction: .right, count: 0, columns: 3),
            0
        )
    }

    @MainActor
    func testPickerPreselectionDropsTargetsThatAreGone() {
        XCTAssertEqual(
            RecordingDialogLogic.validPreselection(
                .display(3),
                displayIDs: [1, 3],
                windowIDs: []
            ),
            .display(3)
        )
        XCTAssertNil(
            RecordingDialogLogic.validPreselection(
                .display(9),
                displayIDs: [1, 3],
                windowIDs: []
            )
        )
        XCTAssertEqual(
            RecordingDialogLogic.validPreselection(
                .region,
                displayIDs: [],
                windowIDs: []
            ),
            .region
        )
        XCTAssertNil(
            RecordingDialogLogic.validPreselection(
                nil,
                displayIDs: [1],
                windowIDs: [2]
            )
        )
    }

    @MainActor
    func testRecordingDialogTextDistinguishesEmptyStates() {
        XCTAssertEqual(RecordingDialogText.noWindows, "No open windows found.")
        XCTAssertEqual(RecordingDialogText.noSearchResults, "No windows match your search.")
    }

    @MainActor
    func testRecordingDialogWindowSearchMatchesAppOrTitleCaseInsensitively() {
        XCTAssertTrue(
            RecordingDialogLogic.windowMatchesSearch(
                appName: "Safari",
                windowTitle: "Apple Developer",
                query: "saf"
            ))
        XCTAssertTrue(
            RecordingDialogLogic.windowMatchesSearch(
                appName: "Safari",
                windowTitle: "Apple Developer",
                query: "developer"
            ))
        XCTAssertFalse(
            RecordingDialogLogic.windowMatchesSearch(
                appName: "Safari",
                windowTitle: "Apple Developer",
                query: "notes"
            ))
        XCTAssertTrue(
            RecordingDialogLogic.windowMatchesSearch(
                appName: nil,
                windowTitle: nil,
                query: ""
            ))
    }

    func testWindowOrderingGroupsAppsThenSortsTitles() {
        XCTAssertTrue(
            WindowOrdering.precedes(
                appName: "Finder",
                title: "Downloads",
                windowID: 2,
                appName: "Safari",
                title: "Greendale",
                windowID: 1
            ))
        XCTAssertTrue(
            WindowOrdering.precedes(
                appName: "Safari",
                title: "Greendale",
                windowID: 2,
                appName: "Safari",
                title: "Spanish 101",
                windowID: 1
            ))
        XCTAssertTrue(
            WindowOrdering.precedes(
                appName: "Safari",
                title: "Greendale",
                windowID: 1,
                appName: "Safari",
                title: "Greendale",
                windowID: 2
            ))
    }

    func testThumbnailLoadingUsesBoundedBatches() {
        XCTAssertEqual(
            ThumbnailLoading.batches(count: 14),
            [0..<6, 6..<12, 12..<14]
        )
        XCTAssertTrue(ThumbnailLoading.batches(count: 0).isEmpty)
    }

    func testCountdownLayoutBuildsSequenceAndCentersHUD() {
        XCTAssertEqual(CountdownLayout.sequence(duration: 3), [3, 2, 1])
        XCTAssertEqual(CountdownLayout.sequence(duration: 5), [5, 4, 3, 2, 1])
        XCTAssertEqual(CountdownLayout.sequence(duration: 0), [])

        let frame = CountdownLayout.hudFrame(referenceFrame: CGRect(x: 50, y: 75, width: 1200, height: 800))
        XCTAssertEqual(frame.midX, 650)
        XCTAssertEqual(frame.midY, 475)
        XCTAssertEqual(frame.width, CountdownLayout.hudSize)
        XCTAssertEqual(frame.height, CountdownLayout.hudSize)
    }

    @MainActor
    func testCountdownCancelHintNamesTheRecordingShortcut() {
        XCTAssertEqual(
            CountdownLayout.cancelHint(shortcut: "⇧⌘R"),
            "Click or press ⇧⌘R to cancel"
        )
        XCTAssertFalse(CountdownLayout.cancelHint(shortcut: "⇧⌘R").contains("Esc"))
        XCTAssertEqual(CountdownLayout.cancelHint(shortcut: nil), "Click to cancel")
    }

    func testCountdownRingEmptiesOverEachSecond() {
        let cases: [TimeInterval: Double] = [-0.2: 1, 0: 1, 0.25: 0.75, 0.5: 0.5, 1: 0, 1.4: 0]
        for (tc, want) in cases {
            XCTAssertEqual(CountdownLayout.ringRemaining(secondsIntoTick: tc), want, accuracy: 0.0001, "\(tc)")
        }
    }

    @MainActor
    func testCountdownDurationSanitizationAllowsOnlySupportedValues() {
        XCTAssertEqual(AppSettings.sanitizedCountdownDuration(0), 0)
        XCTAssertEqual(AppSettings.sanitizedCountdownDuration(3), 3)
        XCTAssertEqual(AppSettings.sanitizedCountdownDuration(5), 5)
        XCTAssertEqual(AppSettings.sanitizedCountdownDuration(10), 10)
        XCTAssertEqual(AppSettings.sanitizedCountdownDuration(7), 3)
        XCTAssertEqual(AppSettings.sanitizedCountdownDuration(-1), 3)
    }

    @MainActor
    func testCameraSizeFractionSanitizationAndPresetMatching() {
        XCTAssertEqual(AppSettings.sanitizedCameraSizeFraction(0.01), CameraOverlayResizeLogic.minFraction)
        XCTAssertEqual(AppSettings.sanitizedCameraSizeFraction(0.9), CameraOverlayResizeLogic.maxFraction)
        XCTAssertEqual(AppSettings.sanitizedCameraSizeFraction(0.2), 0.2)

        let settings = AppSettings.shared
        let old = settings.cameraSizeFraction
        defer { settings.cameraSizeFraction = old }

        settings.cameraSizeFraction = 0.25
        XCTAssertEqual(settings.cameraSizePreset, .large)

        settings.cameraSizeFraction = 0.31
        XCTAssertNil(settings.cameraSizePreset)
    }

    func testCameraOverlayResizeCornerHitDetection() {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 200)
        XCTAssertEqual(CameraOverlayResizeLogic.corner(at: CGPoint(x: 5, y: 5), in: bounds), .bottomLeft)
        XCTAssertEqual(CameraOverlayResizeLogic.corner(at: CGPoint(x: 195, y: 5), in: bounds), .bottomRight)
        XCTAssertEqual(CameraOverlayResizeLogic.corner(at: CGPoint(x: 5, y: 195), in: bounds), .topLeft)
        XCTAssertEqual(CameraOverlayResizeLogic.corner(at: CGPoint(x: 195, y: 195), in: bounds), .topRight)
        // Center and edge midpoints move rather than resize
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 100, y: 100), in: bounds))
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 100, y: 5), in: bounds))
        // Bounds smaller than two hit regions: everything is ambiguous, so move
        let tiny = CGRect(x: 0, y: 0, width: 20, height: 20)
        XCTAssertNil(CameraOverlayResizeLogic.corner(at: CGPoint(x: 10, y: 10), in: tiny))
    }

    func testCameraOverlayResizeAnchorsOppositeCornerAndClamps() {
        let initial = CGRect(x: 100, y: 100, width: 100, height: 100)

        // Dragging the top-right corner outward grows the square while the
        // bottom-left corner stays fixed; the dominant axis (x) wins.
        let grown = CameraOverlayResizeLogic.resizedFrame(
            corner: .topRight, initialFrame: initial,
            deltaX: 40, deltaY: 10, minSide: 50, maxSide: 300
        )
        XCTAssertEqual(grown, CGRect(x: 100, y: 100, width: 140, height: 140))

        // Dragging the bottom-left corner keeps the top-right corner fixed.
        let fromBottomLeft = CameraOverlayResizeLogic.resizedFrame(
            corner: .bottomLeft, initialFrame: initial,
            deltaX: -40, deltaY: 10, minSide: 50, maxSide: 300
        )
        XCTAssertEqual(fromBottomLeft.maxX, 200)
        XCTAssertEqual(fromBottomLeft.maxY, 200)
        XCTAssertEqual(fromBottomLeft.width, 140)

        let clamped = CameraOverlayResizeLogic.resizedFrame(
            corner: .topRight, initialFrame: initial,
            deltaX: 500, deltaY: 0, minSide: 50, maxSide: 150
        )
        XCTAssertEqual(clamped.width, 150)

        let shrunk = CameraOverlayResizeLogic.resizedFrame(
            corner: .topRight, initialFrame: initial,
            deltaX: -90, deltaY: 0, minSide: 50, maxSide: 300
        )
        XCTAssertEqual(shrunk.width, 50)
    }

    @MainActor
    func testCameraOverlayLayoutConvertsNormalizedPositionToScreenOrigin() {
        let bounds = CGRect(x: 100, y: 200, width: 1000, height: 500)
        let origin = CameraOverlayLayout.originFromNormalized(
            x: 1,
            y: 0,
            overlaySize: 200,
            bounds: bounds
        )

        XCTAssertEqual(origin.x, 900)
        XCTAssertEqual(origin.y, 200)
    }

    @MainActor
    func testCameraOverlayLayoutCapsSizeToShortCaptureBounds() {
        XCTAssertEqual(
            CameraOverlayLayout.overlaySize(
                sizeFraction: 0.2,
                bounds: CGRect(x: 0, y: 0, width: 1000, height: 500)
            ),
            200
        )
        XCTAssertEqual(
            CameraOverlayLayout.overlaySize(
                sizeFraction: 0.2,
                bounds: CGRect(x: 0, y: 0, width: 1000, height: 100)
            ),
            100
        )
    }

    @MainActor
    func testCameraOverlayLayoutRoundTripsDraggedPosition() throws {
        let bounds = CGRect(x: 100, y: 200, width: 1000, height: 500)
        let origin = CGPoint(x: 500, y: 350)
        let position = try XCTUnwrap(
            CameraOverlayLayout.normalizedPosition(
                origin: origin,
                overlaySize: 200,
                bounds: bounds
            ))

        let roundTripOrigin = CameraOverlayLayout.originFromNormalized(
            x: position.x,
            y: position.y,
            overlaySize: 200,
            bounds: bounds
        )

        XCTAssertEqual(roundTripOrigin.x, origin.x, accuracy: 0.001)
        XCTAssertEqual(roundTripOrigin.y, origin.y, accuracy: 0.001)
    }

    @MainActor
    func testCameraOverlayLayoutRejectsOversizedOverlayForNormalization() {
        let bounds = CGRect(x: 0, y: 0, width: 100, height: 100)
        XCTAssertNil(
            CameraOverlayLayout.normalizedPosition(
                origin: .zero,
                overlaySize: 100,
                bounds: bounds
            ))
    }

    @MainActor
    func testActiveTextOverlayTrimsWhitespaceAndRequiresEnabledText() {
        let settings = AppSettings.shared
        let oldEnabled = settings.textOverlayEnabled
        let oldText = settings.textOverlayText
        defer {
            settings.textOverlayEnabled = oldEnabled
            settings.textOverlayText = oldText
        }

        settings.textOverlayEnabled = false
        settings.textOverlayText = " Hello "
        XCTAssertNil(settings.activeTextOverlayText)

        settings.textOverlayEnabled = true
        settings.textOverlayText = "   "
        XCTAssertNil(settings.activeTextOverlayText)

        settings.textOverlayText = " Hello "
        XCTAssertEqual(settings.activeTextOverlayText, "Hello")
    }

    @MainActor
    func testGitInfoNormalizesUppercaseCommits() {
        let uppercase = "ABCDEF1234567890"
        XCTAssertEqual(GitInfo.normalizedCommit(uppercase), uppercase.lowercased())
        XCTAssertEqual(
            GitInfo.commitURL(for: uppercase)?.absoluteString,
            "https://github.com/rselbach/reel/commit/abcdef1234567890")
    }

    @MainActor
    func testGitInfoAcceptsFullSHA() {
        // A git SHA is exactly 40 hex chars; the previous value was 42 and
        // was correctly rejected by isValidCommitSHA, failing the test.
        let fullSHA = "0123456789abcdefabcdef0123456789abcdef01"
        XCTAssertEqual(GitInfo.normalizedCommit(fullSHA), fullSHA.lowercased())
    }

    func testRecentRecordingsReadPathsSavedPercentEncoded() {
        let saved = "/Users/troy/Movies/Reel/Reel 2026-11-07 at 8.20.39 PM.mp4"
        let encoded = "/Users/troy/Movies/Reel/Reel%202026-11-07%20at%208.20.39%20PM.mp4"
        XCTAssertEqual(RecentRecordingsLogic.storedPath(encoded, fileExists: { $0 == saved }), saved)
        XCTAssertEqual(RecentRecordingsLogic.storedPath(saved, fileExists: { $0 == saved }), saved)
        XCTAssertEqual(
            RecentRecordingsLogic.storedPath("/tmp/100%25.mp4", fileExists: { _ in true }), "/tmp/100%25.mp4")
    }

    func testRecentRecordingsDeduplicateAndCapMostRecentFirst() {
        XCTAssertEqual(
            RecentRecordingsLogic.updatedPaths(current: [], adding: "/a.mp4", limit: 5),
            ["/a.mp4"]
        )
        XCTAssertEqual(
            RecentRecordingsLogic.updatedPaths(current: ["/a.mp4", "/b.mp4"], adding: "/b.mp4", limit: 5),
            ["/b.mp4", "/a.mp4"]
        )
        XCTAssertEqual(
            RecentRecordingsLogic.updatedPaths(
                current: ["/1.mp4", "/2.mp4", "/3.mp4", "/4.mp4", "/5.mp4"],
                adding: "/6.mp4",
                limit: 5
            ),
            ["/6.mp4", "/1.mp4", "/2.mp4", "/3.mp4", "/4.mp4"]
        )
        XCTAssertEqual(
            RecentRecordingsLogic.removingPath(
                "/2.mp4",
                from: ["/1.mp4", "/2.mp4", "/3.mp4"]
            ),
            ["/1.mp4", "/3.mp4"]
        )
    }

    func testRegionMathConvertsCocoaSelectionToQuartz() {
        let quartz = RegionMath.quartzRect(
            fromScreenLocalCocoa: CGRect(x: 100, y: 100, width: 400, height: 200),
            screenHeight: 900
        )
        XCTAssertEqual(quartz, CGRect(x: 100, y: 600, width: 400, height: 200))
    }

    func testRegionMathPlacesRegionInGlobalQuartzSpace() {
        let global = RegionMath.globalQuartzFrame(
            regionRect: CGRect(x: 10, y: 20, width: 300, height: 200),
            displayFrame: CGRect(x: 1440, y: 0, width: 2560, height: 1440)
        )
        XCTAssertEqual(global, CGRect(x: 1450, y: 20, width: 300, height: 200))
    }

    func testScreenCoordinateConversionHandlesDisplayAbovePrimary() {
        let primaryFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let upperDisplayQuartzFrame = CGRect(x: 0, y: -1080, width: 1920, height: 1080)

        XCTAssertEqual(
            ScreenCoordinateConversion.cocoaRect(
                fromQuartz: upperDisplayQuartzFrame,
                primaryScreenFrame: primaryFrame
            ),
            CGRect(x: 0, y: 1080, width: 1920, height: 1080)
        )
    }

    func testScreenCoordinateConversionHandlesDisplayBelowPrimary() {
        let primaryFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let lowerDisplayQuartzFrame = CGRect(x: 0, y: 1080, width: 1920, height: 1080)

        XCTAssertEqual(
            ScreenCoordinateConversion.cocoaRect(
                fromQuartz: lowerDisplayQuartzFrame,
                primaryScreenFrame: primaryFrame
            ),
            CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        )
    }

    func testCameraCompositeSquareCropCentersOnLongAxis() {
        let landscape = CameraCompositeLayout.squareCropRect(width: 1920, height: 1080)
        XCTAssertEqual(landscape, CGRect(x: 420, y: 0, width: 1080, height: 1080))

        let portrait = CameraCompositeLayout.squareCropRect(width: 1080, height: 1920)
        XCTAssertEqual(portrait, CGRect(x: 0, y: 420, width: 1080, height: 1080))

        let square = CameraCompositeLayout.squareCropRect(width: 720, height: 720)
        XCTAssertEqual(square, CGRect(x: 0, y: 0, width: 720, height: 720))
    }

    @MainActor
    func testRecordingDimensionsStayUnchangedWhenInsideH264Limits() {
        let dimensions = ScreenRecorder.dimensionsFitting(width: 1920, height: 1080, maxSize: h264Limits)
        XCTAssertEqual(dimensions.width, 1920)
        XCTAssertEqual(dimensions.height, 1080)
    }

    @MainActor
    func testRecordingDimensionsDownscaleLargeLandscapeCaptureForH264() {
        let dimensions = ScreenRecorder.dimensionsFitting(width: 5120, height: 2880, maxSize: h264Limits)
        XCTAssertEqual(dimensions.width, 4096)
        XCTAssertEqual(dimensions.height, 2304)
    }

    @MainActor
    func testRecordingDimensionsDownscaleLargePortraitCaptureForH264() {
        let dimensions = ScreenRecorder.dimensionsFitting(width: 2880, height: 5120, maxSize: h264Limits)
        XCTAssertEqual(dimensions.width, 1296)
        XCTAssertEqual(dimensions.height, 2304)
    }

    @MainActor
    func testRecordingDimensionsLeaveInvalidValuesForExistingValidation() {
        let dimensions = ScreenRecorder.dimensionsFitting(width: 0, height: 1080, maxSize: h264Limits)
        XCTAssertEqual(dimensions.width, 0)
        XCTAssertEqual(dimensions.height, 1080)
    }

    func testRecordingFilesAreNamedInLocalTimeLikeMacOSRecordings() throws {
        // 2026-10-11 23:58:07 UTC is 7:58:07 PM in Toronto.
        let date = Date(timeIntervalSince1970: 1_791_763_087)
        let toronto = try XCTUnwrap(TimeZone(identifier: "America/Toronto"))
        let cases: [String: String] = [
            "en_US": "Reel 2026-10-11 at 7.58.07 PM.mp4",
            "en_GB": "Reel 2026-10-11 at 19.58.07.mp4",
        ]
        for (tc, want) in cases {
            XCTAssertEqual(
                RecordingFileNaming.fileName(date: date, timeZone: toronto, locale: Locale(identifier: tc)),
                want,
                tc
            )
        }
        XCTAssertEqual(
            RecordingFileNaming.fileName(date: date, copy: 2, timeZone: toronto, locale: Locale(identifier: "en_GB")),
            "Reel 2026-10-11 at 19.58.07 (2).mp4"
        )
    }

    @MainActor
    func testDefaultRecordingsFolderIsReelInsideMovies() {
        let folder = AppSettings.defaultOutputDirectory()
        XCTAssertEqual(folder.lastPathComponent, "Reel")
        XCTAssertEqual(folder.deletingLastPathComponent().lastPathComponent, "Movies")
    }

    func testRecordingFinalizationRevealsFinderOnlyWhenPreviewIsDisabled() {
        XCTAssertTrue(
            RecordingFinalizationLogic.shouldRevealInFinder(
                openFinderAfterRecording: true,
                showPreviewAfterRecording: false
            ))
        XCTAssertFalse(
            RecordingFinalizationLogic.shouldRevealInFinder(
                openFinderAfterRecording: true,
                showPreviewAfterRecording: true
            ))
        XCTAssertFalse(
            RecordingFinalizationLogic.shouldRevealInFinder(
                openFinderAfterRecording: false,
                showPreviewAfterRecording: false
            ))
    }

    func testCancelledSaveKeepsTheCompletedRecordingAtItsDefaultDestination() {
        let tempURL = URL(fileURLWithPath: "/tmp/Greendale/Reel-Test.mp4")
        let selectedURL = URL(fileURLWithPath: "/tmp/Troy/Reel-Test.mp4")

        XCTAssertEqual(
            RecordingFinalizationLogic.destination(tempURL: tempURL, requestedURL: nil),
            tempURL
        )
        XCTAssertEqual(
            RecordingFinalizationLogic.destination(
                tempURL: tempURL,
                requestedURL: selectedURL
            ),
            selectedURL
        )
    }

    func testRecordingFinalizationFinderRevealFailureMessageIncludesPath() {
        let url = URL(fileURLWithPath: "/tmp/Reel-Test.mp4")
        XCTAssertEqual(
            RecordingFinalizationLogic.finderRevealFailureMessage(for: url),
            "Recording saved, but Finder could not reveal it: /tmp/Reel-Test.mp4"
        )
    }

    func testRecordingFinalizationExplainsWhereAFailedSaveWasRetained() {
        let url = URL(fileURLWithPath: "/tmp/Greendale/Reel-Test.mp4")
        let error = NSError(
            domain: "Greendale",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Destination is read-only"]
        )

        XCTAssertEqual(
            RecordingFinalizationLogic.retainedRecordingMessage(for: url, saveError: error),
            """
            Could not save to the chosen location. The recording was kept at \
            /tmp/Greendale/Reel-Test.mp4: Destination is read-only
            """
        )
    }

    func testThumbnailSizingPreservesAspectRatioWithinMaximumSize() throws {
        let landscape = try XCTUnwrap(
            ThumbnailSizing.targetSize(
                sourceSize: CGSize(width: 1920, height: 1080),
                maxSize: CGSize(width: 320, height: 180)
            ))
        XCTAssertEqual(landscape.width, 320)
        XCTAssertEqual(landscape.height, 180)

        let portrait = try XCTUnwrap(
            ThumbnailSizing.targetSize(
                sourceSize: CGSize(width: 1080, height: 1920),
                maxSize: CGSize(width: 320, height: 180)
            ))
        XCTAssertEqual(portrait.width, 101)
        XCTAssertEqual(portrait.height, 180)

        XCTAssertNil(
            ThumbnailSizing.targetSize(
                sourceSize: CGSize(width: 0, height: 1080),
                maxSize: CGSize(width: 320, height: 180)
            ))
    }

    func testRecordableWindowFilterKeepsOnlyOrdinaryAppWindows() {
        let size = CGSize(width: 800, height: 600)
        func isRecordable(
            layer: Int = 0,
            size: CGSize = size,
            isOnScreen: Bool = true,
            bundleID: String? = "com.greendale.study"
        ) -> Bool {
            RecordableWindowFilter.isRecordable(
                layer: layer,
                size: size,
                isOnScreen: isOnScreen,
                bundleID: bundleID,
                currentBundleID: "com.rselbach.reel"
            )
        }

        XCTAssertTrue(isRecordable())
        XCTAssertFalse(isRecordable(layer: -2_147_483_603), "Finder's desktop")
        XCTAssertFalse(isRecordable(layer: -2_147_483_601), "Notification Centre widgets")
        XCTAssertFalse(isRecordable(layer: 25), "status bar surfaces")
        XCTAssertFalse(isRecordable(size: CGSize(width: 100, height: 600)))
        XCTAssertFalse(isRecordable(isOnScreen: false))
        XCTAssertFalse(isRecordable(bundleID: "com.rselbach.reel"))
    }

    func testCaptureExcludesOnlyReelsOwnApplication() {
        XCTAssertTrue(
            CaptureExclusionLogic.isCurrentApplication(
                bundleID: "com.rselbach.reel",
                currentBundleID: "com.rselbach.reel"
            ))
        XCTAssertFalse(
            CaptureExclusionLogic.isCurrentApplication(
                bundleID: "com.greendale.study",
                currentBundleID: "com.rselbach.reel"
            ))
        XCTAssertFalse(
            CaptureExclusionLogic.isCurrentApplication(
                bundleID: "com.rselbach.reel",
                currentBundleID: nil
            ))
    }

    func testFileReplacementMovesNewFileIntoEmptyDestination() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let tempURL = directory.appendingPathComponent("trimmed.tmp.mp4")
        let outputURL = directory.appendingPathComponent("trimmed.mp4")
        try Data("new".utf8).write(to: tempURL)

        try FileReplacement.commit(tempURL: tempURL, to: outputURL)

        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path()))
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "new")
    }

    func testFileReplacementReplacesExistingDestinationAfterSuccessfulMove() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let tempURL = directory.appendingPathComponent("trimmed.tmp.mp4")
        let outputURL = directory.appendingPathComponent("trimmed.mp4")
        try Data("old".utf8).write(to: outputURL)
        try Data("new".utf8).write(to: tempURL)

        try FileReplacement.commit(tempURL: tempURL, to: outputURL)

        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path()))
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "new")
    }

    func testFileReplacementRestoresExistingDestinationWhenCommitFails() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingTempURL = directory.appendingPathComponent("missing.tmp.mp4")
        let outputURL = directory.appendingPathComponent("trimmed.mp4")
        try Data("old".utf8).write(to: outputURL)

        XCTAssertThrowsError(try FileReplacement.commit(tempURL: missingTempURL, to: outputURL))
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "old")
    }

    func testFileReplacementRemovesPartialDestinationBeforeRollback() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Failed to remove test directory: \(error)")
            }
        }

        let tempURL = directory.appendingPathComponent("recording.tmp.mp4")
        let outputURL = directory.appendingPathComponent("recording.mp4")
        try Data("new".utf8).write(to: tempURL)
        try Data("old".utf8).write(to: outputURL)

        XCTAssertThrowsError(
            try FileReplacement.commit(
                tempURL: tempURL,
                to: outputURL,
                fileManager: PartialDestinationFailingFileManager()
            ))
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "old")
        XCTAssertEqual(try String(contentsOf: tempURL, encoding: .utf8), "new")
    }

    func testFileReplacementReportsRollbackFailureAndPreservesBackup() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Failed to remove test directory: \(error)")
            }
        }

        let missingTempURL = directory.appendingPathComponent("missing.tmp.mp4")
        let outputURL = directory.appendingPathComponent("trimmed.mp4")
        try Data("old".utf8).write(to: outputURL)

        XCTAssertThrowsError(
            try FileReplacement.commit(
                tempURL: missingTempURL,
                to: outputURL,
                fileManager: RestoreFailingFileManager()
            )
        ) { error in
            guard case FileReplacementError.rollbackFailed(_, _, let backupURL) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path()))
            let backupContents: String
            do {
                backupContents = try String(contentsOf: backupURL, encoding: .utf8)
            } catch {
                return XCTFail("Failed to read preserved backup: \(error)")
            }
            XCTAssertEqual(backupContents, "old")
        }
    }

    func testFileReplacementReportsBackupCleanupFailureAfterCommit() throws {
        let directory = try makeTemporaryDirectory()
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                XCTFail("Failed to remove test directory: \(error)")
            }
        }

        let tempURL = directory.appendingPathComponent("trimmed.tmp.mp4")
        let outputURL = directory.appendingPathComponent("trimmed.mp4")
        try Data("old".utf8).write(to: outputURL)
        try Data("new".utf8).write(to: tempURL)

        let warning = try FileReplacement.commit(
            tempURL: tempURL,
            to: outputURL,
            fileManager: BackupCleanupFailingFileManager()
        )

        XCTAssertNotNil(warning)
        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: warning?.backupURL.path() ?? ""))
    }

    func testFileReplacementAllowsAlreadyFinalDestination() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let outputURL = directory.appendingPathComponent("recording.mp4")
        try Data("final".utf8).write(to: outputURL)

        try FileReplacement.commit(tempURL: outputURL, to: outputURL)

        XCTAssertEqual(try String(contentsOf: outputURL, encoding: .utf8), "final")
    }

    func testStatusItemLeftClickStopsOnlyActiveRecordings() {
        XCTAssertTrue(StatusItemClickLogic.shouldStopRecording(isRecording: true, isRightClick: false))
        XCTAssertFalse(StatusItemClickLogic.shouldStopRecording(isRecording: true, isRightClick: true))
        XCTAssertFalse(StatusItemClickLogic.shouldStopRecording(isRecording: false, isRightClick: false))
        XCTAssertFalse(StatusItemClickLogic.shouldStopRecording(isRecording: false, isRightClick: true))
    }

    func testRecordingToggleCancelsAnInFlightStartBeforeStartingAnother() {
        XCTAssertEqual(
            RecordingToggleLogic.action(isRecording: false, hasPendingStart: false),
            .start
        )
        XCTAssertEqual(
            RecordingToggleLogic.action(isRecording: false, hasPendingStart: true),
            .cancelPendingStart
        )
        XCTAssertEqual(
            RecordingToggleLogic.action(isRecording: true, hasPendingStart: true),
            .stop
        )
    }

    func testRecordingElapsedFormatCoversMinutesAndHours() {
        XCTAssertEqual(RecordingElapsedFormat.string(seconds: 0), "0:00")
        XCTAssertEqual(RecordingElapsedFormat.string(seconds: 42), "0:42")
        XCTAssertEqual(RecordingElapsedFormat.string(seconds: 65), "1:05")
        XCTAssertEqual(RecordingElapsedFormat.string(seconds: 3600), "1:00:00")
        XCTAssertEqual(RecordingElapsedFormat.string(seconds: 3725), "1:02:05")
        XCTAssertEqual(RecordingElapsedFormat.string(seconds: -5), "0:00")
    }

    func testAppTerminationReplyDefersForActiveOrStartingRecording() {
        XCTAssertEqual(
            AppTerminationLogic.reply(
                isRecorderInitialized: false,
                isRecording: false,
                isStarting: false
            ),
            .terminateNow
        )
        XCTAssertEqual(
            AppTerminationLogic.reply(
                isRecorderInitialized: true,
                isRecording: false,
                isStarting: false
            ),
            .terminateNow
        )
        XCTAssertEqual(
            AppTerminationLogic.reply(
                isRecorderInitialized: true,
                isRecording: true,
                isStarting: false
            ),
            .terminateLater
        )
        XCTAssertEqual(
            AppTerminationLogic.reply(
                isRecorderInitialized: true,
                isRecording: false,
                isStarting: true
            ),
            .terminateLater
        )
    }

    func testCarbonModifierTranslationMapsEventMasksToCarbonMasks() {
        // Default shortcut is Cmd+Shift (0x120000)
        XCTAssertEqual(
            CarbonModifierTranslation.carbonModifiers(fromEventModifiers: 0x120000),
            UInt32(cmdKey | shiftKey)
        )
        XCTAssertEqual(
            CarbonModifierTranslation.carbonModifiers(fromEventModifiers: 0x40000),
            UInt32(controlKey)
        )
        XCTAssertEqual(
            CarbonModifierTranslation.carbonModifiers(fromEventModifiers: 0x80000),
            UInt32(optionKey)
        )
        XCTAssertEqual(CarbonModifierTranslation.carbonModifiers(fromEventModifiers: 0), 0)
    }

    func testPostRecordingLogicExportsOnlyLoadedIdleEdits() {
        let edit = TimelineEdit(sourceDuration: 10)
        XCTAssertTrue(PostRecordingLogic.canExport(edit: edit, isExporting: false))
        XCTAssertFalse(PostRecordingLogic.canExport(edit: nil, isExporting: false))
        XCTAssertFalse(PostRecordingLogic.canExport(edit: edit, isExporting: true))
    }

    func testPostRecordingLogicSharesOnlyAFileMatchingTheEdit() throws {
        let original = URL(fileURLWithPath: "/tmp/Greendale/Reel-Test.mp4")
        let exportedURL = URL(fileURLWithPath: "/tmp/Greendale/Reel-Test-720p.mp4")
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))

        XCTAssertEqual(PostRecordingLogic.shareURL(original: original, edit: nil, exportedVideo: nil), original)
        XCTAssertEqual(PostRecordingLogic.shareURL(original: original, edit: edit, exportedVideo: nil), original)

        let tailID = try XCTUnwrap(edit.splitClip(at: 8))
        XCTAssertTrue(edit.deleteClip(id: tailID))
        XCTAssertNil(PostRecordingLogic.shareURL(original: original, edit: edit, exportedVideo: nil))

        let exported = ExportedVideo(edit: edit, url: exportedURL)
        XCTAssertEqual(
            PostRecordingLogic.shareURL(original: original, edit: edit, exportedVideo: exported),
            exportedURL
        )

        try edit.addZoomScene(span: TimelineSpan(start: 1, end: 3))
        XCTAssertNil(PostRecordingLogic.shareURL(original: original, edit: edit, exportedVideo: exported))
    }

    func testSavedTimelineEditRoundTripsCutsAndZoomScenes() throws {
        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        edit.trim(.start, to: 1)
        let middle = try XCTUnwrap(edit.splitClip(at: 4))
        _ = try XCTUnwrap(edit.splitClip(at: 6))
        XCTAssertTrue(edit.deleteClip(id: middle))
        let focus = try XCTUnwrap(UnitPoint2D(x: 0.25, y: 0.75))
        let settings = ZoomSceneSettings(level: .init(scale: 2), transitionSpeed: .slow)
        try edit.addZoomScene(span: TimelineSpan(start: 6.5, end: 8), focalPoint: focus, settings: settings)

        let data = try SavedTimelineEdit.encode(edit)
        XCTAssertNotNil(SavedTimelineEdit.decode(data, sourceDuration: 10.01), "rounding in the reported length")
        let restored = try XCTUnwrap(SavedTimelineEdit.decode(data, sourceDuration: 10))
        XCTAssertEqual(restored.keptRanges, edit.keptRanges)
        XCTAssertEqual(restored.deletedClips.map(\.span), edit.deletedClips.map(\.span))
        let scene = try XCTUnwrap(restored.zoomScenes.first)
        XCTAssertEqual(restored.zoomScenes.count, 1)
        XCTAssertEqual(scene.span, TimelineSpan(start: 6.5, end: 8))
        XCTAssertEqual(scene.focalPoint, focus)
        XCTAssertEqual(scene.settings, settings)

        XCTAssertNil(SavedTimelineEdit.decode(data, sourceDuration: 12), "another file's length")
        XCTAssertNil(SavedTimelineEdit.decode(Data("{}".utf8), sourceDuration: 10))
    }

    func testSavedTimelineEditLivesOnTheRecordingUntilEditsAreUndone() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Greendale Debate \(UUID().uuidString).mp4")
        try Data("not a real video".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        var edit = try XCTUnwrap(TimelineEdit(sourceDuration: 10))
        XCTAssertNil(SavedTimelineEdit.load(from: url, sourceDuration: 10))

        let tail = try XCTUnwrap(edit.splitClip(at: 8))
        XCTAssertTrue(edit.deleteClip(id: tail))
        try SavedTimelineEdit.save(edit, to: url)
        XCTAssertEqual(SavedTimelineEdit.load(from: url, sourceDuration: 10)?.editedDuration, 8)

        edit.restoreClip(id: tail)
        try SavedTimelineEdit.save(edit, to: url)
        XCTAssertNil(SavedTimelineEdit.load(from: url, sourceDuration: 10))
        try SavedTimelineEdit.save(edit, to: url)
    }

    @MainActor
    func testTextOverlayLayoutCapsImageHeightForLongText() {
        let layout = TextOverlayLayout.imageSize(
            suggestedTextSize: CGSize(width: 1000, height: 5000),
            fontSize: 48,
            maxWidth: 1600,
            maxImageHeight: 360
        )

        XCTAssertLessThanOrEqual(layout.imageSize.height, 360)
        XCTAssertGreaterThan(layout.textRect.height, 0)
        XCTAssertLessThanOrEqual(layout.textRect.maxY, layout.imageSize.height)
    }

    @MainActor
    func testTextOverlayLayoutKeepsTopPositionVisible() {
        let yOffset = TextOverlayLayout.yOffset(
            screenHeight: 1080,
            overlayHeight: 360,
            margin: 43.2,
            position: .top
        )

        XCTAssertGreaterThanOrEqual(yOffset, 43.2)
        XCTAssertLessThanOrEqual(yOffset + 360, 1080 - 43.2)
    }

    @MainActor
    func testTextOverlayLayoutKeepsOversizedOverlayVisibleAsMuchAsPossible() {
        let yOffset = TextOverlayLayout.yOffset(
            screenHeight: 200,
            overlayHeight: 180,
            margin: 24,
            position: .center
        )

        XCTAssertEqual(yOffset, 24)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func loadSourceInfoPlist() throws -> [String: Any] {
        try loadPropertyList(at: repoRoot().appendingPathComponent("Sources/Info.plist"))
    }

    private func loadPropertyList(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
    }

    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func runProcess(_ executable: String, _ arguments: [String]) throws -> (
        exitCode: Int32,
        stdout: String,
        stderr: String
    ) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        process.waitUntilExit()

        return (
            exitCode: process.terminationStatus,
            stdout: String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
            stderr: String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        )
    }

    @MainActor
    func testDeviceFallbackLogicFormatsDisconnectedLabelsAndWarnings() {
        XCTAssertEqual(
            DeviceFallbackLogic.disconnectedLabel(savedName: "Troy's Blue Yeti"),
            "Troy's Blue Yeti (Disconnected)"
        )
        XCTAssertEqual(
            DeviceFallbackLogic.disconnectedLabel(savedName: "   "),
            "Unavailable device"
        )
        XCTAssertEqual(
            DeviceFallbackLogic.disconnectedLabel(savedName: nil),
            "Unavailable device"
        )
        XCTAssertEqual(
            DeviceFallbackLogic.fallbackWarning(
                missingName: "Greendale USB Mic",
                fallbackName: "MacBook Pro Microphone",
                kind: "microphone"
            ),
            "Greendale USB Mic is disconnected. Using MacBook Pro Microphone instead."
        )
        XCTAssertEqual(
            DeviceFallbackLogic.fallbackWarning(
                missingName: nil,
                fallbackName: "FaceTime HD Camera",
                kind: "camera"
            ),
            "Saved camera is disconnected. Using FaceTime HD Camera instead."
        )
    }

    @MainActor
    func testDeviceNamesPersistAlongsideDeviceIDs() throws {
        let suiteName = "com.rselbach.reel.tests.devices.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.audioDeviceID = "com.greendale.troy-mic"
        settings.audioDeviceName = "Troy's Podcast Mic"
        settings.cameraDeviceID = "com.greendale.abed-cam"
        settings.cameraDeviceName = "Abed's Documentary Cam"

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.audioDeviceID, "com.greendale.troy-mic")
        XCTAssertEqual(reloaded.audioDeviceName, "Troy's Podcast Mic")
        XCTAssertEqual(reloaded.cameraDeviceID, "com.greendale.abed-cam")
        XCTAssertEqual(reloaded.cameraDeviceName, "Abed's Documentary Cam")

        reloaded.audioDeviceID = nil
        XCTAssertNil(reloaded.audioDeviceName)
    }

    @MainActor
    func testUnavailableOutputDirectoryPreservesDefaultsAndSurfacesFallbackWarning() throws {
        let suiteName = "com.rselbach.reel.tests.outdir.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let missingPath = "/Volumes/GreendaleArchive-\(UUID().uuidString)/Takes"
        let expectedURL = URL(fileURLWithPath: missingPath, isDirectory: true)
        defaults.set(missingPath, forKey: "outputDirectory")

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.unavailableOutputDirectory, expectedURL)
        XCTAssertEqual(defaults.string(forKey: "outputDirectory"), missingPath)
        XCTAssertNotNil(settings.outputDirectoryFallbackWarning)
        XCTAssertTrue(settings.outputDirectoryFallbackWarning?.contains("Takes") ?? false)

        // When the drive comes back online, effectiveOutputDirectory resolves to it again.
        let reconnected = settings.effectiveOutputDirectory(isWritable: { _ in true })
        XCTAssertEqual(reconnected.url, expectedURL)
        XCTAssertNil(reconnected.fallbackWarning)
    }

    @MainActor
    func testTextOverlayDefaultsToBottomRightAndAlignsAllSevenPositions() throws {
        let suiteName = "com.rselbach.reel.tests.textpos.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.textOverlayPosition, .bottomRight)
        XCTAssertEqual(AppSettings.TextOverlayPosition.fromStored("Top"), .top)
        XCTAssertEqual(AppSettings.TextOverlayPosition.fromStored("Bottom"), .bottom)
        XCTAssertEqual(AppSettings.TextOverlayPosition.fromStored("bottomRight"), .bottomRight)

        XCTAssertEqual(
            TextOverlayLayout.xOffset(screenWidth: 1000, overlayWidth: 200, margin: 40, position: .bottomLeft),
            40
        )
        XCTAssertEqual(
            TextOverlayLayout.xOffset(screenWidth: 1000, overlayWidth: 200, margin: 40, position: .center),
            400
        )
        XCTAssertEqual(
            TextOverlayLayout.xOffset(screenWidth: 1000, overlayWidth: 200, margin: 40, position: .bottomRight),
            760
        )
        XCTAssertEqual(
            TextOverlayLayout.yOffset(screenHeight: 600, overlayHeight: 60, margin: 30, position: .topRight),
            510
        )
        XCTAssertEqual(
            TextOverlayLayout.yOffset(screenHeight: 600, overlayHeight: 60, margin: 30, position: .bottomRight),
            30
        )
    }

    @MainActor
    func testAfterRecordingActionUsesStandardRevealInFinderWording() {
        XCTAssertEqual(AfterRecordingAction.revealInFinder.displayName, "Reveal in Finder")
    }

    @MainActor
    func testHotkeyRecorderRejectionMessagesExplainWhyShortcutWasRejected() {
        XCTAssertEqual(
            HotkeyRecorderLogic.rejectionMessage(keyCode: KeyCode.r, modifierFlags: [.shift]),
            SettingsText.shortcutMissingModifier
        )
        XCTAssertEqual(
            HotkeyRecorderLogic.rejectionMessage(keyCode: 255, modifierFlags: [.command]),
            SettingsText.shortcutUnsupportedKey
        )
        XCTAssertNil(
            HotkeyRecorderLogic.rejectionMessage(keyCode: KeyCode.r, modifierFlags: [.command, .shift])
        )
        XCTAssertNil(
            HotkeyRecorderLogic.rejectionMessage(keyCode: KeyCode.escape, modifierFlags: [])
        )
    }

    @MainActor
    func testCameraOverlayNormalizedOriginPersistsClampsAndClearsOnCornerPick() throws {
        let suiteName = "com.rselbach.reel.tests.camorigin.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.cameraOverlayNormalizedOrigin = CGPoint(x: 1.4, y: -0.2)
        XCTAssertEqual(settings.cameraOverlayNormalizedOrigin, CGPoint(x: 1.0, y: 0.0))

        settings.cameraOverlayNormalizedOrigin = CGPoint(x: 0.3, y: 0.7)
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.cameraOverlayNormalizedOrigin?.x ?? -1, 0.3, accuracy: 0.000_1)
        XCTAssertEqual(reloaded.cameraOverlayNormalizedOrigin?.y ?? -1, 0.7, accuracy: 0.000_1)
        XCTAssertEqual(reloaded.effectiveCameraNormalizedOrigin.x, 0.3, accuracy: 0.000_1)

        reloaded.cameraPosition = .topLeft
        XCTAssertNil(reloaded.cameraOverlayNormalizedOrigin)
        XCTAssertEqual(reloaded.effectiveCameraNormalizedOrigin.x, 0.0)
        XCTAssertEqual(reloaded.effectiveCameraNormalizedOrigin.y, 1.0)
    }

    @MainActor
    func testAudioMixBalanceAndSeparateTracksPersistAndClamp() throws {
        let suiteName = "com.rselbach.reel.tests.audiomix.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.micVolume, 1.0)
        XCTAssertEqual(settings.systemAudioVolume, 1.0)
        XCTAssertFalse(settings.keepSeparateAudioTracks)

        settings.micVolume = 3.5
        settings.systemAudioVolume = -0.5
        XCTAssertEqual(settings.micVolume, 2.0)
        XCTAssertEqual(settings.systemAudioVolume, 0.0)

        settings.micVolume = 1.25
        settings.systemAudioVolume = 0.75
        settings.keepSeparateAudioTracks = true

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.micVolume, 1.25, accuracy: 0.000_1)
        XCTAssertEqual(reloaded.systemAudioVolume, 0.75, accuracy: 0.000_1)
        XCTAssertTrue(reloaded.keepSeparateAudioTracks)
    }

    @MainActor
    func testRecordingProfilesApplySaveReloadAndDelete() throws {
        let suiteName = "com.rselbach.reel.tests.profiles.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(
            RecordingProfile.builtInProfiles.map(\.name),
            ["Default", "Quick Bug Report", "4K Demo", "GIF Snippet"]
        )

        let bugReport = try XCTUnwrap(RecordingProfile.builtInProfiles.first { $0.name == "Quick Bug Report" })
        settings.applyProfile(bugReport)
        XCTAssertEqual(settings.matchingProfile?.id, bugReport.id)
        XCTAssertEqual(settings.videoResolution, .p1080)
        XCTAssertEqual(settings.countdownDuration, 0)

        settings.videoResolution = .p1440
        settings.frameRate = 60
        XCTAssertNil(settings.matchingProfile)

        let saved = try XCTUnwrap(settings.saveCurrentAsProfile(named: "Greendale Study Session"))
        XCTAssertEqual(settings.matchingProfile?.id, saved.id)
        XCTAssertNil(settings.saveCurrentAsProfile(named: "   "))

        let reloaded = AppSettings(defaults: defaults)
        XCTAssertEqual(reloaded.customProfiles.count, 1)
        XCTAssertEqual(reloaded.matchingProfile?.name, "Greendale Study Session")

        reloaded.deleteCustomProfile(id: saved.id)
        XCTAssertTrue(reloaded.customProfiles.isEmpty)
    }

    @MainActor
    func testVideoResolutionOrderIsMonotonicAndStorageEstimateFormatsCleanly() {
        XCTAssertEqual(
            AppSettings.VideoResolution.allCases,
            [.p720, .p1080, .p1440, .native]
        )

        let summary = VideoStorageEstimate.formattedSummary(
            width: 1920,
            height: 1080,
            frameRate: 30,
            quality: .medium,
            availableBytes: 10_000_000_000
        )
        XCTAssertTrue(summary.contains("MB/min"))
        XCTAssertTrue(summary.contains("fits in free space"))

        XCTAssertNotNil(VideoStorageEstimate.h264CapNote(codec: .h264, resolution: .native))
        XCTAssertNil(VideoStorageEstimate.h264CapNote(codec: .hevc, resolution: .native))
        XCTAssertNil(VideoStorageEstimate.h264CapNote(codec: .h264, resolution: .p1080))
    }
}
