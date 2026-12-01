import AppKit
import Sparkle
import SwiftUI
import UniformTypeIdentifiers
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel", category: "AppDelegate")

enum AppMenuText {
    static let startRecording = "Start Recording..."
    static let selectingRegion = "Selecting Area..."
    static let startingRecording = "Starting Recording..."
    static let cancelSelection = "Cancel Selection"
    static let cancelCountdown = "Cancel Countdown"
    static let recordingInProgress = "● Recording..."
    static let finishingRecording = "Finishing Recording..."
    static let stopRecording = "Stop Recording"
    static let discardRecording = "Discard Recording"
    static let pauseRecording = "Pause Recording"
    static let resumeRecording = "Resume Recording"
    static let recordingPaused = "❚❚ Paused"
    static let recordingToolTip = "Reel — click to stop recording, right-click for pause & discard"
    static let pausedToolTip = "Reel — paused, click for recording controls"
    static let startingToolTip = "Reel — starting recording, click to cancel"
    static let recordingDiscarded = "Recording discarded"
    static let discardConfirmationTitle = "Discard this recording?"
    static let discardConfirmationMessage = "The take will be moved to the Trash."
    static let discard = "Discard"
    static let cancel = "Cancel"
    static let aboutReel = "About Reel"
    static let checkForUpdates = "Check for Updates..."
    static let settings = "Settings..."
    static let openShortcutsSettings = "Open Shortcuts Settings..."
    static let openSystemSettings = "Open System Settings..."
    static let chooseOutputFolder = "Choose Output Folder..."
    static let dismissError = "Dismiss Error"
    static let quitReel = "Quit Reel"
    static let openRecordingsFolder = "Open Recordings Folder"
    static let recentRecordings = "Recent Recordings"
    static let clearRecent = "Clear Recent"
    static let revealInFinder = "Reveal in Finder"
    static let cancelExportTitle = "Cancel in-progress export?"
    static let cancelExportMessage = "Closing this window will cancel the active export."
    static let keepExporting = "Keep Exporting"
    static let closeAndCancelExport = "Close & Cancel"
    static let couldNotOpenRecording = "Could not open recording"
    static let couldNotOpenRecordingsFolder = "Could not open recordings folder"
    static let hotkeyError = "Hotkey Error"
    static let recordingFailed = "Recording Failed"
    static let recordingWarning = "Recording Warning"
    static let recordingStopped = "Recording Stopped"
    static let couldNotRevealRecording = "Could not reveal recording"
    static let couldNotDeleteRecording = "Could not move recording to Trash"
    static let newRecordingTitle = "New Recording"
    static let settingsWindowTitle = "Reel Settings"
}

enum MainMenuText {
    static let hideReel = "Hide Reel"
    static let hideOthers = "Hide Others"
    static let showAll = "Show All"
    static let file = "File"
    static let newRecording = "New Recording"
    static let closeWindow = "Close Window"
    static let edit = "Edit"
    static let undo = "Undo"
    static let redo = "Redo"
    static let cut = "Cut"
    static let copy = "Copy"
    static let paste = "Paste"
    static let selectAll = "Select All"
    static let window = "Window"
    static let minimize = "Minimize"
    static let zoom = "Zoom"
    static let bringAllToFront = "Bring All to Front"
    static let close = "Close"
}

enum PreviewPlacement {
    static let cascadeOffset: CGFloat = 24

    /// Places a new preview down and to the right of the last one, so a
    /// second preview never lands exactly on top of the first. Keeps the
    /// frame it was given when the step would leave the screen.
    static func cascadedFrame(_ frame: CGRect, after previous: CGRect, within visibleFrame: CGRect) -> CGRect {
        let cascaded = CGRect(
            x: previous.minX + cascadeOffset,
            y: previous.maxY - cascadeOffset - frame.height,
            width: frame.width,
            height: frame.height
        )
        return visibleFrame.contains(cascaded) ? cascaded : frame
    }
}

/// A preview's window. The Edit menu's Undo and Redo travel the responder
/// chain to the window, which answers them from the preview's own history
/// instead of from its empty undo manager.
final class PreviewWindow: NSWindow {
    static let previewCopyRequestedNotification = Notification.Name("reelPreviewCopyRequested")

    var undoCommands = PreviewUndoCommands()
    var shareSource = PreviewShareSource()
    /// Set to true while PostRecordingView has an export in flight so
    /// windowShouldClose can confirm before aborting it.
    var isPreviewExporting = false
    /// Optional dynamic export-state hook for callers that prefer a closure.
    var isExportingProvider: (() -> Bool)?
    /// Kept while drags are in flight; each file promise holds its delegate
    /// weakly.
    private var promisedRecordings: [UUID: PromisedRecording] = [:]
    private var draggingSessionPromises: [ObjectIdentifier: UUID] = [:]

    var activePromisedRecordingCount: Int { promisedRecordings.count }

    var hasInFlightExport: Bool {
        isPreviewExporting || (isExportingProvider?() ?? false) || activePromisedRecordingCount > 0
    }

    func registerPromisedRecording(
        copyFile: @escaping PromisedRecording.FileCopier = PromisedRecording.replaceAndCopyItem
    ) -> (id: UUID, promise: PromisedRecording) {
        let id = UUID()
        let promise = PromisedRecording(source: shareSource, copyFile: copyFile) { [weak self] in
            self?.promisedRecordings.removeValue(forKey: id)
        }
        promisedRecordings[id] = promise
        return (id, promise)
    }

    /// Drags edits that are not rendered yet as a file promise, which
    /// Finder and Mail fill in once the render finishes.
    func beginPromisedFileDrag(with event: NSEvent) {
        guard let view = contentView else { return }
        let (id, promise) = registerPromisedRecording()
        let provider = NSFilePromiseProvider(fileType: UTType.mpeg4Movie.identifier, delegate: promise)
        let item = NSDraggingItem(pasteboardWriter: provider)
        let point = view.convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(
            NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32),
            contents: NSWorkspace.shared.icon(for: .mpeg4Movie)
        )
        let session = view.beginDraggingSession(with: [item], event: event, source: self)
        draggingSessionPromises[ObjectIdentifier(session)] = id
    }

    @objc func undo(_ sender: Any?) {
        undoCommands.undo()
    }

    @objc func redo(_ sender: Any?) {
        undoCommands.redo()
    }

    @objc func copy(_ sender: Any?) {
        if let text = firstResponder as? NSText {
            text.copy(sender)
            return
        }
        NotificationCenter.default.post(name: Self.previewCopyRequestedNotification, object: self)
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)):
            let canUndo = undoCommands.canUndo()
            if canUndo, let actionName = undoCommands.undoActionName(), !actionName.isEmpty {
                menuItem.title = "\(MainMenuText.undo) \(actionName)"
            } else {
                menuItem.title = MainMenuText.undo
            }
            return canUndo
        case #selector(redo(_:)):
            let canRedo = undoCommands.canRedo()
            if canRedo, let actionName = undoCommands.redoActionName(), !actionName.isEmpty {
                menuItem.title = "\(MainMenuText.redo) \(actionName)"
            } else {
                menuItem.title = MainMenuText.redo
            }
            return canRedo
        case #selector(copy(_:)):
            return true
        default:
            return super.validateMenuItem(menuItem)
        }
    }
}

extension PreviewWindow: NSDraggingSource {
    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        let sessionKey = ObjectIdentifier(session)
        guard let promiseID = draggingSessionPromises.removeValue(forKey: sessionKey) else { return }
        if operation.isEmpty {
            promisedRecordings.removeValue(forKey: promiseID)
        }
    }
}

/// Writes the preview's shareable file where a promised drag was dropped.
final class PromisedRecording: NSObject, NSFilePromiseProviderDelegate {
    typealias FileCopier = @Sendable (URL, URL) throws -> Void

    private let source: PreviewShareSource
    private let fileName: String
    private let copyFile: FileCopier
    private let onFinish: (@MainActor () -> Void)?

    @MainActor
    init(
        source: PreviewShareSource,
        copyFile: @escaping FileCopier = PromisedRecording.replaceAndCopyItem,
        onFinish: (@MainActor () -> Void)? = nil
    ) {
        self.source = source
        fileName = source.fileName()
        self.copyFile = copyFile
        self.onFinish = onFinish
    }

