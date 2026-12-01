@preconcurrency import AVFoundation
import CoreImage
import ScreenCaptureKit
import SwiftUI
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel", category: "ScreenRecorder")

enum RecordingMode {
    case display
    case window
    case region
}

private enum RecordingConstants {
    /// Minimum dimensions for windows to appear in the picker (filters tiny/hidden windows)
    static let minimumWindowSize: CGFloat = 100
}

enum RecordingFinalizationLogic {
    static func destination(tempURL: URL, requestedURL: URL?) -> URL {
        requestedURL ?? tempURL
    }

    static func shouldRevealInFinder(openFinderAfterRecording: Bool, showPreviewAfterRecording: Bool) -> Bool {
        openFinderAfterRecording && !showPreviewAfterRecording
    }

    static func finderRevealFailureMessage(for url: URL) -> String {
        "Recording saved, but Finder could not reveal it: \(url.path(percentEncoded: false))"
    }

    static func retainedRecordingMessage(for url: URL, saveError: Error) -> String {
        "Could not save to the chosen location. The recording was kept at \(url.path(percentEncoded: false)): \(saveError.localizedDescription)"
    }
}

enum RecordingSourceError: LocalizedError, Equatable {
    case cannotConnectInput(String)
    case cannotConnectOutput(String)
    case cannotAddAudioTrack
    case failedToStart([String])

    var errorDescription: String? {
        switch self {
        case .cannotConnectInput(let source):
            return "Could not connect the selected \(source)."
        case .cannotConnectOutput(let source):
            return "Could not connect the \(source) output."
        case .cannotAddAudioTrack:
            return "Could not add an audio track to the recording."
        case .failedToStart(let sources):
            let names = sources.joined(separator: " and ")
            return "\(names.prefix(1).uppercased())\(names.dropFirst()) failed to start."
        }
    }
}

/// Translates raw ScreenCaptureKit errors (`SCStreamErrorDomain`) into
/// clear, user-facing descriptions.
enum ScreenCaptureErrorTranslator {
    static func userMessage(for error: Error) -> String {
        let nsError = error as NSError
        guard nsError.domain == SCStreamErrorDomain,
            let code = SCStreamError.Code(rawValue: nsError.code)
        else {
            return error.localizedDescription
        }

        switch code {
        case .userDeclined:
            return
                "Screen recording permission was denied. Enable Reel in System Settings → Privacy & Security → Screen & System Audio Recording."
        case .userStopped:
            return "Recording was stopped by macOS."
        case .noDisplayList, .noWindowList, .noCaptureSource:
            return "The selected display or window is no longer available."
        case .failedToStart:
            return "macOS could not start screen capture. Try selecting the target again."
        case .failedApplicationConnectionInterrupted, .failedApplicationConnectionInvalid:
            return "The recorded window or app closed."
        case .systemStoppedStream:
            return "macOS stopped the recording (the screen may have locked or the display disconnected)."
        case .attemptToStartStreamState, .attemptToStopStreamState:
            return "The screen capture stream was in an unexpected state."
        case .failedToStartAudioCapture:
            return "System audio capture could not start."
        default:
            return error.localizedDescription
        }
    }
}

/// Cuts paused stretches out of the output timeline. Pause and resume are
/// stamped on the capture clock when they are pressed. ScreenCaptureKit
/// delivers frames only when the screen changes, so timing the cut from frame
/// arrivals left still-screen pauses in the file and dropped audio after a
/// resume until something on screen moved.
struct PauseTimeline: Equatable {
    private(set) var pausedDuration: CMTime = .zero
    private(set) var pausedAt: CMTime?
    private(set) var resumedAt: CMTime?

    mutating func pause(at time: CMTime) {
        guard pausedAt == nil else { return }
        pausedAt = time
    }

    mutating func resume(at time: CMTime) {
        guard let pausedAt else { return }
        pausedDuration = CMTimeAdd(pausedDuration, CMTimeMaximum(.zero, CMTimeSubtract(time, pausedAt)))
        self.pausedAt = nil
        resumedAt = time
    }

    /// Where a sample captured at `captureTime` lands in the output, or nil
    /// when it was captured during a pause. Samples captured before the
    /// latest resume that arrive after it are dropped too, so output times
    /// never run backwards.
    func outputTime(forCaptureTime captureTime: CMTime) -> CMTime? {
        if let pausedAt, captureTime >= pausedAt {
            return nil
        }
        if let resumedAt, captureTime < resumedAt {
            return nil
        }
        return CMTimeSubtract(captureTime, pausedDuration)
    }
}

enum AudioSampleTiming {
    /// Checks whether a retimed audio sample can be appended without preceding
    /// the writer session start or overlapping the track's previous output.
    /// Returns the track's updated output end time when valid, or nil to drop.
    static func nextOutputEndTime(
        presentationTime: CMTime,
        duration: CMTime,
        sessionStartTime: CMTime,
        lastPresentationTime: CMTime?,
        lastOutputEndTime: CMTime?
    ) -> CMTime? {
        guard presentationTime.isValid, presentationTime.isNumeric else { return nil }
        guard presentationTime >= sessionStartTime else { return nil }
        if let lastPresentationTime, presentationTime <= lastPresentationTime {
            return nil
        }
        if let lastOutputEndTime, presentationTime < lastOutputEndTime {
            return nil
        }
        if duration.isValid, duration.isNumeric, duration > .zero {
            return CMTimeAdd(presentationTime, duration)
        }
        return presentationTime
    }
}

enum CaptureExclusionLogic {
    static func isCurrentApplication(
        bundleID: String?,
        currentBundleID: String?
    ) -> Bool {
        guard let currentBundleID else { return false }
        return bundleID == currentBundleID
    }
}

enum RecordableWindowFilter {
    /// Only ordinary app windows on the normal window layer are offered.
    /// Finder's desktop, the wallpaper, Notification Centre widgets, and
    /// other system surfaces live on other layers and are large enough to
    /// pass the size check, but they are not windows anyone means to record.
    static func isRecordable(
        layer: Int,
        size: CGSize,
        isOnScreen: Bool,
        bundleID: String?,
        currentBundleID: String?
    ) -> Bool {
        isOnScreen
            && layer == 0
            && size.width > RecordingConstants.minimumWindowSize
            && size.height > RecordingConstants.minimumWindowSize
            && bundleID != currentBundleID
    }
}

enum WindowOrdering {
    static func precedes(
        appName lhsAppName: String?,
        title lhsTitle: String?,
        windowID lhsWindowID: CGWindowID,
        appName rhsAppName: String?,
        title rhsTitle: String?,
        windowID rhsWindowID: CGWindowID
    ) -> Bool {
        let lhs = [lhsAppName ?? "", lhsTitle ?? ""]
        let rhs = [rhsAppName ?? "", rhsTitle ?? ""]
        for (lhsValue, rhsValue) in zip(lhs, rhs) {
            let order = lhsValue.localizedCaseInsensitiveCompare(rhsValue)
            if order != .orderedSame {
                return order == .orderedAscending
            }
        }
        return lhsWindowID < rhsWindowID
    }
}

/// Per-recording changes to the persisted settings, chosen in the picker and
/// applied to one take only.
struct RecordingOverrides: Equatable {
    var recordAudio: Bool?
    var recordCamera: Bool?

    static let none = RecordingOverrides()

    var isEmpty: Bool { self == .none }
}

/// Output settings for the screen track. Quality-targeted encoding lets the
/// file follow how much changes on screen; an encoder that rejects it gets
/// the estimated bitrate instead.
enum VideoEncoderSettings {
    static func output(
        width: Int,
        height: Int,
        codec: AppSettings.VideoCodec,
        quality: AppSettings.VideoQuality,
        estimatedBitrate: Int,
        targetsQuality: Bool
    ) -> [String: Any] {
        var compression: [String: Any] =
            targetsQuality
            ? [AVVideoQualityKey: quality.encoderQuality]
            : [AVVideoAverageBitRateKey: estimatedBitrate]
        if let profileLevel = codec.profileLevel {
            compression[AVVideoProfileLevelKey] = profileLevel
        }
        return [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
    }
}

/// What the app needs to put in front of the user to pick a destination.
struct SaveDestinationRequest {
    let suggestedName: String
    let directory: URL
}

struct TextOverlay {
    let text: String
    let position: AppSettings.TextOverlayPosition
}

/// Everything a recording needs from settings, snapshotted the moment it
/// starts. A take is then immune to settings edited while it runs, and the
/// recorder reads live settings only where it genuinely has to write back.
struct RecordingOptions {
    var frameRate: Int
    var showCursor: Bool
    var videoQuality: AppSettings.VideoQuality
    /// Output height cap in pixels, or nil to keep the captured size.
    var resolutionMaxHeight: CGFloat?
    var videoCodec: AppSettings.VideoCodec
    var highlightClicks: Bool
    var frameWindowRecordings: Bool
    var windowBackground: FrameCompositor.BackgroundFill
    var outputDirectory: URL
    var askWhereToSave: Bool
    var openFinderAfterRecording: Bool
    var showPreviewAfterRecording: Bool

    var recordAudio: Bool
    var audioSource: AppSettings.AudioSource
    var audioDevice: AVCaptureDevice?
    var micVolume: Float = 1.0
    var systemAudioVolume: Float = 1.0
    var keepSeparateAudioTracks: Bool = false

    var recordCamera: Bool
    var cameraDevice: AVCaptureDevice?
    var cameraShape: AppSettings.CameraOverlayShape
    var cameraPosition: AppSettings.CameraOverlayPosition
    var cameraNormalizedOrigin: CGPoint?
    var cameraSizeFraction: CGFloat

    var textOverlay: TextOverlay?
    var startupWarnings: [String] = []

    /// Front cameras are mirrored in the on-screen preview, so the composited
    /// output has to be mirrored too or the recording will not match what the
    /// user was looking at.
    var mirrorCamera: Bool {
        recordCamera && cameraDevice?.position == .front
    }

