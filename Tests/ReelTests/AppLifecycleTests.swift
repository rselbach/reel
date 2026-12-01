import AppKit
import UniformTypeIdentifiers
import XCTest

@testable import Reel

final class AppLifecycleTests: XCTestCase {
    @MainActor
    func testPromisedRecordingCopiesOffMainActorAndOverwritesExistingPlaceholder() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reel-promised-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("greendale-campus-tour.mp4")
        let destinationURL = tempDir.appendingPathComponent("dropped-recording.mp4")
        let expectedData = Data("troy-and-abed-in-the-morning".utf8)
        try expectedData.write(to: sourceURL)
        try Data("stale-placeholder".utf8).write(to: destinationURL)

        let source = PreviewShareSource()
        source.fileName = { "greendale-campus-tour.mp4" }
        source.file = { sourceURL }

        let recorder = CopyThreadRecorder()
        let promise = PromisedRecording(
            source: source,
            copyFile: { src, dst in
                recorder.record(isMainThread: Thread.isMainThread)
                try PromisedRecording.replaceAndCopyItem(from: src, to: dst)
            }
        )
        let provider = NSFilePromiseProvider(fileType: UTType.mpeg4Movie.identifier, delegate: promise)

        let copyError: Error? = await withCheckedContinuation { continuation in
            promise.filePromiseProvider(provider, writePromiseTo: destinationURL) { error in
                continuation.resume(returning: error)
            }
        }