    static func replaceAndCopyItem(from sourceURL: URL, to destinationURL: URL) throws {
        let normalizedSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
        let normalizedDestination = destinationURL.standardizedFileURL.resolvingSymlinksInPath()
        guard normalizedSource != normalizedDestination else { return }

        let fileManager = FileManager.default
        let destinationPath = destinationURL.path(percentEncoded: false)
        if fileManager.fileExists(atPath: destinationPath)
            || ((try? fileManager.attributesOfItem(atPath: destinationPath)) != nil)
        {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.copyItem(at: sourceURL, to: destinationURL)
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        fileName
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        nonisolated(unsafe) let completion = completionHandler
        let source = source
        let copyFile = copyFile
        let onFinish = onFinish
        Task { @MainActor in
            defer { onFinish?() }
            do {
                let file = try await source.shareableFile()
                try await Task.detached(priority: .userInitiated) {
                    try copyFile(file, url)
                }.value
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }
}

enum StatusItemClickLogic {
    /// Left-click stops an active, unpaused recording immediately (stop
    /// latency matters at the end of a take). When paused, left-click opens
    /// the recording menu instead of terminating the take. Right-click,
    /// non-mouse activation (keyboard/VoiceOver), idle, or stopping states
    /// always open the menu.
    static func shouldStopRecording(
        isRecording: Bool,
        isPaused: Bool = false,
        isRightClick: Bool,
        isMouseClick: Bool = true,
        isStopping: Bool = false
    ) -> Bool {
        isRecording && !isPaused && !isStopping && isMouseClick && !isRightClick
    }
}

enum RecordingToggleLogic {
    enum Action: Equatable {
        case start
        case cancelPendingStart
        case stop
        case ignore
    }

    static func action(
        isRecording: Bool,
        hasPendingStart: Bool,
        isStopping: Bool = false
    ) -> Action {
        if isStopping {
            return .ignore
        }
        if isRecording {
            return .stop
        }
        return hasPendingStart ? .cancelPendingStart : .start
    }
}

enum PendingStartKind: Equatable {
    case selectingRegion
    case countdown
}

enum RecordingMenuState: Equatable {
    case idle
    case pending(PendingStartKind)
    case recording(isPaused: Bool)
    case stopping

    init(
        isRecording: Bool,
        isPaused: Bool,
        isStopping: Bool,
        hasPendingStart: Bool = false,
        isSelectingRegion: Bool = false
    ) {
        if isStopping {
            self = .stopping
        } else if isRecording {
            self = .recording(isPaused: isPaused)
        } else if hasPendingStart {
            self = .pending(isSelectingRegion ? .selectingRegion : .countdown)
        } else {
            self = .idle
        }
    }
}

enum RecordingStartGuard {
    static func canStart(
        hasPendingStart: Bool,
        isRecording: Bool,
        isStarting: Bool,
        isStopping: Bool = false
    ) -> Bool {
        !hasPendingStart && !isRecording && !isStarting && !isStopping
    }
}

/// A global shortcut as a menu key equivalent, so the status menu shows the
/// combination that works from anywhere instead of one that works only
/// while the menu is open.
struct MenuShortcut: Equatable {
    let key: String
    let modifiers: NSEvent.ModifierFlags

    private static let functionKeys: [UInt16] = [
        KeyCode.f1, KeyCode.f2, KeyCode.f3, KeyCode.f4, KeyCode.f5, KeyCode.f6,
        KeyCode.f7, KeyCode.f8, KeyCode.f9, KeyCode.f10, KeyCode.f11, KeyCode.f12,
    ]

    private static let specialKeys: [UInt16: Int] = [
        KeyCode.space: 0x20,
        KeyCode.return: 0x0D,
        KeyCode.tab: 0x09,
        KeyCode.delete: NSBackspaceCharacter,
        KeyCode.forwardDelete: NSDeleteFunctionKey,
        KeyCode.escape: 0x1B,
    ]

    init?(_ combo: AppSettings.HotkeyCombo) {
        guard let key = Self.key(for: combo.keyCode) else { return nil }
        self.key = key
        modifiers = NSEvent.ModifierFlags(rawValue: UInt(combo.modifiers))
            .intersection([.command, .option, .control, .shift])
    }

    private static func key(for keyCode: UInt16) -> String? {
        if let index = functionKeys.firstIndex(of: keyCode) {
            return character(NSF1FunctionKey + index)
        }
        if let code = specialKeys[keyCode] {
            return character(code)
        }
        // Menus take the unshifted character and draw it uppercase.
        return AppSettings.HotkeyCombo.keyCodeNames[keyCode]?.lowercased()
    }

    private static func character(_ code: Int) -> String? {
        UnicodeScalar(code).map { String(Character($0)) }
    }
}

enum MenuTextFormat {
    /// Collapses newlines and excess whitespace, then truncates with an
    /// ellipsis so long error messages or window titles never stretch a menu.
    static func truncated(_ text: String, maxLength: Int = 60) -> String {
        let collapsed =
            text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard maxLength > 1, collapsed.count > maxLength else {
            return collapsed
        }
        return String(collapsed.prefix(maxLength - 1)) + "…"
    }
}

enum QuickRecordTitle {
    static let prefix = "Record "
    static let maxLabelLength = 48

    /// The menu item that records what the toggle shortcut is pointed at,
    /// without the picker. Returns nil when nothing is selected yet, in which
    /// case the shortcut opens the picker instead.
    static func text(
        mode: RecordingMode,
        displayLabel: String?,
        windowLabel: String?,
        regionOutputSize: CGSize?
    ) -> String? {
        switch mode {
        case .display:
            return displayLabel.map { prefix + MenuTextFormat.truncated($0, maxLength: maxLabelLength) }
        case .window:
            return windowLabel.map { prefix + MenuTextFormat.truncated($0, maxLength: maxLabelLength) }
        case .region:
            guard let regionOutputSize else { return nil }
            let width = Int(regionOutputSize.width.rounded())
            let height = Int(regionOutputSize.height.rounded())
            return "\(prefix)Area (\(width) × \(height) px)"
        }
    }
}

/// What the status item shows. A paused take gets its own symbol and color,
/// so a forgotten pause does not pass for a live recording.
enum StatusItemState: Equatable {
    case idle
    case starting
    case recording
    case paused

    init(isRecording: Bool, isPaused: Bool, isStarting: Bool = false) {
        switch (isRecording, isPaused, isStarting) {
        case (true, true, _): self = .paused
        case (true, false, _): self = .recording
        case (false, _, true): self = .starting
        case (false, _, false): self = .idle
        }
    }

    var symbolName: String {
        switch self {
        case .idle, .starting: return "record.circle"
        case .recording: return "record.circle.fill"
        case .paused: return "pause.circle.fill"
        }
    }

    var tint: NSColor? {
        switch self {
        case .idle: return nil
        case .starting: return .systemOrange
        case .recording: return .red
        case .paused: return .systemOrange
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .idle: return "Reel"
        case .starting: return "Reel — Starting"
        case .recording: return "Reel — Recording"
        case .paused: return "Reel — Paused"
        }
    }
}

/// Short system sounds confirming take transitions, for when the menu bar is
/// not being watched.
enum RecordingCue: Equatable {
    case start
    case stop
    case discard
    case pause
    case resume

    var soundName: String {
        switch self {
        case .start: return "Tink"
        case .stop: return "Bottle"
        case .discard: return "Funk"
        case .pause: return "Pop"
        case .resume: return "Purr"
        }
    }

    @MainActor
    func play() {
        guard AppSettings.shared.playSoundCues else { return }
        guard let sound = NSSound(named: soundName) else {
            logger.warning("Missing system sound for recording cue: \(soundName, privacy: .public)")
            return
        }
        sound.play()
    }
}

enum DiscardConfirmationLogic {
    /// Takes longer than this many seconds require confirmation even when
    /// triggered via the global discard shortcut, preventing accidental loss
    /// of longer recordings.
    static let shortcutConfirmThreshold: TimeInterval = 10

    static func requiresConfirmation(fromShortcut: Bool, elapsedSeconds: TimeInterval) -> Bool {
        if !fromShortcut {
            return true
        }
        return elapsedSeconds > shortcutConfirmThreshold
    }
}

enum ErrorAlertAction: Equatable {
    case openSystemSettings(PrivacyPermission)
    case chooseOutputFolder
    case openShortcutsSettings

    var buttonTitle: String {
        switch self {
        case .openSystemSettings: return AppMenuText.openSystemSettings
        case .chooseOutputFolder: return AppMenuText.chooseOutputFolder
        case .openShortcutsSettings: return AppMenuText.openShortcutsSettings
        }
    }

    static func inferred(from message: String) -> ErrorAlertAction? {
        let lower = message.lowercased()
        let isPermissionIssue =
            lower.contains("permission") || lower.contains("access") || lower.contains("denied")
            || lower.contains("system settings")
        if isPermissionIssue {
            if lower.contains("microphone") || lower.contains("audio input") {
                return .openSystemSettings(.microphone)
            }
            if lower.contains("camera") {
                return .openSystemSettings(.camera)
            }
            if lower.contains("screen recording") {
                return .openSystemSettings(.screenRecording)
            }
        }
        if lower.contains("free space") || lower.contains("disk") || lower.contains("not writable")
            || lower.contains("output directory") || lower.contains("output folder")
            || lower.contains("could not create")
        {
            return .chooseOutputFolder
        }
        return nil
    }
}

/// Brief non-activating floating HUD for status feedback such as discarding a
/// take via global shortcut.
@MainActor
final class StatusToastHUD {
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?

    func show(message: String, duration: Duration = .milliseconds(1600)) {
        dismissTask?.cancel()
        panel?.orderOut(nil)

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        label.alignment = .center
        label.sizeToFit()

        let paddingX: CGFloat = 20
        let paddingY: CGFloat = 12
        let size = NSSize(
            width: max(180, label.frame.width + paddingX * 2),
            height: label.frame.height + paddingY * 2
        )

        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = NSPoint(
            x: screenFrame.midX - size.width / 2,
            y: screenFrame.minY + 80
        )

        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        visualEffect.material = .hudWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 12
        visualEffect.layer?.masksToBounds = true

        label.frame = NSRect(
            x: (size.width - label.frame.width) / 2,
            y: (size.height - label.frame.height) / 2,
            width: label.frame.width,
            height: label.frame.height
        )
        visualEffect.addSubview(label)
        panel.contentView = visualEffect

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        self.panel = panel

        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                panel.animator().alphaValue = 1
            }
        }

        dismissTask = Task { @MainActor [weak self, weak panel] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let panel else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.orderOut(nil)
                if self?.panel === panel { self?.panel = nil }
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.25
                    panel.animator().alphaValue = 0
                } completionHandler: {
                    Task { @MainActor in
                        panel.orderOut(nil)
                        if self?.panel === panel { self?.panel = nil }
                    }
                }
            }
        }
    }
}