    @MainActor
    init(settings: AppSettings, overrides: RecordingOverrides = .none) {
        frameRate = settings.frameRate
        showCursor = settings.showCursor
        videoQuality = settings.videoQuality
        resolutionMaxHeight = settings.videoResolution.maxHeight
        videoCodec = settings.videoCodec
        highlightClicks = settings.highlightClicks
        frameWindowRecordings = settings.frameWindowRecordings
        windowBackground = settings.windowBackground.fill

        var warnings: [String] = []
        let resolvedOutput = settings.effectiveOutputDirectory()
        outputDirectory = resolvedOutput.url
        if let dirWarning = resolvedOutput.fallbackWarning {
            warnings.append(dirWarning)
        }

        askWhereToSave = settings.askWhereToSave
        openFinderAfterRecording = settings.openFinderAfterRecording
        showPreviewAfterRecording = settings.showPreviewAfterRecording

        let wantsAudio = overrides.recordAudio ?? settings.recordAudio
        let wantsCamera = overrides.recordCamera ?? settings.recordCamera

        recordAudio = wantsAudio
        audioSource = settings.audioSource
        if wantsAudio, settings.audioSource.capturesMicrophone {
            let resolvedAudio = settings.resolvedAudioDevice()
            audioDevice = resolvedAudio.device
            if let audioWarning = resolvedAudio.warning {
                warnings.append(audioWarning)
            }
        } else {
            audioDevice = nil
        }
        micVolume = Float(settings.micVolume)
        systemAudioVolume = Float(settings.systemAudioVolume)
        keepSeparateAudioTracks = settings.keepSeparateAudioTracks

        recordCamera = wantsCamera
        if wantsCamera {
            let resolvedCamera = settings.resolvedCameraDevice()
            cameraDevice = resolvedCamera.device
            if let cameraWarning = resolvedCamera.warning {
                warnings.append(cameraWarning)
            }
        } else {
            cameraDevice = nil
        }
        cameraShape = settings.cameraShape
        cameraPosition = settings.cameraPosition
        cameraNormalizedOrigin = settings.cameraOverlayNormalizedOrigin
        cameraSizeFraction = settings.cameraSizeFraction

        textOverlay = settings.activeTextOverlayText.map {
            TextOverlay(text: $0, position: settings.textOverlayPosition)
        }
        startupWarnings = warnings
    }
}

private struct FrameWriter {
    let sessionID: UInt64
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let videoInput: AVAssetWriterInput
    let microphoneInput: AVAssetWriterInput?
    let systemAudioInput: AVAssetWriterInput?
    let cursorMetadataWriter: CursorMetadataTrack.Writer
    let assetWriter: AVAssetWriter
    let bufferPool: CVPixelBufferPool?
    var startTime: CMTime?
    var recordCamera: Bool
    var cameraShape: AppSettings.CameraOverlayShape
    // Front cameras are mirrored in the on-screen preview; mirror the
    // composited output too so the recording matches what the user saw.
    let mirrorCamera: Bool
    let textOverlay: TextOverlay?
    let highlightClicks: Bool
    /// Non-nil when the captured window is drawn inset on a background.
    let windowFrame: FrameCompositor.WindowFrame?
    /// Output pixels per screen point of the captured content.
    let pixelsPerPoint: CGFloat
    var hasWriteFailure = false
    var pauses = PauseTimeline()
    /// Output time of the last frame written. ScreenCaptureKit stamps frames
    /// a few milliseconds ahead of delivery, so a frame stamped just after a
    /// pause press can already be written; a frame from just after the
    /// resume would then land before it, and AVAssetWriter fails the whole
    /// file on a frame that does not move forward.
    var lastVideoOutputTime: CMTime?
    var lastMicrophoneOutputTime: CMTime?
    var lastMicrophoneOutputEndTime: CMTime?
    var lastSystemAudioOutputTime: CMTime?
    var lastSystemAudioOutputEndTime: CMTime?
}

private final class FrameCaptureState {
    var latestCameraPixelBuffer: CVPixelBuffer?
    var frameWriter: FrameWriter?
    var isCaptureStopped = false
    var currentCameraX: CGFloat = 1.0
    var currentCameraY: CGFloat = 0.0
    var currentCameraSizeFraction: CGFloat = 0.2
    /// Pointer state over the captured content, sampled on the main actor.
    var cursorState = CursorMetadataTrack.CapturedState.outside
}

private struct StreamRef: @unchecked Sendable {
    let stream: SCStream
}

@MainActor
class ScreenRecorder: NSObject, ObservableObject {
    @Published private(set) var isRecording = false {
        didSet {
            guard oldValue != isRecording else { return }
            SettingsRuntimeState.shared.isRecording = isRecording
            onRecordingStateChanged?(isRecording)
        }
    }
    /// Paused recordings keep the stream and capture sessions running but
    /// write nothing, and the time spent paused is removed from the output.
    @Published private(set) var isPaused = false {
        didSet {
            guard oldValue != isPaused else { return }
            onPauseStateChanged?(isPaused)
        }
    }
    private(set) var isStarting = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var isStopping = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    @Published var hasPermission = false
    @Published var availableDisplays: [SCDisplay] = []
    @Published var availableWindows: [SCWindow] = []
    private(set) var captureExcludedApplications: [SCRunningApplication] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var selectedWindow: SCWindow?
    @Published var selectedRegion: RecordingRegion?
    @Published var recordingMode: RecordingMode = .display
    @Published var errorMessage: String?
    @Published var warningMessage: String?
    @Published var lastRecordedURL: URL?

    /// Invoked when a non-blocking warning occurs (e.g. device disconnect
    /// fallback or unavailable output folder fallback) so the app can display
    /// a non-modal cue without interrupting the recording.
    var onWarning: ((String) -> Void)?

    /// Invoked when a recording ends without the user asking it to (stream
    /// error or writer failure), after errorMessage and lastRecordedURL are
    /// updated. Lets the app surface the failure instead of burying it in the
    /// menu.
    var onUnexpectedStop: (() -> Void)?

    /// Invoked when recording starts or stops. The recorder drives status item
    /// artwork, the elapsed timer, and the on-screen overlays this way rather
    /// than reaching into the app delegate itself.
    var onRecordingStateChanged: ((Bool) -> Void)?

    /// Invoked when a running recording is paused or resumed.
    var onPauseStateChanged: ((Bool) -> Void)?

    /// Asks where to put a finished recording when the user chose "Ask each
    /// time". Returning nil keeps it at its default location. The recorder
    /// owns the temporary file's lifetime but never presents UI itself.
    var requestSaveDestination: (@MainActor (SaveDestinationRequest) async -> URL?)?

    var countdownTargetFrame: CGRect? {
        switch recordingMode {
        case .display:
            return selectedDisplay?.frame
        case .window:
            guard let window = selectedWindow else { return nil }
            return quartzWindowBounds(windowID: window.windowID) ?? window.frame
        case .region:
            guard let region = selectedRegion,
                let display = regionDisplay(for: region)
            else { return nil }
            return RegionMath.globalQuartzFrame(regionRect: region.rect, displayFrame: display.frame)
        }
    }

    /// Output pixel size of the remembered region with the current resolution
    /// and codec settings applied.
    var selectedRegionOutputSize: CGSize? {
        guard let region = selectedRegion,
            let display = regionDisplay(for: region)
        else {
            return nil
        }
        let dimensions = captureDimensions(
            forRegion: region.rect,
            on: display,
            maxHeight: settings.videoResolution.maxHeight,
            codec: settings.videoCodec
        )
        return CGSize(width: dimensions.width, height: dimensions.height)
    }

    /// Re-applies the target remembered from a previous launch. Must run after
    /// shareable content has loaded, since the display, window, or region has
    /// to still exist before it can be selected. Anything that has gone away
    /// leaves the current selection alone.
    func restoreRememberedTarget() {
        guard let target = settings.rememberedTarget else { return }

        switch target {
        case .display(let displayID):
            guard availableDisplays.contains(where: { $0.displayID == displayID }) else { return }
            selectedDisplayID = displayID
            recordingMode = .display

        case .window(let bundleID, let title):
            guard
                let index = RememberedTargetMatching.bestMatchIndex(
                    bundleIDs: availableWindows.map { $0.owningApplication?.bundleIdentifier },
                    titles: availableWindows.map { $0.title },
                    wantedBundleID: bundleID,
                    wantedTitle: title
                )
            else { return }
            selectedWindow = availableWindows[index]
            recordingMode = .window

        case .region(let displayID, let x, let y, let width, let height):
            let rect = CGRect(x: x, y: y, width: width, height: height)
            guard let display = availableDisplays.first(where: { $0.displayID == displayID }),
                CGRect(origin: .zero, size: display.frame.size).contains(rect)
            else {
                return
            }
            selectedRegion = RecordingRegion(displayID: displayID, rect: rect)
            recordingMode = .region
        }
    }

    /// Records what this take captured so the next launch starts here.
    private func rememberCurrentTarget() {
        switch recordingMode {
        case .display:
            guard let selectedDisplayID else { return }
            settings.rememberedTarget = .display(selectedDisplayID)

        case .window:
            guard let window = selectedWindow,
                let bundleID = window.owningApplication?.bundleIdentifier
            else { return }
            settings.rememberedTarget = .window(bundleID: bundleID, title: window.title)

        case .region:
            guard let region = selectedRegion else { return }
            settings.rememberedTarget = .region(
                displayID: region.displayID,
                x: region.rect.origin.x,
                y: region.rect.origin.y,
                width: region.rect.width,
                height: region.rect.height
            )
        }
    }

    private func regionDisplay(for region: RecordingRegion) -> SCDisplay? {
        availableDisplays.first { $0.displayID == region.displayID }
    }

    private var selectedDisplay: SCDisplay? {
        guard let selectedDisplayID else { return nil }
        return availableDisplays.first { $0.displayID == selectedDisplayID }
    }

    private(set) var recordingSessionID: UInt64 = 0
    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInputs: [AVAssetWriterInput] = []
    private var audioCaptureSession: AVCaptureSession?
    private var audioOutput: AVCaptureAudioDataOutput?
    // Recommended audio settings captured from the configured AVCaptureSession;
    // used to build the asset writer input so it matches the source format
    // instead of a hardcoded 44100/2ch/128k.
    private var microphoneAudioSettings: [String: Any]?
    private var cameraCaptureSession: AVCaptureSession?
    private var cameraOutput: AVCaptureVideoDataOutput?
    private var activeAudioDeviceID: String?
    private var activeCameraDeviceID: String?
    private var captureObservers: [NSObjectProtocol] = []
    private var hasCountdownCameraPreview = false
    private var outputURL: URL?
    /// Settings snapshot for the recording currently in flight.
    private var activeOptions: RecordingOptions?
    /// Bitrate estimate for the recording in flight, for the low-space stop.
    private var activeBitrateEstimate: Int?
    private var lowSpaceTimer: Timer?
    private var cursorTimer: Timer?
    private let captureSessionQueue = DispatchQueue(label: "com.rselbach.reel.capture")
    // Reused across recordings; a CIContext is cheap to hold but expensive to
    // recreate per recording.
    private nonisolated let compositor = FrameCompositor(ciContext: CIContext())
    // Serial queue for SCStream frame output. Apple requires a serial queue;
    // a concurrent queue can deliver frames out of presentation-time order,
    // which corrupts AVAssetWriterInput appends (timestamps must be monotonic).
    private let streamOutputQueue = DispatchQueue(label: "com.rselbach.reel.stream-output")
    // Separate serial queue for SCStream system-audio samples so audio
    // delivery is never blocked behind frame compositing. Writer appends are
    // still serialized with video by frameLock.
    private let systemAudioQueue = DispatchQueue(label: "com.rselbach.reel.system-audio")

    // Thread-safe state for frame processing (accessed from ScreenCaptureKit callback queue)
    private nonisolated(unsafe) let frameState = FrameCaptureState()
    private let frameLock = NSLock()

    private nonisolated func withFrameLock<T>(_ action: () -> T) -> T {
        frameLock.lock()
        defer { frameLock.unlock() }
        return action()
    }

    // Dynamic camera overlay position (normalized 0-1 coordinates, updated during drag)

    private var settings: AppSettings { AppSettings.shared }

    /// The active camera capture session, if camera recording is enabled.
    /// Used by CameraOverlayController to display live preview.
    var activeCameraCaptureSession: AVCaptureSession? { cameraCaptureSession }