        XCTAssertNil(copyError)
        XCTAssertEqual(recorder.snapshot(), [false])
        XCTAssertEqual(try Data(contentsOf: destinationURL), expectedData)
    }

    @MainActor
    func testPreviewWindowRetainsConcurrentPromisedRecordingsUntilCompletion() async throws {
        _ = NSApplication.shared

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("reel-concurrent-promises-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sourceURL = tempDir.appendingPathComponent("study-room-f.mp4")
        let firstDestination = tempDir.appendingPathComponent("first-drop.mp4")
        let secondDestination = tempDir.appendingPathComponent("second-drop.mp4")
        let expectedData = Data("six-seasons-and-a-movie".utf8)
        try expectedData.write(to: sourceURL)
        try Data("existing-first".utf8).write(to: firstDestination)
        try Data("existing-second".utf8).write(to: secondDestination)

        let previewWindow = PreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        previewWindow.isReleasedWhenClosed = false
        previewWindow.shareSource.fileName = { "study-room-f.mp4" }
        previewWindow.shareSource.file = { sourceURL }

        let gate = ConcurrentCopyGate()
        let recorder = CopyThreadRecorder()

        weak var weakFirst: PromisedRecording?
        weak var weakSecond: PromisedRecording?

        let firstResult = await withCheckedContinuation { (firstDone: CheckedContinuation<Error?, Never>) in
            let firstCopy = previewWindow.registerPromisedRecording { src, dst in
                recorder.record(isMainThread: Thread.isMainThread)
                gate.enterFirstAndWait()
                try PromisedRecording.replaceAndCopyItem(from: src, to: dst)
            }
            weakFirst = firstCopy.promise

            let secondCopy = previewWindow.registerPromisedRecording { src, dst in
                recorder.record(isMainThread: Thread.isMainThread)
                gate.signalSecondEntered()
                try PromisedRecording.replaceAndCopyItem(from: src, to: dst)
            }
            weakSecond = secondCopy.promise

            XCTAssertEqual(previewWindow.activePromisedRecordingCount, 2)
            XCTAssertNotNil(weakFirst)
            XCTAssertNotNil(weakSecond)

            let firstProvider = NSFilePromiseProvider(
                fileType: UTType.mpeg4Movie.identifier,
                delegate: firstCopy.promise
            )
            let secondProvider = NSFilePromiseProvider(
                fileType: UTType.mpeg4Movie.identifier,
                delegate: secondCopy.promise
            )

            let group = DispatchGroup()
            let errorStore = CopyErrorStore()

            group.enter()
            firstCopy.promise.filePromiseProvider(firstProvider, writePromiseTo: firstDestination) { error in
                errorStore.setFirst(error)
                group.leave()
            }

            group.enter()
            secondCopy.promise.filePromiseProvider(secondProvider, writePromiseTo: secondDestination) { error in
                errorStore.setSecond(error)
                group.leave()
            }

            group.notify(queue: .main) {
                let (firstErr, secondErr) = errorStore.snapshot()
                firstDone.resume(returning: firstErr ?? secondErr)
            }
        }

        XCTAssertNil(firstResult)
        XCTAssertEqual(previewWindow.activePromisedRecordingCount, 0)
        XCTAssertEqual(recorder.snapshot(), [false, false])
        XCTAssertEqual(try Data(contentsOf: firstDestination), expectedData)
        XCTAssertEqual(try Data(contentsOf: secondDestination), expectedData)
    }

    @MainActor
    func testWindowWillCloseResetsPreviewWindowHandlers() async {
        _ = NSApplication.shared

        let appDelegate = AppDelegate()
        let previewWindow = PreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        previewWindow.isReleasedWhenClosed = false

        var undoCalled = false
        var redoCalled = false
        let sampleURL = URL(fileURLWithPath: "/tmp/greendale-clip.mp4")

        previewWindow.undoCommands.canUndo = { true }
        previewWindow.undoCommands.canRedo = { true }
        previewWindow.undoCommands.undo = { undoCalled = true }
        previewWindow.undoCommands.redo = { redoCalled = true }

        previewWindow.shareSource.readyFile = { sampleURL }
        previewWindow.shareSource.fileName = { "greendale-clip.mp4" }
        previewWindow.shareSource.file = { sampleURL }

        appDelegate.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: previewWindow))

        XCTAssertFalse(previewWindow.undoCommands.canUndo())
        XCTAssertFalse(previewWindow.undoCommands.canRedo())
        previewWindow.undoCommands.undo()
        previewWindow.undoCommands.redo()
        XCTAssertFalse(undoCalled)
        XCTAssertFalse(redoCalled)

        XCTAssertNil(previewWindow.shareSource.readyFile())
        XCTAssertEqual(previewWindow.shareSource.fileName(), "Recording.mp4")
        do {
            _ = try await previewWindow.shareSource.shareableFile()
            XCTFail("Expected reset shareSource.shareableFile() to throw CancellationError")
        } catch is CancellationError {
            // Expected after reset.
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testRecordingStartGuardBlocksActivePendingStartingAndStoppingStates() {
        XCTAssertTrue(
            RecordingStartGuard.canStart(
                hasPendingStart: false,
                isRecording: false,
                isStarting: false,
                isStopping: false
            )
        )
        XCTAssertFalse(
            RecordingStartGuard.canStart(
                hasPendingStart: true,
                isRecording: false,
                isStarting: false,
                isStopping: false
            )
        )
        XCTAssertFalse(
            RecordingStartGuard.canStart(
                hasPendingStart: false,
                isRecording: true,
                isStarting: false,
                isStopping: false
            )
        )
        XCTAssertFalse(
            RecordingStartGuard.canStart(
                hasPendingStart: false,
                isRecording: false,
                isStarting: true,
                isStopping: false
            )
        )
        XCTAssertFalse(
            RecordingStartGuard.canStart(
                hasPendingStart: false,
                isRecording: false,
                isStarting: false,
                isStopping: true
            )
        )
    }

    func testLaunchLogicRequestsPermissionWheneverPreflightPasses() {
        XCTAssertTrue(LaunchLogic.showsWelcome(hasShownWelcome: false, hasScreenRecordingAccess: true))
        XCTAssertTrue(LaunchLogic.shouldRequestPermissionOnLaunch(hasScreenRecordingAccess: true))
        XCTAssertFalse(LaunchLogic.shouldRequestPermissionOnLaunch(hasScreenRecordingAccess: false))
    }

    func testWindowPresentationLogicOnlyReassertsTrackedVisibleWindows() {
        XCTAssertTrue(WindowPresentationLogic.shouldReassert(isTracked: true, isVisible: true))
        XCTAssertFalse(WindowPresentationLogic.shouldReassert(isTracked: false, isVisible: true))
        XCTAssertFalse(WindowPresentationLogic.shouldReassert(isTracked: true, isVisible: false))
        XCTAssertFalse(WindowPresentationLogic.shouldReassert(isTracked: false, isVisible: false))
    }

    func testStatusItemClickLogicDoesNotStopWhileStopping() {
        XCTAssertTrue(StatusItemClickLogic.shouldStopRecording(isRecording: true, isRightClick: false))
        XCTAssertFalse(
            StatusItemClickLogic.shouldStopRecording(isRecording: true, isRightClick: false, isStopping: true)
        )
        XCTAssertFalse(
            StatusItemClickLogic.shouldStopRecording(isRecording: true, isRightClick: true, isStopping: true)
        )
    }

    func testStatusItemClickLogicOpensMenuWhenPausedOrActivatedWithoutMouse() {
        XCTAssertFalse(
            StatusItemClickLogic.shouldStopRecording(
                isRecording: true,
                isPaused: true,
                isRightClick: false,
                isMouseClick: true
            )
        )
        XCTAssertFalse(
            StatusItemClickLogic.shouldStopRecording(
                isRecording: true,
                isPaused: false,
                isRightClick: false,
                isMouseClick: false
            )
        )
        XCTAssertTrue(
            StatusItemClickLogic.shouldStopRecording(
                isRecording: true,
                isPaused: false,
                isRightClick: false,
                isMouseClick: true
            )
        )
    }

    func testStatusItemStateAccessibilityDescriptionsAndStartingState() {
        XCTAssertEqual(StatusItemState(isRecording: false, isPaused: false, isStarting: false), .idle)
        XCTAssertEqual(StatusItemState.idle.accessibilityDescription, "Reel")
        XCTAssertEqual(StatusItemState(isRecording: false, isPaused: false, isStarting: true), .starting)
        XCTAssertEqual(StatusItemState.starting.accessibilityDescription, "Reel — Starting")
        XCTAssertEqual(StatusItemState(isRecording: true, isPaused: false, isStarting: false), .recording)
        XCTAssertEqual(StatusItemState.recording.accessibilityDescription, "Reel — Recording")
        XCTAssertEqual(StatusItemState(isRecording: true, isPaused: true, isStarting: false), .paused)
        XCTAssertEqual(StatusItemState.paused.accessibilityDescription, "Reel — Paused")
    }

    func testRecordingToggleLogicIgnoresToggleWhileStopping() {
        XCTAssertEqual(
            RecordingToggleLogic.action(isRecording: true, hasPendingStart: false, isStopping: true),
            .ignore
        )
        XCTAssertEqual(
            RecordingToggleLogic.action(isRecording: false, hasPendingStart: true, isStopping: true),
            .ignore
        )
        XCTAssertEqual(
            RecordingToggleLogic.action(isRecording: false, hasPendingStart: false, isStopping: true),
            .ignore
        )
    }

    func testRecordingMenuStateHidesActiveControlsWhileStopping() {
        XCTAssertEqual(
            RecordingMenuState(isRecording: false, isPaused: false, isStopping: false),
            .idle
        )
        XCTAssertEqual(
            RecordingMenuState(
                isRecording: false,
                isPaused: false,
                isStopping: false,
                hasPendingStart: true,
                isSelectingRegion: false
            ),
            .pending(.countdown)
        )
        XCTAssertEqual(
            RecordingMenuState(
                isRecording: false,
                isPaused: false,
                isStopping: false,
                hasPendingStart: true,
                isSelectingRegion: true
            ),
            .pending(.selectingRegion)
        )
        XCTAssertEqual(
            RecordingMenuState(isRecording: true, isPaused: false, isStopping: false),
            .recording(isPaused: false)
        )
        XCTAssertEqual(
            RecordingMenuState(isRecording: true, isPaused: true, isStopping: false),
            .recording(isPaused: true)
        )
        XCTAssertEqual(
            RecordingMenuState(isRecording: true, isPaused: false, isStopping: true),
            .stopping
        )
        XCTAssertEqual(
            RecordingMenuState(isRecording: true, isPaused: true, isStopping: true),
            .stopping
        )
        XCTAssertEqual(
            RecordingMenuState(isRecording: false, isPaused: false, isStopping: true),
            .stopping
        )
    }

    @MainActor
    func testPreviewWindowShouldCloseConfirmsWhenExportIsInFlight() {
        _ = NSApplication.shared

        let appDelegate = AppDelegate()
        let previewWindow = PreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        previewWindow.isReleasedWhenClosed = false

        var confirmCalls = 0
        var shouldConfirm = false
        appDelegate.confirmCancelExportHandler = {
            confirmCalls += 1
            return shouldConfirm
        }

        XCTAssertTrue(appDelegate.windowShouldClose(previewWindow))
        XCTAssertEqual(confirmCalls, 0)

        previewWindow.isPreviewExporting = true
        XCTAssertFalse(appDelegate.windowShouldClose(previewWindow))
        XCTAssertEqual(confirmCalls, 1)

        shouldConfirm = true
        XCTAssertTrue(appDelegate.windowShouldClose(previewWindow))
        XCTAssertEqual(confirmCalls, 2)

        previewWindow.isPreviewExporting = false
        previewWindow.isExportingProvider = { true }
        shouldConfirm = false
        XCTAssertFalse(appDelegate.windowShouldClose(previewWindow))
        XCTAssertEqual(confirmCalls, 3)
    }

    @MainActor
    func testPreviewWindowCopyPostsNotificationWhenNoTextResponder() {
        _ = NSApplication.shared

        let previewWindow = PreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        previewWindow.isReleasedWhenClosed = false

        var receivedCopyRequest = false
        let observer = NotificationCenter.default.addObserver(
            forName: PreviewWindow.previewCopyRequestedNotification,
            object: previewWindow,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                receivedCopyRequest = true
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let copyItem = NSMenuItem(title: "Copy", action: #selector(PreviewWindow.copy(_:)), keyEquivalent: "c")
        XCTAssertTrue(previewWindow.validateMenuItem(copyItem))

        previewWindow.copy(nil)
        XCTAssertTrue(receivedCopyRequest)
    }

    func testDiscardConfirmationLogicRequiresConfirmationForMenuAndLongShortcutTakes() {
        XCTAssertTrue(DiscardConfirmationLogic.requiresConfirmation(fromShortcut: false, elapsedSeconds: 1))
        XCTAssertFalse(DiscardConfirmationLogic.requiresConfirmation(fromShortcut: true, elapsedSeconds: 4))
        XCTAssertFalse(DiscardConfirmationLogic.requiresConfirmation(fromShortcut: true, elapsedSeconds: 10))
        XCTAssertTrue(DiscardConfirmationLogic.requiresConfirmation(fromShortcut: true, elapsedSeconds: 10.5))
    }

    func testRecordingCuesUseDistinctSoundNames() {
        let cues: [RecordingCue] = [.start, .stop, .discard, .pause, .resume]
        let names = cues.map(\.soundName)
        XCTAssertEqual(Set(names).count, cues.count)
        XCTAssertTrue(names.allSatisfy { !$0.isEmpty })
    }

    func testMenuTextFormatAndQuickRecordTitleTruncateLongLabels() {
        let longTitle = "Greendale Community College — Study Room F Annual Paintball Planning Document"
        let formatted = MenuTextFormat.truncated("  First line\n\nSecond line  ", maxLength: 60)
        XCTAssertEqual(formatted, "First line Second line")

        let quickTitle = QuickRecordTitle.text(
            mode: .window,
            displayLabel: nil,
            windowLabel: longTitle,
            regionOutputSize: nil
        )
        XCTAssertNotNil(quickTitle)
        XCTAssertTrue(quickTitle?.hasPrefix(QuickRecordTitle.prefix) == true)
        XCTAssertTrue(quickTitle?.hasSuffix("…") == true)
        XCTAssertLessThanOrEqual(
            quickTitle?.count ?? Int.max,
            QuickRecordTitle.prefix.count + QuickRecordTitle.maxLabelLength
        )
    }

    func testErrorAlertActionInferredFromCommonFailureMessages() {
        XCTAssertEqual(
            ErrorAlertAction.inferred(from: "Microphone access was denied in System Settings."),
            .openSystemSettings(.microphone)
        )
        XCTAssertEqual(
            ErrorAlertAction.inferred(from: "Camera permission is required for overlay."),
            .openSystemSettings(.camera)
        )
        XCTAssertEqual(
            ErrorAlertAction.inferred(from: "Not enough free space in /Users/troy/Movies/Reel to record."),
            .chooseOutputFolder
        )
        XCTAssertEqual(
            ErrorAlertAction.inferred(from: "Output directory is not writable: /Volumes/Greendale"),
            .chooseOutputFolder
        )
        XCTAssertNil(ErrorAlertAction.inferred(from: "Unexpected encoder error."))
    }

    @MainActor
    func testWindowShouldClosePostsCancelExportNotificationWhenConfirmed() {
        let delegate = AppDelegate()
        let window = PreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isPreviewExporting = true

        nonisolated(unsafe) var postedWindow: NSWindow?
        let observer = NotificationCenter.default.addObserver(
            forName: .reelPreviewCancelExportRequested,
            object: window,
            queue: .main
        ) { notification in
            postedWindow = notification.object as? NSWindow
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        delegate.confirmCancelExportHandler = { false }
        XCTAssertFalse(delegate.windowShouldClose(window))
        XCTAssertNil(postedWindow)

        delegate.confirmCancelExportHandler = { true }
        XCTAssertTrue(delegate.windowShouldClose(window))
        XCTAssertTrue(postedWindow === window)
    }

    @MainActor
    func testPreviewWindowValidateMenuItemUsesDynamicUndoAndRedoTitles() {
        let window = PreviewWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.undoCommands.canUndo = { true }
        window.undoCommands.undoActionName = { "Trim" }
        window.undoCommands.canRedo = { true }
        window.undoCommands.redoActionName = { "Add Zoom" }

        let undoItem = NSMenuItem(title: "Undo", action: #selector(PreviewWindow.undo(_:)), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: #selector(PreviewWindow.redo(_:)), keyEquivalent: "z")

        XCTAssertTrue(window.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, "Undo Trim")
        XCTAssertTrue(window.validateMenuItem(redoItem))
        XCTAssertEqual(redoItem.title, "Redo Add Zoom")

        window.undoCommands.canUndo = { false }
        window.undoCommands.canRedo = { false }
        XCTAssertFalse(window.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, "Undo")
        XCTAssertFalse(window.validateMenuItem(redoItem))
        XCTAssertEqual(redoItem.title, "Redo")
    }
}

private final class CopyThreadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []

    func record(isMainThread: Bool) {
        lock.lock()
        values.append(isMainThread)
        lock.unlock()
    }

    func snapshot() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class ConcurrentCopyGate: @unchecked Sendable {
    private let secondEntered = DispatchSemaphore(value: 0)

    func enterFirstAndWait() {
        _ = secondEntered.wait(timeout: .now() + 5)
    }

    func signalSecondEntered() {
        secondEntered.signal()
    }
}

private final class CopyErrorStore: @unchecked Sendable {
    private let lock = NSLock()
    private var first: Error?
    private var second: Error?

    func setFirst(_ error: Error?) {
        lock.lock()
        first = error
        lock.unlock()
    }

    func setSecond(_ error: Error?) {
        lock.lock()
        second = error
        lock.unlock()
    }

    func snapshot() -> (Error?, Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (first, second)
    }
}