enum WindowTracking {
    /// The recorded window's frame is polled rather than observed. At 1 Hz the
    /// camera overlay and capture border visibly lagged behind a window being
    /// dragged; CGWindowListCopyWindowInfo for a single window is cheap enough
    /// to run at something closer to UI rates.
    static let interval: TimeInterval = 1.0 / 15
}

enum RecordingElapsedFormat {
    static func string(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let mins = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

enum LaunchLogic {
    /// The welcome explains the menu bar icon and asks for screen recording
    /// with context. It comes back on every launch until access is granted,
    /// instead of Reel firing the bare system prompt.
    static func showsWelcome(hasShownWelcome: Bool, hasScreenRecordingAccess: Bool) -> Bool {
        !hasShownWelcome || !hasScreenRecordingAccess
    }

    static func shouldRequestPermissionOnLaunch(hasScreenRecordingAccess: Bool) -> Bool {
        hasScreenRecordingAccess
    }
}

enum WindowPresentationLogic {
    /// Reasserting focus on the next runloop tick must skip windows that
    /// were already closed or hidden so they are never resurrected.
    static func shouldReassert(isTracked: Bool, isVisible: Bool) -> Bool {
        isTracked && isVisible
    }
}

enum AppTerminationLogic {
    static func reply(
        isRecorderInitialized: Bool,
        isRecording: Bool,
        isStarting: Bool
    ) -> NSApplication.TerminateReply {
        guard isRecorderInitialized else { return .terminateNow }
        return isRecording || isStarting ? .terminateLater : .terminateNow
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private var screenRecorder: ScreenRecorder!
    private var settingsWindow: NSWindow?
    private var recordingDialogWindow: NSWindow?
    /// Every open preview. A recording can finish while an earlier
    /// preview is still open, so there can be more than one.
    private var previewWindows: [NSWindow] = []
    private var aboutWindow: NSWindow?
    private var welcomeWindow: NSWindow?
    private var permissionCenter: PermissionCenter!
    private var isCountdownActive = false
    private var isSelectingRegion = false
    private var activeCountdown: CountdownOverlay?
    private var recordingStartTask: Task<Void, Never>?
    private var lastRecordingOverrides: RecordingOverrides = .none
    private var isPresentingRecordingDialog = false
    private var activeStopCount = 0
    private var isStoppingRecording: Bool { activeStopCount > 0 }
    private var hotkeyObserver: NSObjectProtocol?
    private var cameraOverlayController: CameraOverlayController?
    private var captureBoundsIndicator: CaptureBoundsIndicator?
    private var discardToastHUD: StatusToastHUD?
    private var recordingTimer: Timer?
    private var recordingStartedAt: Date?
    /// Time spent paused, excluded from the elapsed readout so it reflects
    /// what is actually in the file.
    private var pausedTotal: TimeInterval = 0
    private var pausedAt: Date?
    private var statusMenu: NSMenu?
    private var windowTrackingTimer: Timer?
    // Sparkle needs a real app bundle; under `swift run` there is no
    // Info.plist and starting the updater misbehaves, so it stays nil in
    // unbundled dev builds.
    private var updaterController: SPUStandardUpdaterController?
    /// Hook for unit tests to simulate user confirmation when closing a
    /// PreviewWindow during an in-flight export.
    var confirmCancelExportHandler: (() -> Bool)?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reply = AppTerminationLogic.reply(
            isRecorderInitialized: screenRecorder != nil,
            isRecording: screenRecorder?.isRecording ?? false,
            isStarting: screenRecorder?.isStarting ?? false
        )
        guard reply == .terminateLater else { return reply }

        // Finalize the in-flight recording before quitting so it isn't lost.
        Task { @MainActor in
            activeStopCount += 1
            defer { activeStopCount -= 1 }
            hideCameraOverlay()
            await screenRecorder.stopRecording()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let observer = hotkeyObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        HotkeyManager.shared.stop()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task.detached(priority: .utility) {
            ShareTempStorage.cleanupStaleShareFolders()
        }

        screenRecorder = ScreenRecorder()
        screenRecorder.onUnexpectedStop = { [weak self] in
            self?.handleUnexpectedStop()
        }
        screenRecorder.onRecordingStateChanged = { [weak self] isRecording in
            self?.updateIcon(isRecording: isRecording)
        }
        screenRecorder.onPauseStateChanged = { [weak self] isPaused in
            self?.updatePauseState(isPaused)
        }
        screenRecorder.onWarning = { [weak self] message in
            self?.showStatusToast(message, duration: .seconds(4))
        }
        screenRecorder.requestSaveDestination = { [weak self] request in
            await self?.promptForSaveDestination(request)
        }
        permissionCenter = PermissionCenter(recorder: screenRecorder)
        permissionCenter.onChange = { [weak self] in
            self?.rebuildMenu()
            self?.applyStatusItemAppearance()
        }

        if Bundle.main.bundleIdentifier != nil {
            updaterController = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
        }

        installMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem.button {
            button.imagePosition = .imageLeft
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        applyStatusItemAppearance()

        AppSettings.shared.checkLaunchAtLoginStatus()
        setupHotkey()

        hotkeyObserver = NotificationCenter.default.addObserver(
            forName: AppSettings.hotkeyChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildMenu()
                self?.applyStatusItemAppearance()
            }
        }

        // Checked without prompting: asking ScreenCaptureKit for content
        // would show the bare system prompt on every launch.
        let hasScreenRecordingAccess = CGPreflightScreenCaptureAccess()
        if LaunchLogic.showsWelcome(
            hasShownWelcome: AppSettings.shared.hasShownWelcome,
            hasScreenRecordingAccess: hasScreenRecordingAccess
        ) {
            rebuildMenu()
            showWelcome()
        }
        if LaunchLogic.shouldRequestPermissionOnLaunch(hasScreenRecordingAccess: hasScreenRecordingAccess) {
            Task { @MainActor in
                await screenRecorder.requestPermission()
                screenRecorder.restoreRememberedTarget()
                rebuildMenu()
                applyStatusItemAppearance()
            }
        }
    }

    /// Reel never shows a menu bar of its own, but AppKit still routes key
    /// equivalents through the main menu. Without one, ⌘C, ⌘V, ⌘A, ⌘Z, and ⌘W
    /// do nothing in Reel's windows.
    private func installMainMenu() {
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: AppMenuText.aboutReel, action: #selector(showAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: AppMenuText.settings, action: #selector(openPreferences), keyEquivalent: ",")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: MainMenuText.hideReel, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(
            withTitle: MainMenuText.hideOthers,
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: MainMenuText.showAll,
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: AppMenuText.quitReel, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let fileMenu = NSMenu(title: MainMenuText.file)
        fileMenu.addItem(
            withTitle: MainMenuText.newRecording,
            action: #selector(showRecordingDialog),
            keyEquivalent: "n"
        )
        fileMenu.addItem(.separator())
        fileMenu.addItem(
            withTitle: MainMenuText.closeWindow,
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )

        let editMenu = NSMenu(title: MainMenuText.edit)
        editMenu.addItem(withTitle: MainMenuText.undo, action: #selector(PreviewWindow.undo(_:)), keyEquivalent: "z")
        let redo = editMenu.addItem(
            withTitle: MainMenuText.redo, action: #selector(PreviewWindow.redo(_:)), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: MainMenuText.cut, action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: MainMenuText.copy, action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: MainMenuText.paste, action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(
            withTitle: MainMenuText.selectAll, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowMenu = NSMenu(title: MainMenuText.window)
        windowMenu.addItem(
            withTitle: MainMenuText.minimize, action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: MainMenuText.zoom, action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: MainMenuText.bringAllToFront,
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )

        let mainMenu = NSMenu()
        for submenu in [appMenu, fileMenu, editMenu, windowMenu] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        NSApp.mainMenu = mainMenu
        // AppKit lists Reel's open windows at the end of this menu.
        NSApp.windowsMenu = windowMenu
    }

    private func showWelcome(activate: Bool = true) {
        if welcomeWindow == nil {
            let welcomeView = WelcomeView(
                permissions: permissionCenter,
                onGrant: { [weak self] permission in
                    self?.grant(permission)
                },
                onDismiss: { [weak self] in
                    guard let self else { return }
                    let readyToRecord = self.permissionCenter.state(of: .screenRecording) == .granted
                    self.welcomeWindow?.close()
                    if readyToRecord {
                        self.showRecordingDialog()
                    }
                },
                onOpenShortcutsSettings: { [weak self] in
                    self?.showPreferences(pane: .shortcuts)
                }
            )
            welcomeWindow = makeWindow(
                title: WelcomeText.windowTitle,
                styleMask: [.titled, .closable],
                rootView: welcomeView
            )
        }

        presentWindow(welcomeWindow, activate: activate)
        permissionCenter.startMonitoring()
    }

    private func grant(_ permission: PrivacyPermission) {
        guard permissionCenter.state(of: permission) != .needsRelaunch else {
            relaunchFromMenu()
            return
        }
        Task { @MainActor in
            do {
                try await permissionCenter.grant(permission, beside: welcomeWindow)
            } catch {
                showErrorAlert(title: PermissionText.openSettingsFailedTitle, message: error.localizedDescription)
            }
        }
    }

    /// The menu and the picker send a missing screen recording permission
    /// here, where the welcome window guides the user through System
    /// Settings.
    @objc private func grantScreenRecordingAccess() {
        showWelcome(activate: false)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.permissionCenter.refresh()
            guard self.welcomeWindow != nil else { return }
            if self.permissionCenter.state(of: .screenRecording) == .granted {
                self.presentWindow(self.welcomeWindow, activate: true)
                return
            }
            self.grant(.screenRecording)
        }
    }

    private func setupHotkey() {
        HotkeyManager.shared.onTrigger = { [weak self] action in
            switch action {
            case .toggleRecording:
                self?.handleToggleRecording()
            case .pauseRecording:
                self?.screenRecorder.togglePause()
            case .discardRecording:
                self?.discardRecording(fromShortcut: true)
            case .openRecordingPicker:
                self?.showRecordingDialog()
            }
        }

        HotkeyManager.shared.onHotkeyDisabled = { [weak self] message in
            self?.showHotkeyDisabledAlert(message: message)
        }

        HotkeyManager.shared.onRegistrationStateChanged = { [weak self] in
            SettingsRuntimeState.shared.failedHotkeyActions = HotkeyManager.shared.failedActions
            self?.rebuildMenu()
            self?.applyStatusItemAppearance()
        }

        HotkeyManager.shared.start()
        SettingsRuntimeState.shared.failedHotkeyActions = HotkeyManager.shared.failedActions
    }

    private func handleToggleRecording(overrides: RecordingOverrides = .none) {
        switch RecordingToggleLogic.action(
            isRecording: screenRecorder.isRecording,
            hasPendingStart: recordingStartTask != nil,
            isStopping: isStoppingRecording
        ) {
        case .ignore:
            return
        case .stop:
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.stopRecordingFlow()
            }
        case .cancelPendingStart:
            cancelPendingRecordingStart()
        case .start:
            guard
                RecordingStartGuard.canStart(
                    hasPendingStart: recordingStartTask != nil,
                    isRecording: screenRecorder.isRecording,
                    isStarting: screenRecorder.isStarting,
                    isStopping: isStoppingRecording
                )
            else { return }
            lastRecordingOverrides = overrides
            recordingStartTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.recordingStartTask = nil
                    self.rebuildMenu()
                    self.applyStatusItemAppearance()
                }

                // Check permission and available displays before starting.
                guard self.screenRecorder.hasPermission,
                    !self.screenRecorder.availableDisplays.isEmpty
                else {
                    self.showRecordingDialog()
                    return
                }
                // Fall back to the picker when the remembered selection no
                // longer exists (window closed, display unplugged).
                guard await self.screenRecorder.validateSelectionForQuickStart(),
                    !Task.isCancelled
                else {
                    if !Task.isCancelled {
                        self.showRecordingDialog()
                    }
                    return
                }

                self.dismissRecordingDialog()
                await self.startCurrentTarget(overrides: overrides)
            }
            rebuildMenu()
            applyStatusItemAppearance()
        }
    }

    private func cancelPendingRecordingStart() {
        // Mark the countdown cancelled before cancelling the parent task so
        // the HUD always shows its brief cancel feedback instead of vanishing.
        activeCountdown?.cancel()
        recordingStartTask?.cancel()
        hideCameraOverlay()
        hideCaptureBounds()
        screenRecorder.discardCameraPreview()
        rebuildMenu()
        applyStatusItemAppearance()
    }

    /// Surfaces start failures (and degraded starts, e.g. mic didn't come up)
    /// as alerts instead of leaving them buried in the status item menu.
    private func reportStartOutcome() {
        guard let message = screenRecorder.errorMessage else { return }
        let title =
            screenRecorder.isRecording
            ? AppMenuText.recordingWarning
            : AppMenuText.recordingFailed
        showErrorAlert(title: title, message: message)
    }

    private func handleUnexpectedStop() {
        RecordingCue.stop.play()
        rebuildMenu()
        if let message = screenRecorder.errorMessage {
            showErrorAlert(title: AppMenuText.recordingStopped, message: message)
        }
        if AppSettings.shared.showPreviewAfterRecording,
            let url = screenRecorder.lastRecordedURL
        {
            showPreview(for: url)
        }
    }

    private func showHotkeyDisabledAlert(message: String) {
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = AppMenuText.hotkeyError
            alert.informativeText = message
            alert.alertStyle = .warning
            alert.addButton(withTitle: AppMenuText.openShortcutsSettings)
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                showPreferences(pane: .shortcuts)
            }
        }
    }

    func rebuildMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        addPermissionOrRecordingItems(to: menu)
        addRecordingsAccessItems(to: menu)
        addErrorItems(to: menu)
        addStandardItems(to: menu)

        statusMenu = menu
    }

    /// The status item has no permanent menu so left-clicks can act directly
    /// (stop an active, unpaused recording); the menu is attached only while
    /// shown. Paused clicks, right-clicks, and keyboard/VoiceOver activations
    /// always open the menu so Pause/Resume/Discard are always reachable.
    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let isRightClick =
            event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
        let isMouseClick = event?.type == .leftMouseUp || event?.type == .rightMouseUp

        if StatusItemClickLogic.shouldStopRecording(
            isRecording: screenRecorder.isRecording,
            isPaused: screenRecorder.isPaused,
            isRightClick: isRightClick,
            isMouseClick: isMouseClick,
            isStopping: isStoppingRecording
        ) {
            stopRecording()
            return
        }

        rebuildMenu()
        statusItem.menu = statusMenu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func addPermissionOrRecordingItems(to menu: NSMenu) {
        guard screenRecorder.hasPermission else {
            addPermissionItems(to: menu)
            return
        }
        addRecordingItems(to: menu)
    }

    private func addPermissionItems(to menu: NSMenu) {
        if permissionCenter.state(of: .screenRecording) == .needsRelaunch {
            let header = NSMenuItem(title: PermissionText.relaunchHint, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            if AppRelauncher.isAvailable {
                menu.addItem(
                    NSMenuItem(
                        title: PermissionText.relaunchToApply,
                        action: #selector(relaunchFromMenu),
                        keyEquivalent: ""
                    )
                )
            }
            return
        }

        let header = NSMenuItem(title: PermissionText.required, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        menu.addItem(
            NSMenuItem(
                title: PermissionText.grantAccess,
                action: #selector(grantScreenRecordingAccess),
                keyEquivalent: ""
            ))
        if AppRelauncher.isAvailable {
            menu.addItem(
                NSMenuItem(title: PermissionText.relaunch, action: #selector(relaunchFromMenu), keyEquivalent: ""))
        }
    }

    private func addRecordingItems(to menu: NSMenu) {
        switch RecordingMenuState(
            isRecording: screenRecorder.isRecording,
            isPaused: screenRecorder.isPaused,
            isStopping: isStoppingRecording,
            hasPendingStart: recordingStartTask != nil || screenRecorder.isStarting,
            isSelectingRegion: isSelectingRegion
        ) {
        case .idle:
            let startItem = NSMenuItem(
                title: AppMenuText.startRecording, action: #selector(showRecordingDialog), keyEquivalent: "")
            menu.addItem(startItem)
            if AppSettings.shared.hotkey(for: .openRecordingPicker) != nil {
                showShortcut(of: .openRecordingPicker, on: startItem)
            }
            // The toggle shortcut records the remembered target without the
            // picker, so it labels that item. With nothing remembered, the
            // shortcut opens the picker, and labels Start Recording instead.
            guard let quickTitle = quickRecordTitle else {
                if AppSettings.shared.hotkey(for: .openRecordingPicker) == nil {
                    showShortcut(of: .toggleRecording, on: startItem)
                }
                return
            }
            let quickItem = NSMenuItem(title: quickTitle, action: #selector(recordRememberedTarget), keyEquivalent: "")
            showShortcut(of: .toggleRecording, on: quickItem)
            menu.addItem(quickItem)
        case .pending(let kind):
            let statusTitle = kind == .selectingRegion ? AppMenuText.selectingRegion : AppMenuText.startingRecording
            let statusHeader = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
            statusHeader.isEnabled = false
            menu.addItem(statusHeader)

            let cancelTitle = kind == .selectingRegion ? AppMenuText.cancelSelection : AppMenuText.cancelCountdown
            let cancelItem = NSMenuItem(
                title: cancelTitle,
                action: #selector(cancelPendingStartFromMenu),
                keyEquivalent: ""
            )
            showShortcut(of: .toggleRecording, on: cancelItem)
            menu.addItem(cancelItem)
        case .stopping:
            let stoppingItem = NSMenuItem(title: AppMenuText.finishingRecording, action: nil, keyEquivalent: "")
            stoppingItem.isEnabled = false
            menu.addItem(stoppingItem)
        case .recording(let isPaused):
            let recordingItem = NSMenuItem(
                title: isPaused ? AppMenuText.recordingPaused : AppMenuText.recordingInProgress,
                action: nil,
                keyEquivalent: ""
            )
            recordingItem.isEnabled = false
            menu.addItem(recordingItem)
            let pauseItem = NSMenuItem(
                title: isPaused ? AppMenuText.resumeRecording : AppMenuText.pauseRecording,
                action: #selector(togglePause),
                keyEquivalent: ""
            )
            showShortcut(of: .pauseRecording, on: pauseItem)
            menu.addItem(pauseItem)
            let stopItem = NSMenuItem(
                title: AppMenuText.stopRecording, action: #selector(stopRecording), keyEquivalent: "")
            showShortcut(of: .toggleRecording, on: stopItem)
            menu.addItem(stopItem)
            let discardItem = NSMenuItem(
                title: AppMenuText.discardRecording, action: #selector(discardRecordingFromMenu), keyEquivalent: "")
            showShortcut(of: .discardRecording, on: discardItem)
            menu.addItem(discardItem)
        }
    }

    private func showShortcut(of action: HotkeyAction, on item: NSMenuItem) {
        guard !HotkeyManager.shared.failedActions.contains(action),
            let combo = AppSettings.shared.hotkey(for: action),
            let shortcut = MenuShortcut(combo)
        else { return }
        item.keyEquivalent = shortcut.key
        item.keyEquivalentModifierMask = shortcut.modifiers
    }

    @objc private func cancelPendingStartFromMenu() {
        cancelPendingRecordingStart()
    }

    @objc private func recordRememberedTarget() {
        handleToggleRecording()
    }

    private func addRecordingsAccessItems(to menu: NSMenu) {
        menu.addItem(NSMenuItem.separator())
        menu.addItem(
            NSMenuItem(
                title: AppMenuText.openRecordingsFolder, action: #selector(openRecordingsFolder), keyEquivalent: ""))

        let fileManager = FileManager.default
        let storedPaths = AppSettings.shared.recentRecordingPaths
        let existingPaths = storedPaths.filter { fileManager.fileExists(atPath: $0) }
        if existingPaths.count != storedPaths.count {
            AppSettings.shared.recentRecordingPaths = existingPaths
        }
        let recents = existingPaths.map { URL(fileURLWithPath: $0) }
        guard !recents.isEmpty else { return }

        let submenu = NSMenu()
        for url in recents {
            let fullPath = url.path(percentEncoded: false)
            let item = NSMenuItem(
                title: url.lastPathComponent, action: #selector(openRecentRecording(_:)), keyEquivalent: "")
            item.representedObject = url
            item.target = self
            item.toolTip = fullPath
            submenu.addItem(item)

            let revealItem = NSMenuItem(
                title: "\(AppMenuText.revealInFinder): \(url.lastPathComponent)",
                action: #selector(revealRecentRecording(_:)),
                keyEquivalent: ""
            )
            revealItem.keyEquivalentModifierMask = [.option]
            revealItem.isAlternate = true
            revealItem.representedObject = url
            revealItem.target = self
            revealItem.toolTip = fullPath
            submenu.addItem(revealItem)
        }
        submenu.addItem(.separator())
        let clearItem = NSMenuItem(
            title: AppMenuText.clearRecent,
            action: #selector(clearRecentRecordings),
            keyEquivalent: ""
        )
        clearItem.target = self
        submenu.addItem(clearItem)

        let parent = NSMenuItem(title: AppMenuText.recentRecordings, action: nil, keyEquivalent: "")
        menu.addItem(parent)
        menu.setSubmenu(submenu, for: parent)
    }

    @objc private func revealRecentRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            AppSettings.shared.forgetRecentRecording(url)
            rebuildMenu()
            showErrorAlert(
                title: AppMenuText.couldNotRevealRecording,
                message: "Could not reveal \(path). The file may have been moved or deleted."
            )
            return
        }
        if !NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "") {
            showErrorAlert(
                title: AppMenuText.couldNotRevealRecording,
                message: "Finder could not reveal the recording at \(path)."
            )
        }
    }

    @objc private func clearRecentRecordings() {
        AppSettings.shared.recentRecordingPaths = []
        rebuildMenu()
    }

    @objc private func openRecordingsFolder() {
        let url = AppSettings.shared.outputDirectory
        // The default folder only exists once something has been recorded.
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            showErrorAlert(
                title: AppMenuText.couldNotOpenRecordingsFolder,
                message: "Reel could not create \(url.path(percentEncoded: false)): \(error.localizedDescription)"
            )
            return
        }
        if !NSWorkspace.shared.open(url) {
            showErrorAlert(
                title: AppMenuText.couldNotOpenRecordingsFolder,
                message: "Finder could not open \(url.path(percentEncoded: false))."
            )
        }
    }

    /// Opens the recording in Reel's own preview, where its saved edits
    /// come back, rather than in the default video app.
    @objc private func openRecentRecording(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
            showErrorAlert(
                title: AppMenuText.couldNotOpenRecording,
                message: "Could not open \(url.path(percentEncoded: false)). The file may have been moved or deleted."
            )
            return
        }
        if let open = previewWindows.first(where: { $0.representedURL == url }) {
            presentWindow(open)
            return
        }
        showPreview(for: url)
    }

    private func addErrorItems(to menu: NSMenu) {
        let failedHotkeys = HotkeyAction.allCases.filter { HotkeyManager.shared.failedActions.contains($0) }
        if !failedHotkeys.isEmpty {
            menu.addItem(NSMenuItem.separator())
            let names = failedHotkeys.map(\.displayName).joined(separator: ", ")
            let conflictItem = NSMenuItem(
                title: MenuTextFormat.truncated("Shortcut conflict: \(names) — Fix in Settings...", maxLength: 64),
                action: #selector(openShortcutsSettings),
                keyEquivalent: ""
            )
            conflictItem.toolTip = "Global shortcut conflict for \(names). Click to open Shortcuts Settings."
            conflictItem.image = NSImage(
                systemSymbolName: "exclamationmark.triangle.fill",
                accessibilityDescription: "Shortcut conflict"
            )
            menu.addItem(conflictItem)
        }

        // Without permission the header already says what is wrong; the raw
        // ScreenCaptureKit error beneath it would add nothing.
        if screenRecorder.hasPermission, let error = screenRecorder.errorMessage {
            menu.addItem(NSMenuItem.separator())
            let errorItem = NSMenuItem(
                title: MenuTextFormat.truncated(error, maxLength: 64),
                action: nil,
                keyEquivalent: ""
            )
            errorItem.toolTip = error
            errorItem.isEnabled = false
            menu.addItem(errorItem)
            menu.addItem(
                NSMenuItem(
                    title: AppMenuText.dismissError,
                    action: #selector(dismissRecorderError),
                    keyEquivalent: ""
                )
            )
        }
        if let launchError = AppSettings.shared.launchAtLoginError {
            menu.addItem(NSMenuItem.separator())
            let launchErrorItem = NSMenuItem(
                title: MenuTextFormat.truncated(launchError, maxLength: 64),
                action: nil,
                keyEquivalent: ""
            )
            launchErrorItem.toolTip = launchError
            launchErrorItem.isEnabled = false
            menu.addItem(launchErrorItem)
            menu.addItem(
                NSMenuItem(
                    title: AppMenuText.dismissError,
                    action: #selector(dismissLaunchAtLoginError),
                    keyEquivalent: ""
                )
            )
        }
    }

    @objc private func dismissRecorderError() {
        screenRecorder.errorMessage = nil
        rebuildMenu()
    }

    @objc private func dismissLaunchAtLoginError() {
        AppSettings.shared.launchAtLoginError = nil
        rebuildMenu()
    }

    private func addStandardItems(to menu: NSMenu) {
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: AppMenuText.aboutReel, action: #selector(showAbout), keyEquivalent: ""))
        if updaterController != nil {
            menu.addItem(
                NSMenuItem(title: AppMenuText.checkForUpdates, action: #selector(checkForUpdates), keyEquivalent: ""))
        }
        menu.addItem(NSMenuItem(title: AppMenuText.settings, action: #selector(openPreferences), keyEquivalent: ","))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(
            NSMenuItem(title: AppMenuText.quitReel, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func makeWindow<Content: View>(
        title: String,
        styleMask: NSWindow.StyleMask,
        rootView: Content
    ) -> NSWindow {
        makeWindow(title: title, styleMask: styleMask, contentViewController: NSHostingController(rootView: rootView))
    }

    private func makeWindow(
        title: String,
        styleMask: NSWindow.StyleMask,
        contentViewController: NSViewController
    ) -> NSWindow {
        configure(NSWindow(contentViewController: contentViewController), title: title, styleMask: styleMask)
    }

    private func configure<Window: NSWindow>(_ window: Window, title: String, styleMask: NSWindow.StyleMask) -> Window {
        window.title = title
        window.styleMask = styleMask
        // A SwiftUI window has no size until it is shown, so centering it
        // first would put its top-left corner at the middle of the screen.
        if let content = window.contentViewController?.view {
            content.layoutSubtreeIfNeeded()
            window.setContentSize(content.fittingSize)
        }
        window.center()
        window.isReleasedWhenClosed = false
        window.delegate = self
        return window
    }

    /// Reel's own windows. While any is open, Reel shows in the Dock and
    /// Command-Tab like any app, so a window behind others can be found.
    private var openWindows: [NSWindow] {
        [settingsWindow, recordingDialogWindow, aboutWindow, welcomeWindow].compactMap { $0 } + previewWindows
    }

    /// Dragging a preview's title bar icon hands out what Copy and Share do:
    /// the recording until it is edited, then the rendered edits.
    func window(
        _ window: NSWindow,
        shouldDragDocumentWith event: NSEvent,
        from dragImageLocation: NSPoint,
        with pasteboard: NSPasteboard
    ) -> Bool {
        guard let preview = window as? PreviewWindow else { return true }
        if let file = preview.shareSource.readyFile() {
            pasteboard.clearContents()
            pasteboard.writeObjects([file as NSURL])
            return true
        }
        preview.beginPromisedFileDrag(with: event)
        return false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let previewWindow = sender as? PreviewWindow,
            previewWindow.hasInFlightExport
        else {
            return true
        }
        let shouldClose = confirmCancelExportHandler?() ?? confirmCancelInFlightExport()
        if shouldClose {
            NotificationCenter.default.post(name: .reelPreviewCancelExportRequested, object: previewWindow)
        }
        return shouldClose
    }

    private func confirmCancelInFlightExport() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = AppMenuText.cancelExportTitle
        alert.informativeText = AppMenuText.cancelExportMessage
        alert.alertStyle = .warning
        alert.addButton(withTitle: AppMenuText.keepExporting)
        alert.addButton(withTitle: AppMenuText.closeAndCancelExport)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }

        if let previewWindow = window as? PreviewWindow {
            previewWindow.undoCommands.reset()
            previewWindow.shareSource.reset()
            previewWindow.isPreviewExporting = false
            previewWindow.isExportingProvider = nil
        }

        if window === settingsWindow {
            settingsWindow = nil
        } else if window === recordingDialogWindow {
            recordingDialogWindow = nil
        } else if previewWindows.contains(where: { $0 === window }) {
            previewWindows.removeAll { $0 === window }
        } else if window === aboutWindow {
            aboutWindow = nil
        } else if window === welcomeWindow {
            welcomeWindow = nil
            permissionCenter.stopMonitoring()
            AppSettings.shared.hasShownWelcome = true
        }

        if openWindows.isEmpty {
            NSApp?.setActivationPolicy(.accessory)
        }
    }

    private func presentWindow(_ window: NSWindow?, activate: Bool = true) {
        guard let window else { return }

        NSApp.setActivationPolicy(.regular)
        guard activate else {
            window.orderFrontRegardless()
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
        window.makeMain()

        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window,
                WindowPresentationLogic.shouldReassert(
                    isTracked: self.openWindows.contains(where: { $0 === window }),
                    isVisible: window.isVisible
                )
            else { return }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.makeMain()
        }
    }

    @objc private func showAbout() {
        if aboutWindow == nil {
            aboutWindow = makeWindow(
                title: AppMenuText.aboutReel,
                styleMask: [.titled, .closable],
                rootView: AboutView()
            )
        }

        presentWindow(aboutWindow)
    }

    @objc private func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        updaterController?.checkForUpdates(nil)
    }

    @objc private func relaunchFromMenu() {
        Task { @MainActor in
            do {
                try await AppRelauncher.relaunch()
            } catch {
                showErrorAlert(title: PermissionText.relaunchFailedTitle, message: error.localizedDescription)
            }
        }
    }

    private func showErrorAlert(
        title: String,
        message: String,
        action: ErrorAlertAction? = nil
    ) {
        let resolvedAction = action ?? ErrorAlertAction.inferred(from: message)
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        if let resolvedAction {
            alert.addButton(withTitle: resolvedAction.buttonTitle)
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                performErrorAlertAction(resolvedAction)
            }
        } else {
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    private func performErrorAlertAction(_ action: ErrorAlertAction) {
        switch action {
        case .openSystemSettings(let permission):
            if let url = permission.settingsURL {
                NSWorkspace.shared.open(url)
            }
        case .chooseOutputFolder:
            chooseOutputFolderFromAlert()
        case .openShortcutsSettings:
            showPreferences(pane: .shortcuts)
        }
    }

    private func chooseOutputFolderFromAlert() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = AppSettings.shared.outputDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        AppSettings.shared.outputDirectory = url
        screenRecorder.errorMessage = nil
        rebuildMenu()
    }

    @objc private func stopRecording() {
        Task { @MainActor in
            await stopRecordingFlow()
        }
    }

    @objc private func togglePause() {
        screenRecorder.togglePause()
    }

    /// Freezes the elapsed readout while paused, so it reflects what is in
    /// the file.
    private func updatePauseState(_ isPaused: Bool) {
        if isPaused {
            pausedAt = Date()
            if screenRecorder.isRecording {
                RecordingCue.pause.play()
            }
        } else if let pausedAt {
            pausedTotal += Date().timeIntervalSince(pausedAt)
            self.pausedAt = nil
            if screenRecorder.isRecording {
                RecordingCue.resume.play()
            }
        }

        cameraOverlayController?.setPaused(isPaused)
        captureBoundsIndicator?.setPaused(isPaused)
        applyStatusItemAppearance()
        updateElapsedTitle()
        rebuildMenu()
    }

    @objc private func discardRecordingFromMenu() {
        discardRecording(fromShortcut: false)
    }

    /// Ends the take and deletes it. Menu discards and longer takes (>10s)
    /// confirm before trashing; short takes discarded via shortcut skip the
    /// modal and show a brief confirmation HUD.
    private func discardRecording(fromShortcut: Bool) {
        guard screenRecorder.isRecording, !isStoppingRecording else { return }
        let needsConfirmation = DiscardConfirmationLogic.requiresConfirmation(
            fromShortcut: fromShortcut,
            elapsedSeconds: currentRecordingElapsedSeconds()
        )
        guard !needsConfirmation || confirmDiscard() else { return }

        Task { @MainActor in
            guard !isStoppingRecording else { return }
            activeStopCount += 1
            rebuildMenu()
            defer {
                activeStopCount -= 1
                rebuildMenu()
            }
            hideCameraOverlay()
            hideCaptureBounds()
            guard await screenRecorder.discardRecording() else { return }
            RecordingCue.discard.play()
            showDiscardToast()
            if let message = screenRecorder.errorMessage {
                showErrorAlert(title: AppMenuText.recordingWarning, message: message)
            }
        }
    }

    private func showDiscardToast() {
        showStatusToast(AppMenuText.recordingDiscarded)
    }

    private func showStatusToast(_ message: String, duration: Duration = .milliseconds(1600)) {
        let hud = discardToastHUD ?? StatusToastHUD()
        discardToastHUD = hud
        hud.show(message: message, duration: duration)
    }

    private func confirmDiscard() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = AppMenuText.discardConfirmationTitle
        alert.informativeText = AppMenuText.discardConfirmationMessage
        alert.alertStyle = .warning
        alert.addButton(withTitle: AppMenuText.discard)
        alert.addButton(withTitle: AppMenuText.cancel)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func stopRecordingFlow() async {
        guard !isStoppingRecording else { return }
        activeStopCount += 1
        rebuildMenu()
        defer {
            activeStopCount -= 1
            rebuildMenu()
        }
        hideCameraOverlay()
        guard await screenRecorder.stopRecording() else { return }
        RecordingCue.stop.play()
        if AppSettings.shared.showPreviewAfterRecording,
            let url = screenRecorder.lastRecordedURL
        {
            showPreview(for: url)
        }
        if let message = screenRecorder.errorMessage {
            showErrorAlert(title: AppMenuText.recordingWarning, message: message)
        }
    }

    /// Runs the "Ask each time" save panel on the recorder's behalf.
    private func promptForSaveDestination(_ request: SaveDestinationRequest) async -> URL? {
        activeStopCount += 1
        rebuildMenu()
        defer {
            activeStopCount -= 1
            rebuildMenu()
        }

        // As a menu bar (accessory) app there is usually no key window when a
        // recording stops; without activation the save panel can open behind
        // the frontmost app. Present standalone so it never attaches as a sheet
        // to an unrelated small window like About Reel.
        NSApp.activate(ignoringOtherApps: true)

        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = request.suggestedName
        panel.directoryURL = request.directory

        let response = await panel.begin()
        guard response == .OK else { return nil }
        return panel.url
    }

    private func showPreview(for url: URL) {
        // Each preview's buttons act on their own window, never on whichever
        // preview opened last.
        weak var window: PreviewWindow?
        let undoCommands = PreviewUndoCommands()
        let shareSource = PreviewShareSource()
        let takeOverrides = lastRecordingOverrides
        let targetName: String? = quickRecordTitle.map { title in
            if title.hasPrefix(QuickRecordTitle.prefix) {
                return String(title.dropFirst(QuickRecordTitle.prefix.count))
            }
            return title
        }
        let trashRecording: () -> Bool = { [weak self] in
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            } catch {
                let alert = NSAlert()
                alert.messageText = AppMenuText.couldNotDeleteRecording
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
                return false
            }
            AppSettings.shared.forgetRecentRecording(url)
            if self?.screenRecorder.lastRecordedURL == url {
                self?.screenRecorder.lastRecordedURL = nil
            }
            self?.rebuildMenu()
            return true
        }
        let previewView = PostRecordingView(
            videoURL: url,
            undoCommands: undoCommands,
            shareSource: shareSource,
            onDismiss: { [weak self] in
                self?.closePreview(window)
            },
            onRevealInFinder: {
                let revealed = NSWorkspace.shared.selectFile(
                    url.path(percentEncoded: false), inFileViewerRootedAtPath: "")
                if !revealed {
                    let alert = NSAlert()
                    alert.messageText = AppMenuText.couldNotRevealRecording
                    alert.informativeText =
                        "Finder could not reveal the recording at \(url.path(percentEncoded: false))."
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            },
            onRecordAgain: { [weak self] in
                self?.closePreview(window) {
                    self?.handleToggleRecording(overrides: takeOverrides)
                }
            },
            onChangeTarget: { [weak self] in
                self?.closePreview(window) {
                    self?.showRecordingDialog()
                }
            },
            onDelete: {
                guard trashRecording() else { return }
                window?.close()
            },
            targetName: targetName,
            onDiscardAndRecordAgain: { [weak self] in
                guard trashRecording() else { return }
                self?.closePreview(window) {
                    self?.handleToggleRecording(overrides: takeOverrides)
                }
            },
            onExportingStateChanged: { exporting in
                window?.isPreviewExporting = exporting
            }
        )

        let hostingController = NSHostingController(rootView: previewView)
        // Lets the preview's SwiftUI toolbar become the window's toolbar.
        hostingController.sceneBridgingOptions = [.toolbars]
        // Named after the recording, with its file icon in the title bar to
        // drag, or Command-click for its folder, as in any document window.
        let previewWindow = configure(
            PreviewWindow(contentViewController: hostingController),
            title: FileManager.default.displayName(atPath: url.path(percentEncoded: false)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable]
        )
        previewWindow.representedURL = url
        previewWindow.toolbarStyle = .unified
        previewWindow.undoCommands = undoCommands
        previewWindow.shareSource = shareSource
        if let previous = previewWindows.last, let visibleFrame = previous.screen?.visibleFrame {
            previewWindow.setFrame(
                PreviewPlacement.cascadedFrame(previewWindow.frame, after: previous.frame, within: visibleFrame),
                display: false
            )
        }
        window = previewWindow
        previewWindows.append(previewWindow)
        presentWindow(previewWindow)
    }

    /// Closes a preview, then runs `then`. Edits are already saved with the
    /// recording.
    private func closePreview(_ window: NSWindow?, then: @escaping @MainActor () -> Void = {}) {
        guard let window else { return }
        window.close()
        then()
    }

    private func dismissRecordingDialog() {
        guard let window = recordingDialogWindow else { return }
        recordingDialogWindow = nil
        window.close()
    }

    @objc private func showRecordingDialog() {
        if let recordingDialogWindow {
            presentWindow(recordingDialogWindow)
            return
        }
        guard !isPresentingRecordingDialog else { return }
        isPresentingRecordingDialog = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isPresentingRecordingDialog = false }
            if !self.screenRecorder.isRecording {
                self.screenRecorder.errorMessage = nil
                self.rebuildMenu()
            }
            await self.screenRecorder.refreshWindows()
            guard
                RecordingStartGuard.canStart(
                    hasPendingStart: self.recordingStartTask != nil,
                    isRecording: self.screenRecorder.isRecording,
                    isStarting: self.screenRecorder.isStarting,
                    isStopping: self.isStoppingRecording
                )
            else { return }

            let dialogView = RecordingDialog(
                availableDisplays: self.screenRecorder.availableDisplays,
                availableWindows: self.screenRecorder.availableWindows,
                excludedApplications: self.screenRecorder.captureExcludedApplications,
                initialSelection: self.currentRecordingSelection,
                lastRegionOutputSize: self.screenRecorder.selectedRegionOutputSize,
                initialOverrides: RecordingOverrides(
                    recordAudio: AppSettings.shared.recordAudio,
                    recordCamera: AppSettings.shared.recordCamera
                ),
                onStart: { [weak self] selection, overrides in
                    guard let self else { return }
                    self.dismissRecordingDialog()
                    self.startRecording(selection: selection, overrides: overrides)
                },
                onCancel: { [weak self] in
                    self?.dismissRecordingDialog()
                },
                onGrantAccess: { [weak self] in
                    self?.dismissRecordingDialog()
                    self?.grantScreenRecordingAccess()
                },
                onRefresh: { [weak self] in
                    guard let self else { return ([], [], []) }
                    await self.screenRecorder.refreshWindows()
                    return (
                        self.screenRecorder.availableDisplays,
                        self.screenRecorder.availableWindows,
                        self.screenRecorder.captureExcludedApplications
                    )
                },
                lastRegion: self.screenRecorder.selectedRegion
            )

            self.recordingDialogWindow = self.makeWindow(
                title: AppMenuText.newRecordingTitle,
                styleMask: [.titled, .closable],
                rootView: dialogView
            )
            self.presentWindow(self.recordingDialogWindow)
        }
    }

    private var quickRecordTitle: String? {
        let validWindowLabel: String? = screenRecorder.selectedWindow.flatMap { window in
            guard quartzWindowBounds(windowID: window.windowID) != nil else { return nil }
            return RecordingDialogLogic.windowTitle(
                appName: window.owningApplication?.applicationName,
                windowTitle: window.title
            )
        }
        return QuickRecordTitle.text(
            mode: screenRecorder.recordingMode,
            displayLabel: selectedDisplayLabel,
            windowLabel: validWindowLabel,
            regionOutputSize: screenRecorder.selectedRegionOutputSize
        )
    }

    private var selectedDisplayLabel: String? {
        let displayIDs = screenRecorder.availableDisplays.map(\.displayID)
        guard let displayID = screenRecorder.selectedDisplayID,
            let index = displayIDs.firstIndex(of: displayID)
        else {
            return nil
        }
        return RecordingDialogLogic.quickRecordTargetLabel(
            titles: RecordingDialogLogic.displayTitles(names: RecordingDialogLogic.screenNames(for: displayIDs)),
            index: index
        )
    }

    /// The recorder's current target expressed as a picker selection, so
    /// reopening the picker starts on whatever was recorded last instead of
    /// forcing a fresh choice every time.
    private var currentRecordingSelection: RecordingSelection? {
        switch screenRecorder.recordingMode {
        case .display:
            return screenRecorder.selectedDisplayID.map { .display($0) }
        case .window:
            return screenRecorder.selectedWindow.map { .window($0) }
        case .region:
            return screenRecorder.selectedRegionOutputSize == nil ? .region : .lastRegion
        }
    }

    private func startRecording(
        selection: RecordingSelection,
        overrides: RecordingOverrides
    ) {
        guard
            RecordingStartGuard.canStart(
                hasPendingStart: recordingStartTask != nil,
                isRecording: screenRecorder.isRecording,
                isStarting: screenRecorder.isStarting,
                isStopping: isStoppingRecording
            )
        else { return }
        lastRecordingOverrides = overrides
        recordingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isSelectingRegion = false
                self.recordingStartTask = nil
                self.rebuildMenu()
                self.applyStatusItemAppearance()
            }
            guard !self.screenRecorder.isRecording, !self.screenRecorder.isStarting, !self.isStoppingRecording else {
                return
            }

            switch selection {
            case .display(let displayID):
                self.screenRecorder.selectedDisplayID = displayID
                self.screenRecorder.recordingMode = .display
            case .window(let window):
                self.screenRecorder.selectedWindow = window
                self.screenRecorder.recordingMode = .window
            case .region:
                self.isSelectingRegion = true
                self.rebuildMenu()
                self.applyStatusItemAppearance()
                let region = await RegionSelector().select()
                self.isSelectingRegion = false
                guard let region else {
                    if !Task.isCancelled {
                        self.recordingStartTask = nil
                        self.rebuildMenu()
                        self.applyStatusItemAppearance()
                        self.showRecordingDialog()
                    }
                    return
                }
                guard !Task.isCancelled,
                    !self.screenRecorder.isRecording,
                    !self.screenRecorder.isStarting,
                    !self.isStoppingRecording
                else { return }
                self.screenRecorder.selectedRegion = region
                self.screenRecorder.recordingMode = .region
            case .lastRegion:
                guard self.screenRecorder.selectedRegion != nil else { return }
                self.screenRecorder.recordingMode = .region
            }

            self.rebuildMenu()
            self.applyStatusItemAppearance()
            await self.startCurrentTarget(overrides: overrides)
        }
        rebuildMenu()
        applyStatusItemAppearance()
    }

    private func startCurrentTarget(overrides: RecordingOverrides) async {
        guard !Task.isCancelled,
            !screenRecorder.isRecording,
            !screenRecorder.isStarting,
            !isStoppingRecording,
            await runCountdown(overrides: overrides),
            !Task.isCancelled
        else {
            return
        }

        guard await screenRecorder.startRecording(overrides: overrides) else {
            hideCameraOverlay()
            hideCaptureBounds()
            if !Task.isCancelled {
                reportStartOutcome()
            }
            rebuildMenu()
            return
        }

        guard !Task.isCancelled else {
            hideCameraOverlay()
            hideCaptureBounds()
            await screenRecorder.discardRecording()
            rebuildMenu()
            return
        }

        RecordingCue.start.play()
        recordingDidStart()
    }

    /// Runs the pre-recording countdown (if enabled) and returns true when
    /// recording should start.
    private func runCountdown(overrides: RecordingOverrides) async -> Bool {
        guard !isCountdownActive, !Task.isCancelled else { return false }
        isCountdownActive = true
        defer {
            activeCountdown = nil
            isCountdownActive = false
        }

        showCaptureBoundsForCountdownIfNeeded()
        if await screenRecorder.prepareCameraPreview(overrides: overrides) {
            showCameraOverlayForCountdown()
        }
        guard !Task.isCancelled else {
            hideCameraOverlay()
            hideCaptureBounds()
            screenRecorder.discardCameraPreview()
            return false
        }

        let countdown = CountdownOverlay()
        activeCountdown = countdown
        let shouldStart = await countdown.show(
            targetFrame: screenRecorder.countdownTargetFrame,
            duration: AppSettings.shared.countdownDuration,
            onStartNow: {
                logger.info("Countdown skipped via Start Now")
            }
        )

        guard shouldStart, !Task.isCancelled else {
            hideCameraOverlay()
            hideCaptureBounds()
            screenRecorder.discardCameraPreview()
            return false
        }

        return true
    }

    /// Brings up everything that accompanies a running recording.
    private func recordingDidStart() {
        guard screenRecorder.isRecording else { return }
        showCameraOverlayIfNeeded()
        showCaptureBoundsIfNeeded()
        startWindowTrackingIfNeeded()
        rebuildMenu()
        reportStartOutcome()
    }

    /// Shows the draggable camera overlay if camera recording is enabled.
    private func showCameraOverlayIfNeeded() {
        guard let options = screenRecorder.activeRecordingOptions, options.recordCamera else { return }
        presentCameraOverlay(
            position: options.cameraPosition,
            sizeFraction: options.cameraSizeFraction,
            shape: options.cameraShape
        )
    }

    /// Brings the camera bubble up during the countdown so the user frames
    /// themselves before the take rather than on camera. The overlay carries
    /// straight over into the recording.
    private func showCameraOverlayForCountdown() {
        let settings = AppSettings.shared
        presentCameraOverlay(
            position: settings.cameraPosition,
            sizeFraction: settings.cameraSizeFraction,
            shape: settings.cameraShape
        )
    }

    private func presentCameraOverlay(
        position: AppSettings.CameraOverlayPosition,
        sizeFraction: CGFloat,
        shape: AppSettings.CameraOverlayShape
    ) {
        // Already framed during the countdown: keep the overlay the user
        // positioned rather than replacing it.
        guard cameraOverlayController == nil,
            let session = screenRecorder.activeCameraCaptureSession,
            let bounds = screenRecorder.recordingBounds
        else {
            return
        }

        cameraOverlayController = CameraOverlayController()
        cameraOverlayController?.show(
            session: session,
            bounds: bounds,
            initialPosition: position,
            sizeFraction: sizeFraction,
            shape: shape,
            onPositionChanged: { [weak self] x, y in
                self?.screenRecorder.updateCameraOverlayPosition(x: x, y: y)
            },
            onSizeChanged: { [weak self] fraction in
                self?.screenRecorder.updateCameraOverlaySize(fraction: fraction)
            },
            onSizeChangeEnded: { fraction in
                AppSettings.shared.cameraSizeFraction = fraction
            },
            initialNormalizedPosition: AppSettings.shared.cameraOverlayNormalizedOrigin,
            onPositionChangeEnded: { origin in
                AppSettings.shared.cameraOverlayNormalizedOrigin = origin
            },
            onShapeChanged: { [weak self] newShape in
                AppSettings.shared.cameraShape = newShape
                self?.screenRecorder.updateCameraOverlayShape(newShape)
            },
            onHideRequested: { [weak self] in
                self?.screenRecorder.hideCameraOverlayForTake()
                self?.hideCameraOverlay()
            }
        )
    }

    /// Hides the camera overlay window.
    private func hideCameraOverlay() {
        stopWindowTracking()
        cameraOverlayController?.hide()
        cameraOverlayController = nil
    }

    /// Window recordings follow the window wherever it goes, but the camera
    /// overlay's drag bounds and the capture bounds border were both placed at
    /// start. Poll the recorded window's frame and move them along with it.
    private func startWindowTrackingIfNeeded() {
        guard screenRecorder.isRecording,
            screenRecorder.recordingMode == .window,
            let windowID = screenRecorder.selectedWindow?.windowID
        else {
            return
        }

        let timer = Timer(timeInterval: WindowTracking.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncOverlayToRecordedWindow(windowID: windowID)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        windowTrackingTimer = timer
    }

    private func stopWindowTracking() {
        windowTrackingTimer?.invalidate()
        windowTrackingTimer = nil
    }

    private func syncOverlayToRecordedWindow(windowID: CGWindowID) {
        guard let quartzBounds = quartzWindowBounds(windowID: windowID) else { return }

        captureBoundsIndicator?.update(globalQuartzFrame: quartzBounds)

        if let controller = cameraOverlayController,
            let cocoaBounds = cocoaRect(fromQuartz: quartzBounds)
        {
            controller.updateBounds(cocoaBounds)
        }
    }

    /// Shows the capture outline during countdown for window and region
    /// recordings (including Last Area) so the user can see what will be
    /// captured before the take begins.
    private func showCaptureBoundsForCountdownIfNeeded() {
        guard captureBoundsIndicator == nil,
            screenRecorder.recordingMode != .display,
            let frame = screenRecorder.countdownTargetFrame
        else {
            return
        }

        captureBoundsIndicator = CaptureBoundsIndicator()
        captureBoundsIndicator?.show(globalQuartzFrame: frame)
    }

    /// Outlines what is being captured so the user can see exactly what lands
    /// in the file. Full-display recordings are left alone: a border around
    /// the whole screen is noise rather than information.
    private func showCaptureBoundsIfNeeded() {
        guard screenRecorder.isRecording,
            screenRecorder.recordingMode != .display,
            let frame = screenRecorder.countdownTargetFrame
        else {
            return
        }

        if let existing = captureBoundsIndicator {
            existing.update(globalQuartzFrame: frame)
        } else {
            captureBoundsIndicator = CaptureBoundsIndicator()
            captureBoundsIndicator?.show(globalQuartzFrame: frame)
        }
    }

    private func hideCaptureBounds() {
        captureBoundsIndicator?.hide()
        captureBoundsIndicator = nil
    }

    @objc private func openPreferences() {
        showPreferences(pane: nil)
    }

    @objc private func openShortcutsSettings() {
        showPreferences(pane: .shortcuts)
    }

    private func showPreferences(pane: SettingsPane?) {
        if settingsWindow == nil {
            settingsWindow = makeWindow(
                title: AppMenuText.settingsWindowTitle,
                styleMask: [.titled, .closable, .miniaturizable],
                contentViewController: SettingsPane.makeTabViewController(
                    isRecording: screenRecorder.isRecording,
                    failedHotkeyActions: HotkeyManager.shared.failedActions
                )
            )
        }
        if let pane,
            let tabController = settingsWindow?.contentViewController as? NSTabViewController,
            let index = SettingsPane.allCases.firstIndex(of: pane)
        {
            tabController.selectedTabViewItemIndex = index
        }

        presentWindow(settingsWindow)
    }

    private func updateIcon(isRecording: Bool) {
        if !isRecording {
            hideCameraOverlay()
            hideCaptureBounds()
        }

        applyStatusItemAppearance()

        if isRecording {
            startRecordingTimer()
        } else {
            stopRecordingTimer()
        }
        rebuildMenu()
    }

    private func applyStatusItemAppearance() {
        guard let button = statusItem.button else { return }
        let state = StatusItemState(
            isRecording: screenRecorder.isRecording,
            isPaused: screenRecorder.isPaused,
            isStarting: recordingStartTask != nil || screenRecorder.isStarting
        )
        var image = NSImage(
            systemSymbolName: state.symbolName,
            accessibilityDescription: state.accessibilityDescription
        )
        // The menu bar draws template images in its own color and ignores
        // contentTintColor, so a colored state needs a non-template image.
        if let tint = state.tint, let colored = image?.withSymbolConfiguration(.init(paletteColors: [.white, tint])) {
            colored.isTemplate = false
            image = colored
        }
        button.image = image
        button.setAccessibilityLabel(state.accessibilityDescription)
        switch state {
        case .idle:
            let activeToggleShortcut =
                HotkeyManager.shared.failedActions.contains(.toggleRecording)
                ? nil
                : AppSettings.shared.recordingHotkey
            button.toolTip =
                quickRecordTitle.map { title in
                    activeToggleShortcut.map { "Reel — \(title) (\($0.displayString))" }
                        ?? "Reel — \(title)"
                } ?? "Reel"
        case .starting:
            button.toolTip = AppMenuText.startingToolTip
        case .recording:
            button.toolTip = AppMenuText.recordingToolTip
        case .paused:
            button.toolTip = AppMenuText.pausedToolTip
        }
    }

    /// Shows elapsed time next to the status icon while recording, so the
    /// user can see at a glance that the recording is actually rolling.
    private func startRecordingTimer() {
        guard recordingTimer == nil else { return }
        recordingStartedAt = Date()
        pausedTotal = 0
        pausedAt = nil
        updateElapsedTitle()

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.updateElapsedTitle()
            }
        }
        // .common keeps the title updating while the status menu is open.
        RunLoop.main.add(timer, forMode: .common)
        recordingTimer = timer
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingStartedAt = nil
        pausedTotal = 0
        pausedAt = nil
        statusItem.button?.title = ""
    }

    private func currentRecordingElapsedSeconds() -> TimeInterval {
        guard let start = recordingStartedAt else { return 0 }
        let pausedSoFar = pausedTotal + (pausedAt.map { Date().timeIntervalSince($0) } ?? 0)
        return max(0, Date().timeIntervalSince(start) - pausedSoFar)
    }

    private func updateElapsedTitle() {
        guard recordingStartedAt != nil, let button = statusItem.button else { return }
        let elapsed = Int(currentRecordingElapsedSeconds())
        button.attributedTitle = NSAttributedString(
            string: " " + RecordingElapsedFormat.string(seconds: elapsed),
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)]
        )
    }
}