    /// The settings snapshot driving the recording in flight. The on-screen
    /// camera overlay reads this rather than live settings so what the user
    /// drags matches what is being composited into the file.
    var activeRecordingOptions: RecordingOptions? { activeOptions }

    /// The bounds of the area being recorded, in Cocoa coordinates (origin
    /// bottom-left), for positioning and constraining the camera overlay.
    /// `SCDisplay.frame`/`SCWindow.frame` are Quartz coords (origin top-left);
    /// converting here keeps the overlay correct on non-main displays.
    var recordingBounds: CGRect? {
        guard let quartzFrame = countdownTargetFrame else { return nil }
        return cocoaRect(fromQuartz: quartzFrame)
    }

    func requestPermission() async {
        await updateShareableContent(failureMessage: "Permission denied")
    }

    /// Without access this lists nothing, so the picker shows Reel's own
    /// grant screen instead of macOS's prompt.
    func refreshWindows() async {
        guard
            await ScreenCaptureGate.mayAskScreenCaptureKit(
                hasPermission: hasPermission,
                preflight: CGPreflightScreenCaptureAccess,
                probe: ScreenRecordingProbe.isAllowed
            )
        else {
            availableDisplays = []
            availableWindows = []
            captureExcludedApplications = []
            hasPermission = false
            errorMessage = nil
            return
        }
        await updateShareableContent(failureMessage: "Failed to refresh windows")
    }

    /// Re-validates the last recording selection before a hotkey-initiated
    /// start. Returns false when the selection no longer exists (window
    /// closed, display removed) so the caller can show the picker instead of
    /// silently failing or recording the wrong thing. For window mode the
    /// stored SCWindow is replaced with a fresh instance so its frame is
    /// current.
    func validateSelectionForQuickStart() async -> Bool {
        await refreshWindows()
        switch recordingMode {
        case .display:
            return selectedDisplay != nil
        case .window:
            guard let windowID = selectedWindow?.windowID,
                let fresh = availableWindows.first(where: { $0.windowID == windowID })
            else {
                return false
            }
            selectedWindow = fresh
            return true
        case .region:
            guard let region = selectedRegion,
                let display = regionDisplay(for: region)
            else { return false }
            let displayBounds = CGRect(origin: .zero, size: display.frame.size)
            return displayBounds.contains(region.rect)
        }
    }

    private func updateShareableContent(failureMessage: String) async {
        do {
            let content = try await loadShareableContent()
            availableDisplays = content.displays
            availableWindows = content.windows
            captureExcludedApplications = content.excludedApplications
            if selectedDisplayID == nil {
                selectedDisplayID = content.displays.first?.displayID
            }
            hasPermission = true
            errorMessage = nil
        } catch {
            availableDisplays = []
            availableWindows = []
            captureExcludedApplications = []
            hasPermission = false
            errorMessage = "\(failureMessage): \(ScreenCaptureErrorTranslator.userMessage(for: error))"
        }
    }

    private func loadShareableContent() async throws -> (
        displays: [SCDisplay],
        windows: [SCWindow],
        excludedApplications: [SCRunningApplication]
    ) {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        let windows = content.windows
            .filter { window in
                RecordableWindowFilter.isRecordable(
                    layer: window.windowLayer,
                    size: window.frame.size,
                    isOnScreen: window.isOnScreen,
                    bundleID: window.owningApplication?.bundleIdentifier,
                    currentBundleID: Bundle.main.bundleIdentifier
                )
            }
            .sorted { lhs, rhs in
                WindowOrdering.precedes(
                    appName: lhs.owningApplication?.applicationName,
                    title: lhs.title,
                    windowID: lhs.windowID,
                    appName: rhs.owningApplication?.applicationName,
                    title: rhs.title,
                    windowID: rhs.windowID
                )
            }
        let excludedApplications = content.applications.filter {
            CaptureExclusionLogic.isCurrentApplication(
                bundleID: $0.bundleIdentifier,
                currentBundleID: Bundle.main.bundleIdentifier
            )
        }
        return (content.displays, windows, excludedApplications)
    }

    private func captureDimensions(for display: SCDisplay, maxHeight: CGFloat?, codec: AppSettings.VideoCodec) -> (
        width: Int, height: Int
    ) {
        let scale = NSScreen.screens.first { $0.displayID == display.displayID }?.backingScaleFactor ?? 2.0
        return Self.outputDimensions(
            width: Int(CGFloat(display.width) * scale),
            height: Int(CGFloat(display.height) * scale),
            maxHeight: maxHeight,
            codec: codec
        )
    }

    private func captureDimensions(for window: SCWindow, maxHeight: CGFloat?, codec: AppSettings.VideoCodec) -> (
        width: Int, height: Int
    ) {
        let windowScreen = cocoaRect(fromQuartz: window.frame).flatMap { windowFrame in
            NSScreen.screens
                .map { screen in (screen, screen.frame.intersection(windowFrame)) }
                .filter { !$0.1.isNull && !$0.1.isEmpty }
                .max { lhs, rhs in
                    lhs.1.width * lhs.1.height < rhs.1.width * rhs.1.height
                }?
                .0
        }
        let scale = windowScreen?.backingScaleFactor ?? 2.0
        return Self.outputDimensions(
            width: Int(window.frame.width * scale),
            height: Int(window.frame.height * scale),
            maxHeight: maxHeight,
            codec: codec
        )
    }

    private func captureDimensions(
        forRegion rect: CGRect,
        on display: SCDisplay,
        maxHeight: CGFloat?,
        codec: AppSettings.VideoCodec
    ) -> (width: Int, height: Int) {
        let scale = NSScreen.screens.first { $0.displayID == display.displayID }?.backingScaleFactor ?? 2.0
        return Self.outputDimensions(
            width: Int(rect.width * scale),
            height: Int(rect.height * scale),
            maxHeight: maxHeight,
            codec: codec
        )
    }

    /// Applies the configured height cap, preserving aspect ratio, then the
    /// encoder's own limits.
    static func outputDimensions(
        width: Int,
        height: Int,
        maxHeight: CGFloat?,
        codec: AppSettings.VideoCodec
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else {
            return dimensionsFitting(width: width, height: height, maxSize: codec.maxDimensions)
        }

        var scaledWidth = CGFloat(width)
        var scaledHeight = CGFloat(height)
        if let maxHeight, scaledHeight > maxHeight {
            let scale = maxHeight / scaledHeight
            scaledWidth *= scale
            scaledHeight *= scale
        }

        return dimensionsFitting(
            width: Int(scaledWidth.rounded()),
            height: Int(scaledHeight.rounded()),
            maxSize: codec.maxDimensions
        )
    }

    /// Shrinks dimensions to fit an encoder's ceiling, keeping aspect ratio
    /// and even numbers of pixels.
    static func dimensionsFitting(width: Int, height: Int, maxSize: CGSize) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (width, height) }

        let scale = min(
            1,
            min(
                maxSize.width / CGFloat(width),
                maxSize.height / CGFloat(height)
            )
        )
        let scaledWidth = max(2, Int((CGFloat(width) * scale).rounded(.down)))
        let scaledHeight = max(2, Int((CGFloat(height) * scale).rounded(.down)))

        return (
            width: scaledWidth - (scaledWidth % 2),
            height: scaledHeight - (scaledHeight % 2)
        )
    }

    /// Fits window content so the padded framing canvas, not just the source
    /// pixels, remains within the encoder's dimension ceiling.
    static func framedContentDimensionsFitting(
        width: Int,
        height: Int,
        maxSize: CGSize
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (width, height) }

        let canvasSize = WindowFrameLayout.canvasSize(
            contentSize: CGSize(width: width, height: height)
        )
        if canvasSize.width <= maxSize.width, canvasSize.height <= maxSize.height {
            return (width, height)
        }

        var lowerScale: CGFloat = 0
        var upperScale: CGFloat = 1
        var best = (width: 2, height: 2)

        for _ in 0..<32 {
            let scale = (lowerScale + upperScale) / 2
            let candidate = dimensionsFitting(
                width: max(2, Int((CGFloat(width) * scale).rounded(.down))),
                height: max(2, Int((CGFloat(height) * scale).rounded(.down))),
                maxSize: maxSize
            )
            let candidateCanvas = WindowFrameLayout.canvasSize(
                contentSize: CGSize(width: candidate.width, height: candidate.height)
            )
            if candidateCanvas.width <= maxSize.width,
                candidateCanvas.height <= maxSize.height
            {
                best = candidate
                lowerScale = scale
            } else {
                upperScale = scale
            }
        }

        return best
    }

    @discardableResult
    func advanceRecordingSessionID() -> UInt64 {
        recordingSessionID &+= 1
        return recordingSessionID
    }

    @discardableResult
    func startRecording(overrides: RecordingOverrides = .none) async -> Bool {
        guard !isRecording, !isStarting else { return false }
        isStarting = true
        defer { finishStarting() }

        let sessionID = advanceRecordingSessionID()

        // Reset stop signal for new recording
        resetCaptureStopSignal()

        // Snapshot settings once so nothing edited mid-take can change the
        // recording that is already running.
        let options = RecordingOptions(settings: settings, overrides: overrides)
        activeOptions = options

        let filter: SCContentFilter
        var captureWidth: Int
        var captureHeight: Int
        // Width of what is captured in screen points, to size effects that
        // copy on-screen ones, such as the camera bubble's shadow.
        let capturePointWidth: CGFloat

        switch recordingMode {
        case .display:
            guard let display = selectedDisplay else {
                return failStart("No display selected")
            }
            filter = SCContentFilter(
                display: display,
                excludingApplications: captureExcludedApplications,
                exceptingWindows: []
            )
            let dimensions = captureDimensions(
                for: display, maxHeight: options.resolutionMaxHeight, codec: options.videoCodec)
            captureWidth = dimensions.width
            captureHeight = dimensions.height
            capturePointWidth = CGFloat(display.width)

        case .window:
            guard let window = selectedWindow else {
                return failStart("No window selected")
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            let dimensions = captureDimensions(
                for: window, maxHeight: options.resolutionMaxHeight, codec: options.videoCodec)
            captureWidth = dimensions.width
            captureHeight = dimensions.height
            capturePointWidth = window.frame.width

        case .region:
            guard let region = selectedRegion,
                let display = regionDisplay(for: region)
            else {
                return failStart("No region selected")
            }
            filter = SCContentFilter(
                display: display,
                excludingApplications: captureExcludedApplications,
                exceptingWindows: []
            )
            let dimensions = captureDimensions(
                forRegion: region.rect,
                on: display,
                maxHeight: options.resolutionMaxHeight,
                codec: options.videoCodec
            )
            captureWidth = dimensions.width
            captureHeight = dimensions.height
            capturePointWidth = region.rect.width
        }

        guard captureWidth > 0, captureHeight > 0 else {
            return failStart("Invalid recording dimensions")
        }

        if recordingMode == .window, options.frameWindowRecordings {
            var framedMaxSize = options.videoCodec.maxDimensions
            if let maxHeight = options.resolutionMaxHeight {
                framedMaxSize.height = min(framedMaxSize.height, maxHeight)
            }
            let dimensions = Self.framedContentDimensionsFitting(
                width: captureWidth,
                height: captureHeight,
                maxSize: framedMaxSize
            )
            captureWidth = dimensions.width
            captureHeight = dimensions.height
        }

        let pixelsPerPoint = capturePointWidth > 0 ? CGFloat(captureWidth) / capturePointWidth : 1

        // Framing draws the window inset on a larger canvas, so the file is
        // bigger than the capture. The stream still captures at capture size.
        let windowFrame = Self.windowFrame(
            for: recordingMode,
            captureWidth: captureWidth,
            captureHeight: captureHeight,
            options: options
        )
        let outputWidth = windowFrame.map { Int($0.canvasSize.width) } ?? captureWidth
        let outputHeight = windowFrame.map { Int($0.canvasSize.height) } ?? captureHeight
        let estimatedBitrate = options.videoQuality.estimatedBitrate(
            width: outputWidth,
            height: outputHeight,
            frameRate: options.frameRate
        )

        // A writer that fails mid-recording cannot be finalized, so a full
        // disk destroys the whole take. Refuse up front instead.
        if let shortfall = diskSpaceShortfall(in: options.outputDirectory, bitrate: estimatedBitrate) {
            return failStart(shortfall)
        }
        activeBitrateEstimate = estimatedBitrate

        do {
            let config = SCStreamConfiguration()
            config.width = captureWidth
            config.height = captureHeight
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.frameRate))
            config.queueDepth = 5
            config.showsCursor = options.showCursor
            config.pixelFormat = kCVPixelFormatType_32BGRA

            // Crop the display capture down to the selected region (points,
            // display-local top-left origin — the space sourceRect expects).
            if recordingMode == .region, let region = selectedRegion {
                config.sourceRect = region.rect
            }

            // Request AVFoundation permissions before allocating any recording
            // resources, so a denial surfaces a clear message instead of a
            // generic "Failed to start" and leaves no temp file behind.
            // System audio rides on the screen recording permission instead.
            if options.recordAudio, options.audioSource.capturesMicrophone {
                guard await ensureAVPermission(for: .audio) else {
                    return failStart(
                        "Microphone access denied. Enable it in System Settings → Privacy & Security → Microphone."
                    )
                }
            }

            if options.recordCamera {
                guard await ensureAVPermission(for: .video) else {
                    return failStart(
                        "Camera access denied. Enable it in System Settings → Privacy & Security → Camera."
                    )
                }
            }

            // Set up capture sessions before the asset writer so the audio
            // input can use the source's recommended settings (makeAudioInput).
            if options.recordAudio, options.audioSource.capturesMicrophone {
                try setupAudioCapture(options: options)
            }
            if options.recordAudio, options.audioSource.capturesSystemAudio {
                configureSystemAudioCapture(config)
            }

            if options.recordCamera {
                try setupCameraCapture(options: options)
            }

            try setupAssetWriter(
                sessionID: sessionID,
                width: outputWidth,
                height: outputHeight,
                options: options,
                estimatedBitrate: estimatedBitrate,
                windowFrame: windowFrame,
                pixelsPerPoint: pixelsPerPoint
            )
            let initialCursorState = currentCursorState()
            withFrameLock {
                frameState.cursorState = initialCursorState
            }

            stream = SCStream(filter: filter, configuration: config, delegate: self)

            try stream?.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamOutputQueue)
            if config.capturesAudio {
                try stream?.addStreamOutput(self, type: .audio, sampleHandlerQueue: systemAudioQueue)
            }

            try await stream?.startCapture()
            try startCaptureSessions()
            startCaptureSessionObservers()
            lastRecordedURL = nil
            warningMessage = nil
            isRecording = true
            rememberCurrentTarget()
            startLowSpaceMonitor()
            startCursorSampling(frameRate: options.frameRate)

            errorMessage = nil
            if !options.startupWarnings.isEmpty {
                emitWarning(options.startupWarnings.joined(separator: " "))
            }
            return true
        } catch {
            signalCaptureStop()
            if let stream {
                do {
                    try await stream.stopCapture()
                } catch {
                    logger.warning("Failed to stop capture after start failure: \(error.localizedDescription)")
                }
            }
            return failStart("Failed to start: \(ScreenCaptureErrorTranslator.userMessage(for: error))")
        }
    }

    private func failStart(_ message: String) -> Bool {
        signalCaptureStop()
        stopLowSpaceMonitor()
        stopCursorSampling()
        errorMessage = message
        stopCaptureSessions()
        if let assetWriter, assetWriter.status == .writing {
            assetWriter.cancelWriting()
        }
        if let outputURL {
            discardTempRecording(outputURL)
        }
        cleanup()
        isRecording = false
        isPaused = false
        return false
    }

    @discardableResult
    func stopRecording() async -> Bool {
        if isStarting {
            await waitForActiveStart()
        }
        guard isRecording else { return false }
        if isStopping {
            await waitForActiveStop()
            return false
        }
        isStopping = true
        defer { finishStopping() }

        // Signal callbacks to stop processing immediately
        signalCaptureStop()
        stopLowSpaceMonitor()
        stopCursorSampling()

        stopCaptureSessions()

        do {
            try await stream?.stopCapture()
        } catch {
            errorMessage = "Failed to stop capture: \(error.localizedDescription)"
        }

        await finalizeRecording()
        cleanup()
        isRecording = false
        isPaused = false
        return true
    }

    /// Stops writing without ending the take. Capture keeps running so
    /// resuming is instant; the gap is removed from the output timeline.
    func pauseRecording() {
        guard isRecording, !isStopping, !isPaused else { return }
        withFrameLock {
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            frameState.frameWriter?.pauses.pause(at: now)
        }
        isPaused = true
    }

    func resumeRecording() {
        guard isRecording, !isStopping, isPaused else { return }
        let resumedCursorState = currentCursorState()
        withFrameLock {
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            frameState.cursorState = resumedCursorState
            frameState.frameWriter?.pauses.resume(at: now)
        }
        isPaused = false
    }

    func togglePause() {
        isPaused ? resumeRecording() : pauseRecording()
    }

    /// Ends the recording and throws the take away. Unlike stopRecording,
    /// nothing is added to recent recordings and no preview is offered.
    @discardableResult
    func discardRecording() async -> Bool {
        if isStarting {
            await waitForActiveStart()
        }
        guard isRecording else { return false }
        if isStopping {
            await waitForActiveStop()
            return false
        }
        isStopping = true
        defer { finishStopping() }

        signalCaptureStop()
        stopLowSpaceMonitor()
        stopCursorSampling()
        stopCaptureSessions()

        do {
            try await stream?.stopCapture()
        } catch {
            logger.warning("Failed to stop capture while discarding: \(error.localizedDescription)")
        }

        errorMessage = nil
        await moveTakeToTrash()

        cleanup()
        isRecording = false
        isPaused = false
        logger.info("Recording discarded at the user's request")
        return true
    }

    /// The discard shortcut is one modifier away from stop, so a discarded
    /// take is finished and moved to the Trash, where a slip can be undone.
    /// A take with no frames was never a playable file and is just deleted.
    private func moveTakeToTrash() async {
        guard let outputURL else { return }
        let hasCapturedFrames = withFrameLock { frameState.frameWriter?.startTime != nil }
        guard hasCapturedFrames else {
            assetWriter?.cancelWriting()
            discardTempRecording(outputURL)
            return
        }

        await finishWriting()
        guard assetWriter?.status == .completed else {
            discardTempRecording(outputURL)
            return
        }

        do {
            try FileManager.default.trashItem(at: outputURL, resultingItemURL: nil)
        } catch {
            logger.error("Failed to move discarded recording to the Trash: \(error.localizedDescription)")
            errorMessage =
                "Could not move the discarded recording to the Trash. It was kept at \(outputURL.path(percentEncoded: false)): \(error.localizedDescription)"
        }
    }

    private func waitForActiveStart() async {
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    private func finishStarting() {
        isStarting = false
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func waitForActiveStop() async {
        await withCheckedContinuation { continuation in
            stopWaiters.append(continuation)
        }
    }

    private func finishStopping() {
        isStopping = false
        let waiters = stopWaiters
        stopWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private nonisolated func signalCaptureStop() {
        // Taking the lock waits for an append already in progress. Once this
        // returns, finalization can safely mark every writer input finished.
        withFrameLock {
            frameState.isCaptureStopped = true
        }
    }

    private nonisolated func resetCaptureStopSignal() {
        withFrameLock {
            frameState.isCaptureStopped = false
        }
    }

    /// Updates the camera overlay position during recording.
    /// Called from the draggable overlay window on the main thread.
    /// - Parameters:
    ///   - x: Normalized X position (0.0 = left edge, 1.0 = right edge)
    ///   - y: Normalized Y position (0.0 = bottom edge, 1.0 = top edge)
    func updateCameraOverlayPosition(x: CGFloat, y: CGFloat) {
        withFrameLock {
            frameState.currentCameraX = min(max(x, 0), 1)
            frameState.currentCameraY = min(max(y, 0), 1)
        }
    }

    /// Updates the camera overlay size the compositor uses while a recording
    /// is in flight. Persisting the new size is a separate step the overlay
    /// window triggers once a corner drag ends, so the size carries over to
    /// the next recording.
    /// - Parameter fraction: Overlay width as a fraction of the recording width.
    func updateCameraOverlaySize(fraction: CGFloat) {
        withFrameLock {
            frameState.currentCameraSizeFraction = min(
                max(fraction, CameraOverlayResizeLogic.minFraction),
                CameraOverlayResizeLogic.maxFraction
            )
        }
    }

    /// Updates the camera overlay shape the compositor uses while a recording
    /// is in flight.
    func updateCameraOverlayShape(_ shape: AppSettings.CameraOverlayShape) {
        activeOptions?.cameraShape = shape
        withFrameLock {
            frameState.frameWriter?.cameraShape = shape
        }
    }

    /// Disables camera compositing for the remainder of the current take when
    /// the user hides the floating camera bubble.
    func hideCameraOverlayForTake() {
        activeOptions?.recordCamera = false
        withFrameLock {
            frameState.frameWriter?.recordCamera = false
        }
    }

    func beginCountdownCameraPreviewLayout(
        position: AppSettings.CameraOverlayPosition,
        sizeFraction: CGFloat,
        customOrigin: CGPoint? = nil
    ) {
        let initialPos: (x: CGFloat, y: CGFloat) =
            if let customOrigin {
                (x: customOrigin.x, y: customOrigin.y)
            } else {
                position.normalizedCoordinates
            }
        withFrameLock {
            frameState.currentCameraX = min(max(initialPos.x, 0), 1)
            frameState.currentCameraY = min(max(initialPos.y, 0), 1)
            frameState.currentCameraSizeFraction = min(
                max(sizeFraction, CameraOverlayResizeLogic.minFraction),
                CameraOverlayResizeLogic.maxFraction
            )
        }
        hasCountdownCameraPreview = true
    }

    func applyCameraLayoutForRecordingStart(options: RecordingOptions) {
        let preserveCountdownLayout = hasCountdownCameraPreview && options.recordCamera
        guard !preserveCountdownLayout else { return }
        let initialPos: (x: CGFloat, y: CGFloat) =
            if let customOrigin = options.cameraNormalizedOrigin {
                (x: customOrigin.x, y: customOrigin.y)
            } else {
                options.cameraPosition.normalizedCoordinates
            }
        withFrameLock {
            frameState.currentCameraX = min(max(initialPos.x, 0), 1)
            frameState.currentCameraY = min(max(initialPos.y, 0), 1)
            frameState.currentCameraSizeFraction = options.cameraSizeFraction
        }
    }

    var currentCameraOverlayLayout: (x: CGFloat, y: CGFloat, sizeFraction: CGFloat) {
        withFrameLock {
            (
                x: frameState.currentCameraX,
                y: frameState.currentCameraY,
                sizeFraction: frameState.currentCameraSizeFraction
            )
        }
    }

    /// Describes the background canvas for a framed window recording, or nil
    /// when the capture is written as-is.
    static func windowFrame(
        for mode: RecordingMode,
        captureWidth: Int,
        captureHeight: Int,
        options: RecordingOptions
    ) -> FrameCompositor.WindowFrame? {
        guard mode == .window, options.frameWindowRecordings else { return nil }

        let contentSize = CGSize(width: captureWidth, height: captureHeight)
        let padding = WindowFrameLayout.padding(contentSize: contentSize)

        return FrameCompositor.WindowFrame(
            canvasSize: WindowFrameLayout.canvasSize(contentSize: contentSize),
            contentOrigin: WindowFrameLayout.contentOrigin(contentSize: contentSize),
            cornerRadius: WindowFrameLayout.cornerRadius(contentSize: contentSize),
            shadowBlur: (padding * WindowFrameLayout.shadowBlurFraction).rounded(),
            background: options.windowBackground
        )
    }

    private func setupAssetWriter(
        sessionID: UInt64,
        width: Int,
        height: Int,
        options: RecordingOptions,
        estimatedBitrate: Int,
        windowFrame: FrameCompositor.WindowFrame?,
        pixelsPerPoint: CGFloat
    ) throws {
        let outputURL = try makeOutputURL(options: options)
        let assetWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoInput = makeVideoInput(
            assetWriter: assetWriter,
            width: width,
            height: height,
            quality: options.videoQuality,
            estimatedBitrate: estimatedBitrate,
            codec: options.videoCodec
        )

        guard assetWriter.canAdd(videoInput) else {
            throw NSError(
                domain: "ScreenRecorder", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"])
        }

        assetWriter.add(videoInput)

        let adaptor = makePixelBufferAdaptor(videoInput: videoInput, width: width, height: height)
        let bufferPool = makeBufferPool(width: width, height: height)
        // Each source gets its own track, mixed into one when the take ends,
        // so neither source's timing can disturb the other's.
        let microphoneInput =
            options.recordAudio && options.audioSource.capturesMicrophone
            ? try makeAudioInput(assetWriter: assetWriter, settings: microphoneAudioSettings)
            : nil
        let systemAudioInput =
            options.recordAudio && options.audioSource.capturesSystemAudio
            ? try makeAudioInput(assetWriter: assetWriter, settings: Self.systemAudioSettings)
            : nil
        let cursorMetadataWriter = try CursorMetadataTrack.Writer(
            assetWriter: assetWriter,
            frameRate: options.frameRate
        )

        updateFrameWriter(
            sessionID: sessionID,
            adaptor: adaptor,
            videoInput: videoInput,
            microphoneInput: microphoneInput,
            systemAudioInput: systemAudioInput,
            cursorMetadataWriter: cursorMetadataWriter,
            assetWriter: assetWriter,
            bufferPool: bufferPool,
            options: options,
            windowFrame: windowFrame,
            pixelsPerPoint: pixelsPerPoint
        )

        self.outputURL = outputURL
        self.assetWriter = assetWriter
        self.videoInput = videoInput
        self.audioInputs = [microphoneInput, systemAudioInput].compactMap { $0 }

        guard assetWriter.startWriting() else {
            let reason = assetWriter.error?.localizedDescription ?? "Unknown writer error"
            throw NSError(
                domain: "ScreenRecorder",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Cannot start writer: \(reason)"]
            )
        }
    }

    private func diskSpaceShortfall(in directory: URL, bitrate: Int) -> String? {
        guard let available = RecordingFileStore.availableCapacity(at: directory) else { return nil }
        return RecordingDiskSpace.shortfallMessage(
            availableBytes: available,
            bitrate: bitrate,
            directory: directory
        )
    }

    private func makeOutputURL(options: RecordingOptions) throws -> URL {
        let outputDir = options.outputDirectory
        do {
            return try RecordingFileStore.makeOutputURL(in: outputDir)
        } catch {
            logger.warning(
                "Configured output directory unavailable (\(outputDir.path(percentEncoded: false)), using fallback: \(error.localizedDescription))"
            )
            let fallback = AppSettings.defaultOutputDirectory()
            // Do not overwrite the user's persisted outputDirectory in
            // UserDefaults — an unmounted external drive may come back later.
            // Keep only the in-flight snapshot pointing at the fallback.
            activeOptions?.outputDirectory = fallback
            emitWarning(
                OutputDirectoryFallbackLogic.warningMessage(
                    unavailableURL: outputDir,
                    fallbackURL: fallback
                )
            )
            return try RecordingFileStore.makeOutputURL(in: fallback)
        }
    }

    private func makeVideoInput(
        assetWriter: AVAssetWriter,
        width: Int,
        height: Int,
        quality: AppSettings.VideoQuality,
        estimatedBitrate: Int,
        codec: AppSettings.VideoCodec
    ) -> AVAssetWriterInput {
        func settings(targetsQuality: Bool) -> [String: Any] {
            VideoEncoderSettings.output(
                width: width,
                height: height,
                codec: codec,
                quality: quality,
                estimatedBitrate: estimatedBitrate,
                targetsQuality: targetsQuality
            )
        }

        var videoSettings = settings(targetsQuality: true)
        if !assetWriter.canApply(outputSettings: videoSettings, forMediaType: .video) {
            logger.info("Encoder cannot target a quality; using \(estimatedBitrate) bps instead")
            videoSettings = settings(targetsQuality: false)
        }

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = true
        return input
    }

    private func makePixelBufferAdaptor(
        videoInput: AVAssetWriterInput,
        width: Int,
        height: Int
    ) -> AVAssetWriterInputPixelBufferAdaptor {
        let pixelBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]

        return AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: pixelBufferAttributes
        )
    }

    private func makeBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        var bufferPool: CVPixelBufferPool?
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3
        ]
        let bufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let poolStatus = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            bufferAttributes as CFDictionary,
            &bufferPool
        )
        if poolStatus != kCVReturnSuccess {
            logger.warning(
                "Failed to create pixel buffer pool (status: \(poolStatus)). Camera compositing may use fallback allocation."
            )
        }
        return bufferPool
    }

    private func makeAudioInput(assetWriter: AVAssetWriter, settings: [String: Any]?) throws -> AVAssetWriterInput {
        let audioSettings: [String: Any]
        if let settings, !settings.isEmpty {
            audioSettings = settings
        } else {
            // Fallback when no source format is known.
            audioSettings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128000,
            ]
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = true

        guard assetWriter.canAdd(input) else {
            throw RecordingSourceError.cannotAddAudioTrack
        }
        assetWriter.add(input)
        return input
    }

    private func updateFrameWriter(
        sessionID: UInt64,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        videoInput: AVAssetWriterInput,
        microphoneInput: AVAssetWriterInput?,
        systemAudioInput: AVAssetWriterInput?,
        cursorMetadataWriter: CursorMetadataTrack.Writer,
        assetWriter: AVAssetWriter,
        bufferPool: CVPixelBufferPool?,
        options: RecordingOptions,
        windowFrame: FrameCompositor.WindowFrame?,
        pixelsPerPoint: CGFloat
    ) {
        applyCameraLayoutForRecordingStart(options: options)
        withFrameLock {
            frameState.frameWriter = FrameWriter(
                sessionID: sessionID,
                adaptor: adaptor,
                videoInput: videoInput,
                microphoneInput: microphoneInput,
                systemAudioInput: systemAudioInput,
                cursorMetadataWriter: cursorMetadataWriter,
                assetWriter: assetWriter,
                bufferPool: bufferPool,
                startTime: nil,
                recordCamera: options.recordCamera,
                cameraShape: options.cameraShape,
                mirrorCamera: options.mirrorCamera,
                textOverlay: options.textOverlay,
                highlightClicks: options.highlightClicks,
                windowFrame: windowFrame,
                pixelsPerPoint: pixelsPerPoint
            )
        }
    }

    private func buildCaptureSession(
        device: AVCaptureDevice,
        output: AVCaptureOutput,
        outputQueue: DispatchQueue,
        sourceName: String,
        configureSession: (AVCaptureSession) -> Void = { _ in },
        configureOutput: (AVCaptureOutput) -> Void = { _ in }
    ) throws -> AVCaptureSession {
        let session = AVCaptureSession()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        configureSession(session)

        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            throw RecordingSourceError.cannotConnectInput(sourceName)
        }
        session.addInput(input)

        configureOutput(output)

        if let audioOutput = output as? AVCaptureAudioDataOutput {
            audioOutput.setSampleBufferDelegate(self, queue: outputQueue)
        }

        if let videoOutput = output as? AVCaptureVideoDataOutput {
            videoOutput.setSampleBufferDelegate(self, queue: outputQueue)
        }

        guard session.canAddOutput(output) else {
            throw RecordingSourceError.cannotConnectOutput(sourceName)
        }
        session.addOutput(output)
        return session
    }

    private func ensureAVPermission(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: mediaType)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func setupAudioCapture(options: RecordingOptions) throws {
        guard let device = options.audioDevice else {
            throw NSError(
                domain: "ScreenRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio device available"])
        }

        let output = AVCaptureAudioDataOutput()
        let session = try buildCaptureSession(
            device: device,
            output: output,
            outputQueue: DispatchQueue(label: "audio.capture.queue"),
            sourceName: "microphone"
        )

        audioCaptureSession = session
        audioOutput = output
        activeAudioDeviceID = device.uniqueID
        // recommendedAudioSettingsForAssetWriter requires the output to be
        // attached to a configured session; capture it now so the writer input
        // matches the actual source sample rate/channels.
        microphoneAudioSettings = output.recommendedAudioSettingsForAssetWriter(writingTo: .mp4)
    }

    /// Captures the system's audio output through the SCStream itself; no
    /// extra permission is needed beyond screen recording. Our own audio is
    /// excluded so alert sounds from Reel don't end up in recordings.
    private func configureSystemAudioCapture(_ config: SCStreamConfiguration) {
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
    }

    private static var systemAudioSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000,
        ]
    }

    /// Starts the camera ahead of recording so the user can frame themselves
    /// during the countdown instead of doing it on camera. The session is
    /// reused by startRecording, so the camera is only opened once.
    /// Returns false when there is no camera to show.
    func prepareCameraPreview(overrides: RecordingOverrides = .none) async -> Bool {
        guard overrides.recordCamera ?? settings.recordCamera else { return false }
        guard cameraCaptureSession == nil else { return true }
        guard await ensureAVPermission(for: .video) else { return false }
        guard cameraCaptureSession == nil else { return true }
        guard let device = settings.resolvedCameraDevice().device else { return false }

        do {
            try startCameraSession(device: device)
        } catch {
            logger.warning("Could not start camera preview: \(error.localizedDescription)")
            return false
        }

        guard let session = cameraCaptureSession else { return false }
        let running = captureSessionQueue.sync { () -> Bool in
            session.startRunning()
            return session.isRunning
        }
        if !running {
            discardCameraPreview()
            return false
        }
        beginCountdownCameraPreviewLayout(
            position: settings.cameraPosition,
            sizeFraction: settings.cameraSizeFraction,
            customOrigin: settings.cameraOverlayNormalizedOrigin
        )
        return true
    }

    /// Tears down a preview-only camera session, for a cancelled countdown.
    func discardCameraPreview() {
        guard !isRecording, !isStarting else { return }
        hasCountdownCameraPreview = false
        disableCameraCaptureAfterStartFailure()
    }

    private func setupCameraCapture(options: RecordingOptions) throws {
        // The countdown may already have opened the camera for framing.
        guard cameraCaptureSession == nil else { return }
        guard let device = options.cameraDevice else {
            throw NSError(
                domain: "ScreenRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "No camera available"])
        }
        try startCameraSession(device: device)
    }

    private func startCameraSession(device: AVCaptureDevice) throws {
        let output = AVCaptureVideoDataOutput()
        let session = try buildCaptureSession(
            device: device,
            output: output,
            outputQueue: DispatchQueue(label: "camera.capture.queue"),
            sourceName: "camera",
            configureSession: { session in
                session.sessionPreset = .high
            },
            configureOutput: { output in
                if let videoOutput = output as? AVCaptureVideoDataOutput {
                    videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                }
            }
        )

        cameraCaptureSession = session
        cameraOutput = output
        activeCameraDeviceID = device.uniqueID
    }

    private func finalizeRecording() async {
        // Always the snapshot taken at start: the user may have changed where
        // recordings go while this one was running.
        let options = activeOptions ?? RecordingOptions(settings: settings)

        let hasCapturedFrames = withFrameLock { frameState.frameWriter?.startTime != nil }
        guard hasCapturedFrames else {
            assetWriter?.cancelWriting()
            if let tempURL = outputURL {
                discardTempRecording(tempURL)
            }
            return
        }

        await finishWriting()

        guard let tempURL = outputURL else { return }
        guard let assetWriter else { return }
        guard assetWriter.status == .completed else {
            let reason = assetWriter.error?.localizedDescription ?? "Writer status: \(assetWriter.status.rawValue)"
            errorMessage = "Failed to finalize recording: \(reason)"
            discardTempRecording(tempURL)
            return
        }

        var finalURL = tempURL
        var replacementWarning: FileReplacementWarning?

        if options.recordAudio,
            options.audioSource == .microphoneAndSystemAudio,
            !options.keepSeparateAudioTracks
        {
            let mixOptions = AudioTrackMixer.MixOptions(
                microphoneVolume: options.micVolume,
                systemAudioVolume: options.systemAudioVolume
            )
            do {
                if let warning = try await AudioTrackMixer.mixAudioTracks(at: tempURL, options: mixOptions) {
                    errorMessage = warning.localizedDescription
                }
            } catch {
                // The take is still whole: QuickTime plays both tracks.
                errorMessage =
                    "Could not combine the microphone and system audio, so they are separate tracks: \(error.localizedDescription)"
            }
        }

        if options.askWhereToSave, let requestSaveDestination {
            let request = SaveDestinationRequest(
                suggestedName: tempURL.lastPathComponent,
                directory: options.outputDirectory
            )
            let requestedURL = await requestSaveDestination(request)
            finalURL = RecordingFinalizationLogic.destination(
                tempURL: tempURL,
                requestedURL: requestedURL
            )
            if requestedURL != nil {
                do {
                    replacementWarning = try moveTempRecording(from: tempURL, to: finalURL)
                } catch {
                    guard FileManager.default.fileExists(atPath: tempURL.path(percentEncoded: false)) else {
                        errorMessage = "Failed to save recording: \(error.localizedDescription)"
                        lastRecordedURL = nil
                        return
                    }
                    finalURL = tempURL
                    errorMessage = RecordingFinalizationLogic.retainedRecordingMessage(
                        for: tempURL,
                        saveError: error
                    )
                }
            } else {
                logger.info(
                    "Save cancelled; keeping recording at \(tempURL.path(percentEncoded: false), privacy: .public)")
            }
        }

        logger.info("Recording saved to: \(finalURL.path(percentEncoded: false))")
        lastRecordedURL = finalURL
        settings.noteRecentRecording(finalURL)
        if let replacementWarning {
            let warning = replacementWarning.localizedDescription
            errorMessage = errorMessage.map { "\($0)\n\(warning)" } ?? warning
        }

        if RecordingFinalizationLogic.shouldRevealInFinder(
            openFinderAfterRecording: options.openFinderAfterRecording,
            showPreviewAfterRecording: options.showPreviewAfterRecording
        ) {
            let revealed = NSWorkspace.shared.selectFile(
                finalURL.path(percentEncoded: false), inFileViewerRootedAtPath: "")
            if !revealed {
                let revealError = RecordingFinalizationLogic.finderRevealFailureMessage(for: finalURL)
                errorMessage = errorMessage.map { "\($0)\n\(revealError)" } ?? revealError
            }
        }
    }

    private func finishWriting() async {
        videoInput?.markAsFinished()
        for input in audioInputs {
            input.markAsFinished()
        }
        withFrameLock {
            frameState.frameWriter?.cursorMetadataWriter.input.markAsFinished()
        }
        await assetWriter?.finishWriting()
    }

    private func moveTempRecording(
        from tempURL: URL,
        to finalURL: URL
    ) throws -> FileReplacementWarning? {
        if finalURL.resolvingSymlinksInPath().standardizedFileURL
            == tempURL.resolvingSymlinksInPath().standardizedFileURL
        {
            logger.info("Recording already at final location, skipping move")
            return nil
        }

        return try FileReplacement.commit(tempURL: tempURL, to: finalURL)
    }

    private func discardTempRecording(_ tempURL: URL) {
        do {
            try RecordingFileStore.discard(tempURL)
        } catch {
            logger.error(
                "Failed to remove temporary recording at \(tempURL.path(percentEncoded: false), privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            if errorMessage == nil {
                errorMessage = "Failed to clean up temporary recording: \(error.localizedDescription)"
            }
        }
        lastRecordedURL = nil
    }

    private func cleanup() {
        stopLowSpaceMonitor()
        stopCursorSampling()
        stopCaptureSessionObservers()
        stream = nil
        outputURL = nil
        activeOptions = nil
        activeBitrateEstimate = nil
        assetWriter = nil
        videoInput = nil
        audioInputs = []
        audioCaptureSession = nil
        audioOutput = nil
        activeAudioDeviceID = nil
        microphoneAudioSettings = nil
        cameraCaptureSession = nil
        cameraOutput = nil
        activeCameraDeviceID = nil
        hasCountdownCameraPreview = false
        compositor.reset()
        withFrameLock {
            frameState.latestCameraPixelBuffer = nil
            frameState.frameWriter = nil
            frameState.cursorState = .outside
        }
    }

    private func emitWarning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
        warningMessage = message
        onWarning?(message)
    }

    private func startCaptureSessionObservers() {
        stopCaptureSessionObservers()
        let center = NotificationCenter.default

        let disconnectObserver = center.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let device = notification.object as? AVCaptureDevice else { return }
            let uniqueID = device.uniqueID
            let name = device.localizedName
            Task { @MainActor [weak self] in
                self?.handleDeviceDisconnected(uniqueID: uniqueID, localizedName: name)
            }
        }

        let runtimeErrorObserver = center.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let session = notification.object as? AVCaptureSession
            let sessionObjectID = session.map(ObjectIdentifier.init)
            Task { @MainActor [weak self] in
                self?.handleCaptureSessionEvent(sessionObjectID: sessionObjectID, isInterruption: false)
            }
        }

        let interruptedObserver = center.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let session = notification.object as? AVCaptureSession
            let sessionObjectID = session.map(ObjectIdentifier.init)
            Task { @MainActor [weak self] in
                self?.handleCaptureSessionEvent(sessionObjectID: sessionObjectID, isInterruption: true)
            }
        }

        captureObservers = [disconnectObserver, runtimeErrorObserver, interruptedObserver]
    }

    private func stopCaptureSessionObservers() {
        for observer in captureObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        captureObservers.removeAll()
    }

    private func handleDeviceDisconnected(uniqueID: String, localizedName: String) {
        guard isRecording else { return }
        if activeCameraDeviceID == uniqueID {
            handleCameraInterruptedOrDisconnected(
                reason: "\(localizedName) disconnected — continuing without camera overlay."
            )
        }
        if activeAudioDeviceID == uniqueID {
            handleAudioInterruptedOrDisconnected(
                excludingDeviceID: uniqueID,
                disconnectedName: localizedName
            )
        }
    }

    private func handleCaptureSessionEvent(sessionObjectID: ObjectIdentifier?, isInterruption: Bool) {
        guard isRecording, let sessionObjectID else { return }
        if let cameraSession = cameraCaptureSession, ObjectIdentifier(cameraSession) == sessionObjectID {
            let reason =
                isInterruption
                ? "Camera was interrupted — continuing without camera overlay."
                : "Camera encountered an error — continuing without camera overlay."
            handleCameraInterruptedOrDisconnected(reason: reason)
        }
        if let audioSession = audioCaptureSession, ObjectIdentifier(audioSession) == sessionObjectID {
            let excludedID = activeAudioDeviceID
            let name = isInterruption ? "Microphone (interrupted)" : "Microphone"
            handleAudioInterruptedOrDisconnected(excludingDeviceID: excludedID, disconnectedName: name)
        }
    }

    /// Clears any frozen camera pixel buffer immediately and stops the camera
    /// session while allowing the screen recording to continue uninterrupted.
    func handleCameraInterruptedOrDisconnected(reason: String) {
        withFrameLock {
            frameState.latestCameraPixelBuffer = nil
        }
        let session = cameraCaptureSession
        cameraCaptureSession = nil
        cameraOutput = nil
        activeCameraDeviceID = nil
        captureSessionQueue.async {
            session?.stopRunning()
        }
        emitWarning(reason)
    }

    /// Attempts to switch the live audio capture session to the system default
    /// microphone; if unavailable, emits a non-blocking warning and lets the
    /// take continue.
    func handleAudioInterruptedOrDisconnected(
        excludingDeviceID: String?,
        disconnectedName: String
    ) {
        let fallback = fallbackAudioDevice(excludingDeviceID: excludingDeviceID)
        if let session = audioCaptureSession, let fallback {
            let switched = captureSessionQueue.sync { () -> Bool in
                session.beginConfiguration()
                defer { session.commitConfiguration() }
                for input in session.inputs {
                    session.removeInput(input)
                }
                do {
                    let newInput = try AVCaptureDeviceInput(device: fallback)
                    guard session.canAddInput(newInput) else { return false }
                    session.addInput(newInput)
                    return true
                } catch {
                    logger.warning("Failed to switch to fallback microphone: \(error.localizedDescription)")
                    return false
                }
            }
            if switched {
                captureSessionQueue.async {
                    if !session.isRunning {
                        session.startRunning()
                    }
                }
                activeAudioDeviceID = fallback.uniqueID
                emitWarning("\(disconnectedName) disconnected — switched to \(fallback.localizedName).")
                return
            }
        }
        activeAudioDeviceID = nil
        emitWarning("\(disconnectedName) disconnected — microphone audio was lost.")
    }

    private func fallbackAudioDevice(excludingDeviceID: String?) -> AVCaptureDevice? {
        if let defaultDevice = AVCaptureDevice.default(for: .audio),
            defaultDevice.uniqueID != excludingDeviceID
        {
            return defaultDevice
        }
        return settings.availableAudioDevices.first { $0.uniqueID != excludingDeviceID }
    }

    var hasLatestCameraPixelBuffer: Bool {
        withFrameLock { frameState.latestCameraPixelBuffer != nil }
    }

    func setLatestCameraPixelBufferForTesting(_ buffer: CVPixelBuffer?) {
        withFrameLock { frameState.latestCameraPixelBuffer = buffer }
    }

    /// Ends the recording after the stream stopped on its own (recorded window
    /// closed, display disconnected, screen locked).
    private func handleStreamStopped(_ stoppedStream: SCStream, dueTo error: Error) async {
        guard self.stream === stoppedStream else { return }
        let reason = ScreenCaptureErrorTranslator.userMessage(for: error)
        await endRecordingUnexpectedly(
            savedMessage:
                "Recording stopped unexpectedly (\(reason)). The partial recording was saved.",
            discardedMessage: "Recording stopped before any frames were captured: \(reason)",
            stoppingStream: false
        )
    }

    /// Ends a recording that the user did not stop. Frames already written are
    /// finalized into a playable file; the recording is only discarded when
    /// nothing was captured yet.
    /// - Parameter stoppingStream: true when the stream is still running and
    ///   has to be told to stop, false when it already stopped on its own.
    private func endRecordingUnexpectedly(
        savedMessage: String,
        discardedMessage: String,
        stoppingStream: Bool
    ) async {
        guard isRecording, !isStopping else { return }
        isStopping = true
        defer { finishStopping() }

        signalCaptureStop()
        stopLowSpaceMonitor()
        stopCursorSampling()
        stopCaptureSessions()

        if stoppingStream {
            do {
                try await stream?.stopCapture()
            } catch {
                logger.warning("Failed to stop capture during automatic stop: \(error.localizedDescription)")
            }
        }

        let hasCapturedFrames = withFrameLock { frameState.frameWriter?.startTime != nil }
        if hasCapturedFrames {
            await finalizeRecording()
            if lastRecordedURL != nil {
                errorMessage = errorMessage.map { "\(savedMessage)\n\($0)" } ?? savedMessage
            }
        } else {
            assetWriter?.cancelWriting()
            if let outputURL {
                discardTempRecording(outputURL)
            }
            errorMessage = discardedMessage
        }

        cleanup()
        isRecording = false
        isPaused = false
        onUnexpectedStop?()
    }

    /// Polls the destination volume while recording and ends the take before
    /// the writer runs out of room. A writer that fails cannot be finalized,
    /// so stopping early is the only way to keep what has been captured.
    private func startLowSpaceMonitor() {
        stopLowSpaceMonitor()
        let timer = Timer(
            timeInterval: RecordingDiskSpace.checkInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.stopIfSpaceCriticallyLow()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        lowSpaceTimer = timer
    }

    private func stopLowSpaceMonitor() {
        lowSpaceTimer?.invalidate()
        lowSpaceTimer = nil
    }

    /// Samples the pointer on the main actor for both the cursor metadata track
    /// and the optional live click highlight. NSEvent.mouseLocation and
    /// pressedMouseButtons are both free of the Accessibility permission a
    /// global event tap needs.
    private func startCursorSampling(frameRate: Int) {
        stopCursorSampling()
        let interval = 1.0 / Double(max(1, frameRate))
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.sampleCursor()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorTimer = timer
    }

    private func stopCursorSampling() {
        cursorTimer?.invalidate()
        cursorTimer = nil
        withFrameLock { frameState.cursorState = .outside }
    }

    private func sampleCursor() {
        guard isRecording, !isPaused else {
            withFrameLock { frameState.cursorState = .outside }
            return
        }

        let cursorState = currentCursorState()
        withFrameLock { frameState.cursorState = cursorState }
    }

    private func currentCursorState() -> CursorMetadataTrack.CapturedState {
        let pressedButtons = UInt64(NSEvent.pressedMouseButtons)
        guard let bounds = liveRecordingBounds else {
            return CursorMetadataTrack.CapturedState(
                contentPosition: nil,
                pressedButtons: pressedButtons
            )
        }

        // Normalized here; the compositor scales to whatever the frame size is.
        let cursor = NSEvent.mouseLocation
        let point = CursorHighlightLayout.framePoint(
            cursor: cursor,
            bounds: bounds,
            frameWidth: 1,
            frameHeight: 1
        )
        return CursorMetadataTrack.CapturedState(
            contentPosition: point,
            pressedButtons: pressedButtons
        )
    }

    /// Recording bounds that follow a window as it is moved, unlike the
    /// ScreenCaptureKit snapshot taken when recording started.
    private var liveRecordingBounds: CGRect? {
        if recordingMode == .window,
            let windowID = selectedWindow?.windowID,
            let quartz = quartzWindowBounds(windowID: windowID)
        {
            return cocoaRect(fromQuartz: quartz)
        }
        return recordingBounds
    }

    private func stopIfSpaceCriticallyLow() async {
        guard isRecording, !isStopping, let bitrate = activeBitrateEstimate else { return }

        let options = activeOptions ?? RecordingOptions(settings: settings)
        let directory = outputURL?.deletingLastPathComponent() ?? options.outputDirectory
        guard let available = RecordingFileStore.availableCapacity(at: directory),
            RecordingDiskSpace.isCriticallyLow(
                availableBytes: available,
                bitrate: bitrate
            )
        else {
            return
        }

        let reason = RecordingDiskSpace.lowSpaceReason(availableBytes: available)
        logger.warning("Stopping recording early: \(reason, privacy: .public)")
        await endRecordingUnexpectedly(
            savedMessage: "Recording stopped because \(reason). What was captured so far was saved.",
            discardedMessage: "Recording stopped before any frames were captured because \(reason)",
            stoppingStream: true
        )
    }

    private func startCaptureSessions() throws {
        let audioSession = audioCaptureSession
        let cameraSession = cameraCaptureSession
        var failedSources: [String] = []

        captureSessionQueue.sync {
            if let audio = audioSession {
                if !audio.isRunning {
                    audio.startRunning()
                }
                if !audio.isRunning {
                    logger.error("Audio capture session failed to start")
                    failedSources.append("microphone")
                }
            }
            if let camera = cameraSession {
                if !camera.isRunning {
                    camera.startRunning()
                }
                if !camera.isRunning {
                    logger.error("Camera capture session failed to start")
                    failedSources.append("camera")
                }
            }
        }

        if !failedSources.isEmpty {
            throw RecordingSourceError.failedToStart(failedSources)
        }
    }

    private func stopCaptureSessions() {
        let audioSession = audioCaptureSession
        let cameraSession = cameraCaptureSession
        captureSessionQueue.sync {
            audioSession?.stopRunning()
            cameraSession?.stopRunning()
        }
    }

    private func disableCameraCaptureAfterStartFailure() {
        let cameraSession = cameraCaptureSession
        captureSessionQueue.sync {
            cameraSession?.stopRunning()
        }
        cameraCaptureSession = nil
        cameraOutput = nil
        hasCountdownCameraPreview = false
        withFrameLock {
            frameState.latestCameraPixelBuffer = nil
        }
    }

    /// Creates a copy of a pixel buffer to ensure it remains valid independently.
    /// Only works with non-planar formats (e.g., BGRA). Planar formats require per-plane copying.
    private nonisolated func copyPixelBuffer(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        // Only non-planar formats are supported
        guard CVPixelBufferGetPlaneCount(source) == 0 else {
            logger.warning("copyPixelBuffer called with planar format, skipping")
            return nil
        }

        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let pixelFormat = CVPixelBufferGetPixelFormatType(source)

        var destBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            pixelFormat,
            nil,
            &destBuffer
        )

        guard status == kCVReturnSuccess, let dest = destBuffer else {
            logger.warning("Failed to create pixel buffer copy (status: \(status))")
            return nil
        }

        let sourceLock = CVPixelBufferLockBaseAddress(source, .readOnly)
        guard sourceLock == kCVReturnSuccess else {
            logger.warning("Failed to lock source pixel buffer (status: \(sourceLock))")
            return nil
        }
        let destLock = CVPixelBufferLockBaseAddress(dest, [])
        guard destLock == kCVReturnSuccess else {
            logger.warning("Failed to lock destination pixel buffer (status: \(destLock))")
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
            return nil
        }
        defer {
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
            CVPixelBufferUnlockBaseAddress(dest, [])
        }

        guard let srcBase = CVPixelBufferGetBaseAddress(source),
            let destBase = CVPixelBufferGetBaseAddress(dest)
        else {
            logger.warning("Failed to get pixel buffer base address")
            return nil
        }

        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(source)
        let destBytesPerRow = CVPixelBufferGetBytesPerRow(dest)
        let totalBytes = srcBytesPerRow * height

        if srcBytesPerRow == destBytesPerRow {
            // Fast path for identical row layouts
            memcpy(destBase, srcBase, totalBytes)
        } else {
            // Copy row by row to handle different bytesPerRow (padding) between buffers
            let bytesToCopy = min(srcBytesPerRow, destBytesPerRow)
            for row in 0..<height {
                let srcRow = srcBase.advanced(by: row * srcBytesPerRow)
                let destRow = destBase.advanced(by: row * destBytesPerRow)
                memcpy(destRow, srcRow, bytesToCopy)
            }
        }

        return dest
    }

    private nonisolated func handleAppendFailure(
        _ writer: inout FrameWriter,
        context: String,
        reason explicitReason: String? = nil
    ) {
        writer.hasWriteFailure = true
        let sessionID = writer.sessionID
        let reason =
            explicitReason
            ?? writer.assetWriter.error?.localizedDescription
            ?? "Unknown writer error"
        logger.error("\(context, privacy: .public): \(reason, privacy: .public)")
        Task { @MainActor in
            await stopAfterWriteFailure(sessionID: sessionID, context: context, reason: reason)
        }
    }

    /// Tears down a recording whose asset writer can no longer accept samples.
    /// A failed writer cannot be finalized, so the file is discarded and the
    /// session ended instead of silently dropping every subsequent frame while
    /// the UI still claims to be recording.
    func stopAfterWriteFailure(sessionID: UInt64, context: String, reason: String) async {
        guard sessionID == recordingSessionID else { return }
        guard isRecording, !isStopping else {
            errorMessage = "\(context): \(reason)"
            return
        }
        isStopping = true
        defer { finishStopping() }

        signalCaptureStop()
        stopLowSpaceMonitor()
        stopCursorSampling()
        stopCaptureSessions()
        do {
            try await stream?.stopCapture()
        } catch {
            logger.warning("Failed to stop capture after write failure: \(error.localizedDescription)")
        }
        assetWriter?.cancelWriting()
        if let outputURL {
            discardTempRecording(outputURL)
        }
        cleanup()
        isRecording = false
        isPaused = false
        errorMessage = "\(context): \(reason)"
        onUnexpectedStop?()
    }
}

extension ScreenRecorder: SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let stoppedStream = StreamRef(stream: stream)
        Task { @MainActor in
            await handleStreamStopped(stoppedStream.stream, dueTo: error)
        }
    }
}

extension ScreenRecorder: SCStreamOutput {
    nonisolated func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        switch type {
        case .screen:
            handleScreenSampleBuffer(sampleBuffer)
        case .audio:
            autoreleasepool {
                guard sampleBuffer.isValid else { return }
                appendAudioSampleBuffer(sampleBuffer, from: .systemAudio)
            }
        default:
            return
        }
    }

    private nonisolated func handleScreenSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        autoreleasepool {
            guard sampleBuffer.isValid,
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                let statusRaw = attachments.first?[.status] as? Int,
                let status = SCFrameStatus(rawValue: statusRaw),
                status == .complete
            else { return }

            guard let screenBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

            var writerSnapshot: FrameWriter?
            var cameraBuffer: CVPixelBuffer?
            var cameraX: CGFloat = 0
            var cameraY: CGFloat = 0
            var cameraSizeFraction: CGFloat = 0.2
            var pressedCursorPoint: CGPoint?
            var cursorState = CursorMetadataTrack.CapturedState.outside

            var adjustedTime = presentationTime

            withFrameLock {
                guard !frameState.isCaptureStopped else { return }
                guard let writer = frameState.frameWriter else { return }
                guard !writer.hasWriteFailure else { return }
                guard let outputTime = writer.pauses.outputTime(forCaptureTime: presentationTime),
                    writer.lastVideoOutputTime.map({ outputTime > $0 }) ?? true
                else { return }
                adjustedTime = outputTime

                cameraBuffer = frameState.latestCameraPixelBuffer

                guard writer.videoInput.isReadyForMoreMediaData else { return }

                cameraX = frameState.currentCameraX
                cameraY = frameState.currentCameraY
                cameraSizeFraction = frameState.currentCameraSizeFraction
                cursorState = frameState.cursorState
                pressedCursorPoint =
                    writer.highlightClicks && cursorState.pressedButtons != 0
                    ? cursorState.contentPosition
                    : nil
                writerSnapshot = writer
            }

            guard let snapshot = writerSnapshot else { return }

            let bufferSize = CGSize(
                width: CVPixelBufferGetWidth(screenBuffer),
                height: CVPixelBufferGetHeight(screenBuffer)
            )
            let rawContentRect = (attachments.first?[.contentRect] as? NSDictionary)
                .flatMap { CGRect(dictionaryRepresentation: $0) }
            let frameScaleFactor = (attachments.first?[.scaleFactor] as? NSNumber)
                .map { CGFloat($0.doubleValue) }
            let activeContentRect = CaptureContentRectLogic.activeSubRect(
                contentRect: rawContentRect,
                scaleFactor: frameScaleFactor,
                bufferSize: bufferSize
            )

            let cursorPosition = CaptureContentRectLogic.cursorOutputPosition(
                contentPosition: cursorState.contentPosition,
                activeContentRect: activeContentRect,
                bufferSize: bufferSize,
                windowFrame: snapshot.windowFrame
            )

            var frameToWrite = screenBuffer
            var usedCompositedBuffer = false

            let click = pressedCursorPoint.map { normalized in
                FrameCompositor.ClickHighlight(
                    normalized: normalized,
                    diameterFraction: CursorHighlightLayout.diameterFraction
                )
            }

            let cameraOverlay = (snapshot.recordCamera ? cameraBuffer : nil).map { buffer in
                FrameCompositor.CameraOverlay(
                    buffer: buffer,
                    x: cameraX,
                    y: cameraY,
                    sizeFraction: cameraSizeFraction,
                    shape: snapshot.cameraShape,
                    mirrored: snapshot.mirrorCamera,
                    pixelsPerPoint: snapshot.pixelsPerPoint
                )
            }
            if cameraOverlay != nil || snapshot.textOverlay != nil || click != nil || snapshot.windowFrame != nil {
                if let composited = compositor.composite(
                    screenBuffer: screenBuffer,
                    camera: cameraOverlay,
                    text: snapshot.textOverlay,
                    click: click,
                    windowFrame: snapshot.windowFrame,
                    bufferPool: snapshot.bufferPool,
                    activeContentRect: activeContentRect
                ) {
                    frameToWrite = composited
                    usedCompositedBuffer = true
                } else if !FrameFallbackLogic.canAppendRawFrame(
                    hasWindowFrame: snapshot.windowFrame != nil
                ) {
                    withFrameLock {
                        guard !frameState.isCaptureStopped else { return }
                        guard var writer = frameState.frameWriter else { return }
                        guard !writer.hasWriteFailure else { return }
                        handleAppendFailure(
                            &writer,
                            context: "Failed to composite framed window",
                            reason: "The compositor did not produce an output frame"
                        )
                        frameState.frameWriter = writer
                        frameState.isCaptureStopped = true
                    }
                    return
                } else {
                    logger.warning("Frame compositing failed, using screen-only frame")
                }
            }

            withFrameLock {
                guard !frameState.isCaptureStopped else { return }
                guard var writer = frameState.frameWriter else { return }
                guard !writer.hasWriteFailure else { return }
                guard writer.videoInput.isReadyForMoreMediaData else { return }

                let isFirstFrame = writer.startTime == nil
                if isFirstFrame {
                    writer.assetWriter.startSession(atSourceTime: adjustedTime)
                }

                if !writer.adaptor.append(frameToWrite, withPresentationTime: adjustedTime) {
                    let context =
                        usedCompositedBuffer
                        ? "Failed to append composited video frame"
                        : "Failed to append video frame"
                    handleAppendFailure(&writer, context: context)
                    frameState.frameWriter = writer
                    frameState.isCaptureStopped = true
                    return
                }

                if isFirstFrame {
                    writer.startTime = adjustedTime
                }

                guard
                    writer.cursorMetadataWriter.append(
                        position: cursorPosition,
                        pressedButtons: cursorState.pressedButtons,
                        at: adjustedTime
                    )
                else {
                    handleAppendFailure(&writer, context: "Failed to append cursor metadata")
                    frameState.frameWriter = writer
                    frameState.isCaptureStopped = true
                    return
                }

                writer.lastVideoOutputTime = adjustedTime
                frameState.frameWriter = writer
            }
        }
    }
}

extension ScreenRecorder: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        autoreleasepool {
            guard sampleBuffer.isValid else { return }

            if output is AVCaptureVideoDataOutput {
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
                // Copy the pixel buffer to ensure it remains valid after callback returns
                guard let copiedBuffer = copyPixelBuffer(pixelBuffer) else { return }
                let stored = withFrameLock { () -> Bool in
                    guard !frameState.isCaptureStopped else { return false }
                    frameState.latestCameraPixelBuffer = copiedBuffer
                    return true
                }
                guard stored else { return }
            } else if output is AVCaptureAudioDataOutput {
                appendAudioSampleBuffer(sampleBuffer, from: .microphone)
            }
        }
    }

    /// Shifts every timestamp in a sample buffer back by an offset, for the
    /// time spent paused. Returns the original buffer when there is no offset.
    private nonisolated func retimed(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        guard offset != .zero else { return sampleBuffer }

        var count: CMItemCount = 0
        guard
            CMSampleBufferGetSampleTimingInfoArray(
                sampleBuffer,
                entryCount: 0,
                arrayToFill: nil,
                entriesNeededOut: &count
            ) == noErr
        else { return nil }

        var timings = [CMSampleTimingInfo](repeating: .invalid, count: count)
        guard
            CMSampleBufferGetSampleTimingInfoArray(
                sampleBuffer,
                entryCount: count,
                arrayToFill: &timings,
                entriesNeededOut: &count
            ) == noErr
        else { return nil }

        for index in 0..<count {
            timings[index].presentationTimeStamp = CMTimeSubtract(
                timings[index].presentationTimeStamp,
                offset
            )
            if timings[index].decodeTimeStamp.isValid {
                timings[index].decodeTimeStamp = CMTimeSubtract(timings[index].decodeTimeStamp, offset)
            }
        }

        var retimedBuffer: CMSampleBuffer?
        guard
            CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sampleBuffer,
                sampleTimingEntryCount: count,
                sampleTimingArray: &timings,
                sampleBufferOut: &retimedBuffer
            ) == noErr
        else { return nil }

        return retimedBuffer
    }

    /// Appends an audio sample to its source's track. Samples arriving before
    /// the video session starts are dropped so audio never leads the first
    /// frame.
    private nonisolated func appendAudioSampleBuffer(
        _ sampleBuffer: CMSampleBuffer,
        from source: AppSettings.AudioSource
    ) {
        withFrameLock {
            guard var writer = frameState.frameWriter else { return }
            guard !frameState.isCaptureStopped,
                !writer.hasWriteFailure,
                let startTime = writer.startTime,
                let outputTime = writer.pauses.outputTime(
                    forCaptureTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                ),
                let audio = source == .microphone ? writer.microphoneInput : writer.systemAudioInput,
                audio.isReadyForMoreMediaData
            else {
                return
            }

            let lastPresentationTime =
                source == .microphone ? writer.lastMicrophoneOutputTime : writer.lastSystemAudioOutputTime
            let lastOutputEndTime =
                source == .microphone ? writer.lastMicrophoneOutputEndTime : writer.lastSystemAudioOutputEndTime

            guard
                let nextOutputEndTime = AudioSampleTiming.nextOutputEndTime(
                    presentationTime: outputTime,
                    duration: CMSampleBufferGetDuration(sampleBuffer),
                    sessionStartTime: startTime,
                    lastPresentationTime: lastPresentationTime,
                    lastOutputEndTime: lastOutputEndTime
                )
            else {
                return
            }

            // Audio carries its own timestamps, so the pause offset has to be
            // applied to the buffer rather than passed alongside it.
            guard let retimedBuffer = retimed(sampleBuffer, by: writer.pauses.pausedDuration) else {
                logger.warning("Could not retime audio sample for pause offset; dropping it")
                return
            }

            guard audio.append(retimedBuffer) else {
                handleAppendFailure(&writer, context: "Failed to append audio sample")
                frameState.frameWriter = writer
                frameState.isCaptureStopped = true
                return
            }

            if source == .microphone {
                writer.lastMicrophoneOutputTime = outputTime
                writer.lastMicrophoneOutputEndTime = nextOutputEndTime
            } else {
                writer.lastSystemAudioOutputTime = outputTime
                writer.lastSystemAudioOutputEndTime = nextOutputEndTime
            }
            frameState.frameWriter = writer
        }
    }
}
