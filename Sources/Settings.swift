import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ServiceManagement
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel", category: "Settings")

enum SettingsErrorText {
    static let launchAtLoginUpdateFailed = "Failed to update launch at login"
}

enum DeviceFallbackLogic {
    static func disconnectedLabel(savedName: String?, fallbackLabel: String = "Unavailable device") -> String {
        guard let trimmed = savedName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return fallbackLabel
        }
        return "\(trimmed) (Disconnected)"
    }

    static func fallbackWarning(missingName: String?, fallbackName: String, kind: String) -> String {
        let missing: String
        if let trimmed = missingName?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            missing = trimmed
        } else {
            missing = "Saved \(kind)"
        }
        return "\(missing) is disconnected. Using \(fallbackName) instead."
    }
}

enum OutputDirectoryFallbackLogic {
    static func warningMessage(unavailableURL: URL, fallbackURL: URL) -> String {
        let missingName =
            unavailableURL.lastPathComponent.isEmpty
            ? unavailableURL.path(percentEncoded: false)
            : unavailableURL.lastPathComponent
        let fallbackName =
            fallbackURL.lastPathComponent.isEmpty
            ? fallbackURL.path(percentEncoded: false)
            : fallbackURL.lastPathComponent
        return "Configured folder \"\(missingName)\" is unavailable. Saving to \"\(fallbackName)\" instead."
    }
}

struct RecordingProfile: Codable, Equatable, Identifiable {
    let id: String
    var name: String
    var isBuiltIn: Bool

    var videoResolution: AppSettings.VideoResolution
    var frameRate: Int
    var videoCodec: AppSettings.VideoCodec
    var videoQuality: AppSettings.VideoQuality
    var recordAudio: Bool
    var audioSource: AppSettings.AudioSource
    var recordCamera: Bool
    var showCursor: Bool
    var highlightClicks: Bool
    var frameWindowRecordings: Bool
    var countdownDuration: Int

    static let builtInProfiles: [RecordingProfile] = [
        RecordingProfile(
            id: "builtin.default",
            name: "Default",
            isBuiltIn: true,
            videoResolution: .native,
            frameRate: 30,
            videoCodec: .h264,
            videoQuality: .medium,
            recordAudio: false,
            audioSource: .microphone,
            recordCamera: false,
            showCursor: true,
            highlightClicks: true,
            frameWindowRecordings: false,
            countdownDuration: 3
        ),
        RecordingProfile(
            id: "builtin.quick-bug-report",
            name: "Quick Bug Report",
            isBuiltIn: true,
            videoResolution: .p1080,
            frameRate: 30,
            videoCodec: .h264,
            videoQuality: .low,
            recordAudio: true,
            audioSource: .microphone,
            recordCamera: false,
            showCursor: true,
            highlightClicks: true,
            frameWindowRecordings: false,
            countdownDuration: 0
        ),
        RecordingProfile(
            id: "builtin.4k-demo",
            name: "4K Demo",
            isBuiltIn: true,
            videoResolution: .native,
            frameRate: 60,
            videoCodec: .hevc,
            videoQuality: .high,
            recordAudio: true,
            audioSource: .microphoneAndSystemAudio,
            recordCamera: true,
            showCursor: true,
            highlightClicks: true,
            frameWindowRecordings: true,
            countdownDuration: 3
        ),
        RecordingProfile(
            id: "builtin.gif-snippet",
            name: "GIF Snippet",
            isBuiltIn: true,
            videoResolution: .p720,
            frameRate: 30,
            videoCodec: .h264,
            videoQuality: .medium,
            recordAudio: false,
            audioSource: .microphone,
            recordCamera: false,
            showCursor: true,
            highlightClicks: true,
            frameWindowRecordings: false,
            countdownDuration: 0
        ),
    ]
}

enum VideoStorageEstimate {
    static let defaultReferenceSize = CGSize(width: 2560, height: 1440)

    static func estimatedMegabytesPerMinute(
        width: Int,
        height: Int,
        frameRate: Int,
        quality: AppSettings.VideoQuality
    ) -> Double {
        let bitrate = quality.estimatedBitrate(width: width, height: height, frameRate: frameRate)
        let bytesPerSecond = RecordingDiskSpace.bytesPerSecond(bitrate: bitrate)
        return Double(bytesPerSecond) * 60.0 / 1_000_000.0
    }

    static func formattedDuration(seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0m" }
        let totalMinutes = Int((seconds / 60.0).rounded(.down))
        if totalMinutes < 1 {
            return "<1m"
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    static func formattedSummary(
        width: Int,
        height: Int,
        frameRate: Int,
        quality: AppSettings.VideoQuality,
        availableBytes: Int64?
    ) -> String {
        let mbPerMin = estimatedMegabytesPerMinute(
            width: width,
            height: height,
            frameRate: frameRate,
            quality: quality
        )
        let rateText = "~\(max(1, Int(mbPerMin.rounded()))) MB/min"
        guard let availableBytes else { return rateText }
        let bitrate = quality.estimatedBitrate(width: width, height: height, frameRate: frameRate)
        let seconds = RecordingDiskSpace.recordableSeconds(availableBytes: availableBytes, bitrate: bitrate)
        return "\(rateText) · ~\(formattedDuration(seconds: seconds)) fits in free space"
    }

    static func h264CapNote(
        codec: AppSettings.VideoCodec,
        resolution: AppSettings.VideoResolution
    ) -> String? {
        guard codec == .h264, resolution == .native else { return nil }
        return "H.264 caps native output at 4096 × 2304 (4K). Switch to HEVC for 5K/6K displays."
    }
}

enum HotkeyConflictText {
    static func message(shortcut: String, otherAction: String) -> String {
        "\(shortcut) is already used by \(otherAction.lowercased())."
    }
}

enum HotkeyRegistrationText {
    static func message(shortcut: String) -> String {
        "Could not register \(shortcut). It may already be used by macOS or another app."
    }

    static let defaultsMessage =
        "Could not restore the default shortcuts. One may already be used by macOS or another app."
}

enum RecentRecordingsLogic {
    /// Most-recent-first, deduplicated, capped at limit.
    static func updatedPaths(current: [String], adding path: String, limit: Int) -> [String] {
        var paths = current.filter { $0 != path }
        paths.insert(path, at: 0)
        return Array(paths.prefix(limit))
    }

    static func removingPath(_ path: String, from current: [String]) -> [String] {
        current.filter { $0 != path }
    }

    /// Reel once saved these paths percent-encoded, so a stored
    /// "Reel%202026…" that names no file means "Reel 2026…".
    static func storedPath(_ path: String, fileExists: (String) -> Bool) -> String {
        guard !fileExists(path), let decoded = path.removingPercentEncoding else { return path }
        return decoded
    }

    /// Preserves most-recent-first order while decoding legacy percent-encoded
    /// paths, removing duplicates, and capping to `limit`.
    static func normalizedPaths(
        _ stored: [String],
        limit: Int,
        fileExists: (String) -> Bool
    ) -> [String] {
        guard limit > 0 else { return [] }
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(min(stored.count, limit))
        for rawPath in stored {
            let path = storedPath(rawPath, fileExists: fileExists)
            guard seen.insert(path).inserted else { continue }
            result.append(path)
            if result.count == limit {
                break
            }
        }
        return result
    }
}

/// The recording target remembered between launches.
///
/// Windows are identified by owning application and title rather than by
/// CGWindowID, which is only meaningful while that particular window exists.
enum RememberedTarget: Codable, Equatable {
    case display(CGDirectDisplayID)
    case window(bundleID: String, title: String?)
    case region(displayID: CGDirectDisplayID, x: Double, y: Double, width: Double, height: Double)
}

enum RememberedTargetMatching {
    /// Restores a remembered window only when its app and title identify one
    /// current window unambiguously. Falling back to another window from the
    /// same app could silently record unrelated or private content.
    static func bestMatchIndex(
        bundleIDs: [String?],
        titles: [String?],
        wantedBundleID: String,
        wantedTitle: String?
    ) -> Int? {
        let matches = bundleIDs.indices.filter {
            bundleIDs[$0] == wantedBundleID && titles.indices.contains($0) && titles[$0] == wantedTitle
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// String-backed setting whose rawValue is a stable storage key, decoupled
/// from the label shown in the UI so rewording a label never resets stored
/// preferences.
protocol StoredAppSetting: RawRepresentable, CaseIterable where RawValue == String {
    var displayName: String { get }
}

extension StoredAppSetting {
    /// Decodes a persisted value, accepting both the stable rawValue and the
    /// display label because older builds persisted the labels themselves.
    static func fromStored(_ stored: String?) -> Self? {
        guard let stored else { return nil }
        return Self(rawValue: stored) ?? Self.allCases.first { $0.displayName == stored }
    }
}

// MARK: - Key Codes (Carbon virtual key codes)
enum KeyCode {
    static let escape: UInt16 = 53
    static let `return`: UInt16 = 36
    static let tab: UInt16 = 48
    static let space: UInt16 = 49
    static let delete: UInt16 = 51
    static let forwardDelete: UInt16 = 117

    // Letters
    static let a: UInt16 = 0
    static let s: UInt16 = 1
    static let d: UInt16 = 2
    static let f: UInt16 = 3
    static let h: UInt16 = 4
    static let g: UInt16 = 5
    static let z: UInt16 = 6
    static let x: UInt16 = 7
    static let c: UInt16 = 8
    static let v: UInt16 = 9
    static let b: UInt16 = 11
    static let q: UInt16 = 12
    static let w: UInt16 = 13
    static let e: UInt16 = 14
    static let r: UInt16 = 15
    static let y: UInt16 = 16
    static let t: UInt16 = 17
    static let o: UInt16 = 31
    static let u: UInt16 = 32
    static let i: UInt16 = 34
    static let p: UInt16 = 35
    static let l: UInt16 = 37
    static let j: UInt16 = 38
    static let k: UInt16 = 40
    static let n: UInt16 = 45
    static let m: UInt16 = 46

    // Numbers
    static let zero: UInt16 = 29
    static let one: UInt16 = 18
    static let two: UInt16 = 19
    static let three: UInt16 = 20
    static let four: UInt16 = 21
    static let five: UInt16 = 23
    static let six: UInt16 = 22
    static let seven: UInt16 = 26
    static let eight: UInt16 = 28
    static let nine: UInt16 = 25

    // Function keys
    static let f1: UInt16 = 122
    static let f2: UInt16 = 120
    static let f3: UInt16 = 99
    static let f4: UInt16 = 118
    static let f5: UInt16 = 96
    static let f6: UInt16 = 97
    static let f7: UInt16 = 98
    static let f8: UInt16 = 100
    static let f9: UInt16 = 101
    static let f10: UInt16 = 109
    static let f11: UInt16 = 103
    static let f12: UInt16 = 111
}

@MainActor
class AppSettings: ObservableObject {
    static let shared = AppSettings(defaults: .standard)

    private let defaults: UserDefaults
    private var isSyncingLaunchAtLogin = false

    private enum DefaultsKey {
        static let launchAtLogin = "launchAtLogin"
        static let hasShownWelcome = "hasShownWelcome"
        static let showCursor = "showCursor"
        static let highlightClicks = "highlightClicks"
        static let frameWindowRecordings = "frameWindowRecordings"
        static let windowBackground = "windowBackground"
        static let frameRate = "frameRate"
        static let videoQuality = "videoQuality"
        static let videoResolution = "videoResolution"
        static let videoCodec = "videoCodec"
        static let outputDirectory = "outputDirectory"
        static let askWhereToSave = "askWhereToSave"
        static let openFinderAfterRecording = "openFinderAfterRecording"
        static let showPreviewAfterRecording = "showPreviewAfterRecording"
        static let recordingHotkey = "recordingHotkey"
        static let discardHotkey = "discardHotkey"
        static let pauseHotkey = "pauseHotkey"
        static let openPickerHotkey = "openPickerHotkey"
        static let countdownDuration = "countdownDuration"
        static let recordAudio = "recordAudio"
        static let audioSource = "audioSource"
        static let audioDeviceID = "audioDeviceID"
        static let audioDeviceName = "audioDeviceName"
        static let micVolume = "micVolume"
        static let systemAudioVolume = "systemAudioVolume"
        static let keepSeparateAudioTracks = "keepSeparateAudioTracks"
        static let recordCamera = "recordCamera"
        static let cameraDeviceID = "cameraDeviceID"
        static let cameraDeviceName = "cameraDeviceName"
        static let cameraPosition = "cameraPosition"
        static let cameraOverlayNormalizedOrigin = "cameraOverlayNormalizedOrigin"
        static let cameraSize = "cameraSize"
        static let cameraSizeFraction = "cameraSizeFraction"
        static let cameraShape = "cameraShape"
        static let textOverlayEnabled = "textOverlayEnabled"
        static let textOverlayText = "textOverlayText"
        static let textOverlayPosition = "textOverlayPosition"
        static let recentRecordings = "recentRecordings"
        static let playSoundCues = "playSoundCues"
        static let rememberedTarget = "rememberedTarget"
        static let customProfiles = "customProfiles"
    }

    private func persist(_ value: Any?, key: String) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    /// A folder of its own inside Movies, so recordings do not mix with
    /// everything else there. Created with the first recording.
    static func defaultOutputDirectory() -> URL {
        let movies =
            FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
        return movies.appendingPathComponent("Reel", isDirectory: true)
    }

    private nonisolated static func isWritableDirectory(_ url: URL) -> Bool {
        if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false), isDirectory: &isDirectory),
                isDirectory.boolValue
            else {
                return false
            }
            return FileManager.default.isWritableFile(atPath: url.path(percentEncoded: false))
        }

        let parent = url.deletingLastPathComponent()
        guard parent.path != "/" && parent.path != url.path else {
            return false
        }
        return FileManager.default.fileExists(atPath: parent.path(percentEncoded: false))
            && FileManager.default.isWritableFile(atPath: parent.path(percentEncoded: false))
    }

    @Published var launchAtLogin: Bool {
        didSet {
            persist(launchAtLogin, key: DefaultsKey.launchAtLogin)
            if !isSyncingLaunchAtLogin {
                updateLaunchAtLogin()
            }
        }
    }

    @Published var launchAtLoginError: String?

    @Published var hasShownWelcome: Bool {
        didSet { persist(hasShownWelcome, key: DefaultsKey.hasShownWelcome) }
    }

    @Published var showCursor: Bool {
        didSet { persist(showCursor, key: DefaultsKey.showCursor) }
    }

    /// Marks where the pointer is pressed, so viewers can see clicks and
    /// drags that the cursor alone does not convey.
    @Published var highlightClicks: Bool {
        didSet { persist(highlightClicks, key: DefaultsKey.highlightClicks) }
    }

    /// Draws window recordings inset on a background with rounded corners and
    /// a shadow, rather than as a bare rectangle of window pixels.
    @Published var frameWindowRecordings: Bool {
        didSet { persist(frameWindowRecordings, key: DefaultsKey.frameWindowRecordings) }
    }

    @Published var windowBackground: WindowBackground {
        didSet { persist(windowBackground.rawValue, key: DefaultsKey.windowBackground) }
    }

    @Published var frameRate: Int {
        didSet {
            let sanitized = Self.sanitizedFrameRate(frameRate)
            if sanitized != frameRate {
                frameRate = sanitized
                return
            }
            persist(frameRate, key: DefaultsKey.frameRate)
        }
    }

    @Published var videoQuality: VideoQuality {
        didSet { persist(videoQuality.rawValue, key: DefaultsKey.videoQuality) }
    }

    @Published var videoResolution: VideoResolution {
        didSet { persist(videoResolution.rawValue, key: DefaultsKey.videoResolution) }
    }

    @Published var videoCodec: VideoCodec {
        didSet { persist(videoCodec.rawValue, key: DefaultsKey.videoCodec) }
    }

    @Published var outputDirectory: URL {
        didSet {
            unavailableOutputDirectory = nil
            persist(outputDirectory.path(percentEncoded: false), key: DefaultsKey.outputDirectory)
        }
    }

    /// Non-nil when the user's persisted custom output directory was
    /// unavailable (for example, an unmounted external drive) so the in-memory
    /// fallback can be shown without overwriting UserDefaults.
    @Published private(set) var unavailableOutputDirectory: URL?

    var outputDirectoryFallbackWarning: String? {
        effectiveOutputDirectory().fallbackWarning
    }

    /// Resolves the directory to write to right now. If the user's configured
    /// folder is unavailable, falls back to `~/Movies/Reel` without mutating
    /// UserDefaults and returns a human-readable warning.
    func effectiveOutputDirectory(
        isWritable: (URL) -> Bool = AppSettings.isWritableDirectory
    ) -> (url: URL, fallbackWarning: String?) {
        let fallback = Self.defaultOutputDirectory()
        if let unavailable = unavailableOutputDirectory {
            if isWritable(unavailable) {
                return (unavailable, nil)
            }
            return (
                fallback,
                OutputDirectoryFallbackLogic.warningMessage(
                    unavailableURL: unavailable,
                    fallbackURL: fallback
                )
            )
        }
        if isWritable(outputDirectory) {
            return (outputDirectory, nil)
        }
        return (
            fallback,
            OutputDirectoryFallbackLogic.warningMessage(
                unavailableURL: outputDirectory,
                fallbackURL: fallback
            )
        )
    }

    func resetOutputDirectoryToDefault() {
        outputDirectory = Self.defaultOutputDirectory()
    }

    @Published var askWhereToSave: Bool {
        didSet { persist(askWhereToSave, key: DefaultsKey.askWhereToSave) }
    }

    @Published var openFinderAfterRecording: Bool {
        didSet { persist(openFinderAfterRecording, key: DefaultsKey.openFinderAfterRecording) }
    }

    @Published var showPreviewAfterRecording: Bool {
        didSet { persist(showPreviewAfterRecording, key: DefaultsKey.showPreviewAfterRecording) }
    }

    /// Start and stop cues are played through the speakers, so anyone
    /// recording narration over a live microphone will want them off.
    @Published var playSoundCues: Bool {
        didSet { persist(playSoundCues, key: DefaultsKey.playSoundCues) }
    }

    static let hotkeyChangedNotification = Notification.Name("AppSettingsHotkeyChanged")

    /// Nil when the user turned the shortcut off.
    @Published var recordingHotkey: HotkeyCombo? {
        didSet {
            persistHotkey(recordingHotkey, key: DefaultsKey.recordingHotkey)
        }
    }

    /// Ends a take and throws the file away, for a flubbed demo.
    @Published var discardHotkey: HotkeyCombo? {
        didSet {
            persistHotkey(discardHotkey, key: DefaultsKey.discardHotkey)
        }
    }

    /// Pauses or resumes without ending the take.
    @Published var pauseHotkey: HotkeyCombo? {
        didSet {
            persistHotkey(pauseHotkey, key: DefaultsKey.pauseHotkey)
        }
    }

    /// Optional global shortcut to open the recording picker dialog (off by default).
    @Published var openPickerHotkey: HotkeyCombo? {
        didSet {
            persistHotkey(openPickerHotkey, key: DefaultsKey.openPickerHotkey)
        }
    }

    /// Non-nil when a shortcut conflicts or cannot be registered globally.
    @Published var hotkeyError: String?

    func hotkey(for action: HotkeyAction) -> HotkeyCombo? {
        switch action {
        case .toggleRecording: return recordingHotkey
        case .discardRecording: return discardHotkey
        case .pauseRecording: return pauseHotkey
        case .openRecordingPicker: return openPickerHotkey
        }
    }

    var usesDefaultHotkeys: Bool {
        HotkeyAction.allCases.allSatisfy { hotkey(for: $0) == $0.defaultCombo }
    }

    /// Assigns a shortcut, or turns it off when `combo` is nil, refusing
    /// combinations already taken by another action rather than letting the
    /// second registration fail silently.
    func setHotkey(
        _ combo: HotkeyCombo?,
        for action: HotkeyAction,
        register: (HotkeyCombo?, HotkeyAction) -> Bool = {
            HotkeyManager.shared.updateHotkey($0, for: $1)
        }
    ) {
        if let combo,
            let conflict = HotkeyAction.allCases.first(where: { $0 != action && hotkey(for: $0) == combo })
        {
            hotkeyError = HotkeyConflictText.message(
                shortcut: combo.displayString,
                otherAction: conflict.displayName
            )
            return
        }

        guard register(combo, action) else {
            hotkeyError = combo.map { HotkeyRegistrationText.message(shortcut: $0.displayString) }
            return
        }

        hotkeyError = nil
        switch action {
        case .toggleRecording: recordingHotkey = combo
        case .discardRecording: discardHotkey = combo
        case .pauseRecording: pauseHotkey = combo
        case .openRecordingPicker: openPickerHotkey = combo
        }
    }

    func resetHotkeys(
        register: ([HotkeyAction: HotkeyCombo]) -> Bool = {
            HotkeyManager.shared.updateHotkeys($0)
        }
    ) {
        let defaults = Dictionary(
            uniqueKeysWithValues: HotkeyAction.allCases.compactMap { action in
                action.defaultCombo.map { (action, $0) }
            }
        )
        guard register(defaults) else {
            hotkeyError = HotkeyRegistrationText.defaultsMessage
            return
        }

        recordingHotkey = HotkeyAction.toggleRecording.defaultCombo
        discardHotkey = HotkeyAction.discardRecording.defaultCombo
        pauseHotkey = HotkeyAction.pauseRecording.defaultCombo
        openPickerHotkey = HotkeyAction.openRecordingPicker.defaultCombo
        hotkeyError = nil
    }

    /// Writes JSON null for a shortcut that was turned off, so loading can
    /// tell it apart from one that was never set.
    private func persistHotkey(_ combo: HotkeyCombo?, key: String) {
        do {
            let data = try JSONEncoder().encode(combo)
            defaults.set(data, forKey: key)
        } catch {
            logger.warning("Failed to persist \(key): \(error.localizedDescription)")
        }
        NotificationCenter.default.post(name: Self.hotkeyChangedNotification, object: nil)
    }

    @Published var countdownDuration: Int {
        didSet {
            let sanitized = Self.sanitizedCountdownDuration(countdownDuration)
            if sanitized != countdownDuration {
                countdownDuration = sanitized
                return
            }
            persist(countdownDuration, key: DefaultsKey.countdownDuration)
        }
    }

    @Published var recordAudio: Bool {
        didSet { persist(recordAudio, key: DefaultsKey.recordAudio) }
    }

    @Published var audioSource: AudioSource {
        didSet { persist(audioSource.rawValue, key: DefaultsKey.audioSource) }
    }

    @Published var audioDeviceID: String? {
        didSet {
            persist(audioDeviceID, key: DefaultsKey.audioDeviceID)
            if let audioDeviceID {
                if let device = availableAudioDevices.first(where: { $0.uniqueID == audioDeviceID }) {
                    audioDeviceName = device.localizedName
                }
            } else {
                audioDeviceName = nil
            }
        }
    }

    @Published var audioDeviceName: String? {
        didSet { persist(audioDeviceName, key: DefaultsKey.audioDeviceName) }
    }

    static func sanitizedAudioVolume(_ volume: Double) -> Double {
        guard volume.isFinite else { return 1.0 }
        return min(max(volume, 0.0), 2.0)
    }

    /// Relative gain (0.0...2.0, default 1.0) applied to the microphone track
    /// when mixing dual-source audio into a single track.
    @Published var micVolume: Double {
        didSet {
            let sanitized = Self.sanitizedAudioVolume(micVolume)
            if sanitized != micVolume {
                micVolume = sanitized
                return
            }
            persist(micVolume, key: DefaultsKey.micVolume)
        }
    }

    /// Relative gain (0.0...2.0, default 1.0) applied to the system audio track
    /// when mixing dual-source audio into a single track.
    @Published var systemAudioVolume: Double {
        didSet {
            let sanitized = Self.sanitizedAudioVolume(systemAudioVolume)
            if sanitized != systemAudioVolume {
                systemAudioVolume = sanitized
                return
            }
            persist(systemAudioVolume, key: DefaultsKey.systemAudioVolume)
        }
    }

    /// When true, dual-source recordings keep microphone and system audio on
    /// separate MP4 tracks instead of mixing them down after recording.
    @Published var keepSeparateAudioTracks: Bool {
        didSet { persist(keepSeparateAudioTracks, key: DefaultsKey.keepSeparateAudioTracks) }
    }

    @Published var recordCamera: Bool {
        didSet { persist(recordCamera, key: DefaultsKey.recordCamera) }
    }

    @Published var cameraDeviceID: String? {
        didSet {
            persist(cameraDeviceID, key: DefaultsKey.cameraDeviceID)
            if let cameraDeviceID {
                if let device = availableCameras.first(where: { $0.uniqueID == cameraDeviceID }) {
                    cameraDeviceName = device.localizedName
                }
            } else {
                cameraDeviceName = nil
            }
        }
    }

    @Published var cameraDeviceName: String? {
        didSet { persist(cameraDeviceName, key: DefaultsKey.cameraDeviceName) }
    }

    @Published var cameraPosition: CameraOverlayPosition {
        didSet {
            persist(cameraPosition.rawValue, key: DefaultsKey.cameraPosition)
            if cameraOverlayNormalizedOrigin != nil {
                cameraOverlayNormalizedOrigin = nil
            }
        }
    }

    /// Custom normalized (0...1, bottom-left origin) position persisted when
    /// the user drags the camera overlay away from a corner preset. Cleared
    /// when the user picks a corner preset in Settings.
    @Published var cameraOverlayNormalizedOrigin: CGPoint? {
        didSet {
            guard let origin = cameraOverlayNormalizedOrigin else {
                defaults.removeObject(forKey: DefaultsKey.cameraOverlayNormalizedOrigin)
                return
            }
            let sanitized = Self.sanitizedNormalizedOrigin(origin)
            if sanitized != origin {
                cameraOverlayNormalizedOrigin = sanitized
                return
            }
            defaults.set([Double(sanitized.x), Double(sanitized.y)], forKey: DefaultsKey.cameraOverlayNormalizedOrigin)
        }
    }

    static func sanitizedNormalizedOrigin(_ point: CGPoint) -> CGPoint {
        let x = point.x.isFinite ? min(max(point.x, 0), 1) : 1
        let y = point.y.isFinite ? min(max(point.y, 0), 1) : 0
        return CGPoint(x: x, y: y)
    }

    var effectiveCameraNormalizedOrigin: (x: CGFloat, y: CGFloat) {
        if let custom = cameraOverlayNormalizedOrigin {
            return (x: custom.x, y: custom.y)
        }
        return cameraPosition.normalizedCoordinates
    }

    private static func loadNormalizedOrigin(from defaults: UserDefaults) -> CGPoint? {
        guard let values = defaults.array(forKey: DefaultsKey.cameraOverlayNormalizedOrigin) as? [Double],
            values.count == 2,
            values[0].isFinite,
            values[1].isFinite
        else { return nil }
        return sanitizedNormalizedOrigin(CGPoint(x: values[0], y: values[1]))
    }

    /// Camera overlay width as a fraction of the recording width. The single
    /// source of truth for overlay size: the Small/Medium/Large picker writes
    /// preset values here, and live corner-drag resizes persist here too.
    @Published var cameraSizeFraction: CGFloat {
        didSet {
            let sanitized = Self.sanitizedCameraSizeFraction(cameraSizeFraction)
            if sanitized != cameraSizeFraction {
                cameraSizeFraction = sanitized
                return
            }
            persist(Double(cameraSizeFraction), key: DefaultsKey.cameraSizeFraction)
        }
    }

    static func sanitizedCameraSizeFraction(_ fraction: CGFloat) -> CGFloat {
        guard fraction.isFinite else { return CameraOverlaySize.medium.fraction }
        return min(max(fraction, CameraOverlayResizeLogic.minFraction), CameraOverlayResizeLogic.maxFraction)
    }

    /// The preset matching the current fraction, or nil for a custom size
    /// reached by dragging the overlay's corners.
    var cameraSizePreset: CameraOverlaySize? {
        CameraOverlaySize.allCases.first { abs($0.fraction - cameraSizeFraction) < 0.001 }
    }

    @Published var cameraShape: CameraOverlayShape {
        didSet { persist(cameraShape.rawValue, key: DefaultsKey.cameraShape) }
    }

    @Published var textOverlayEnabled: Bool {
        didSet { persist(textOverlayEnabled, key: DefaultsKey.textOverlayEnabled) }
    }

    @Published var textOverlayText: String {
        didSet { persist(textOverlayText, key: DefaultsKey.textOverlayText) }
    }

    @Published var textOverlayPosition: TextOverlayPosition {
        didSet { persist(textOverlayPosition.rawValue, key: DefaultsKey.textOverlayPosition) }
    }

    /// What the last recording captured, so a relaunch does not silently fall
    /// back to the primary display.
    @Published var rememberedTarget: RememberedTarget? {
        didSet {
            guard let rememberedTarget else {
                defaults.removeObject(forKey: DefaultsKey.rememberedTarget)
                return
            }
            do {
                let data = try JSONEncoder().encode(rememberedTarget)
                defaults.set(data, forKey: DefaultsKey.rememberedTarget)
            } catch {
                logger.warning("Failed to persist remembered recording target: \(error.localizedDescription)")
            }
        }
    }

    private static func loadRememberedTarget(from defaults: UserDefaults) -> RememberedTarget? {
        guard let data = defaults.data(forKey: DefaultsKey.rememberedTarget) else { return nil }
        do {
            return try JSONDecoder().decode(RememberedTarget.self, from: data)
        } catch {
            logger.warning("Failed to decode remembered recording target: \(error.localizedDescription)")
            return nil
        }
    }

    static let maxRecentRecordings = 5

    @Published var recentRecordingPaths: [String] {
        didSet { persist(recentRecordingPaths, key: DefaultsKey.recentRecordings) }
    }

    func noteRecentRecording(_ url: URL) {
        recentRecordingPaths = RecentRecordingsLogic.updatedPaths(
            current: recentRecordingPaths,
            adding: url.path(percentEncoded: false),
            limit: Self.maxRecentRecordings
        )
    }

    func forgetRecentRecording(_ url: URL) {
        recentRecordingPaths = RecentRecordingsLogic.removingPath(
            url.path(percentEncoded: false),
            from: recentRecordingPaths
        )
    }

    /// Recent recordings that still exist on disk.
    var existingRecentRecordings: [URL] {
        recentRecordingPaths
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
    }

    @Published var customProfiles: [RecordingProfile] {
        didSet {
            do {
                let data = try JSONEncoder().encode(customProfiles)
                defaults.set(data, forKey: DefaultsKey.customProfiles)
            } catch {
                logger.warning("Failed to persist custom profiles: \(error.localizedDescription)")
            }
        }
    }

    private static func loadCustomProfiles(from defaults: UserDefaults) -> [RecordingProfile] {
        guard let data = defaults.data(forKey: DefaultsKey.customProfiles) else { return [] }
        do {
            return try JSONDecoder().decode([RecordingProfile].self, from: data)
                .map { profile in
                    var sanitized = profile
                    sanitized.isBuiltIn = false
                    sanitized.frameRate = Self.sanitizedFrameRate(profile.frameRate)
                    sanitized.countdownDuration = Self.sanitizedCountdownDuration(profile.countdownDuration)
                    return sanitized
                }
        } catch {
            logger.warning("Failed to decode custom profiles: \(error.localizedDescription)")
            return []
        }
    }

    var allProfiles: [RecordingProfile] {
        RecordingProfile.builtInProfiles + customProfiles
    }

    /// Returns the first profile whose fields match the current settings, or
    /// nil when the user has customized settings outside any saved preset.
    var matchingProfile: RecordingProfile? {
        allProfiles.first { profile in
            profile.videoResolution == videoResolution
                && profile.frameRate == frameRate
                && profile.videoCodec == videoCodec
                && profile.videoQuality == videoQuality
                && profile.recordAudio == recordAudio
                && profile.audioSource == audioSource
                && profile.recordCamera == recordCamera
                && profile.showCursor == showCursor
                && profile.highlightClicks == highlightClicks
                && profile.frameWindowRecordings == frameWindowRecordings
                && profile.countdownDuration == countdownDuration
        }
    }

    func applyProfile(_ profile: RecordingProfile) {
        videoResolution = profile.videoResolution
        frameRate = profile.frameRate
        videoCodec = profile.videoCodec
        videoQuality = profile.videoQuality
        recordAudio = profile.recordAudio
        audioSource = profile.audioSource
        recordCamera = profile.recordCamera
        showCursor = profile.showCursor
        highlightClicks = profile.highlightClicks
        frameWindowRecordings = profile.frameWindowRecordings
        countdownDuration = profile.countdownDuration
    }

    @discardableResult
    func saveCurrentAsProfile(named rawName: String) -> RecordingProfile? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let existingIndex = customProfiles.firstIndex {
            $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }
        let id = existingIndex.map { customProfiles[$0].id } ?? "custom.\(UUID().uuidString)"
        let profile = RecordingProfile(
            id: id,
            name: trimmed,
            isBuiltIn: false,
            videoResolution: videoResolution,
            frameRate: frameRate,
            videoCodec: videoCodec,
            videoQuality: videoQuality,
            recordAudio: recordAudio,
            audioSource: audioSource,
            recordCamera: recordCamera,
            showCursor: showCursor,
            highlightClicks: highlightClicks,
            frameWindowRecordings: frameWindowRecordings,
            countdownDuration: countdownDuration
        )
        if let existingIndex {
            customProfiles[existingIndex] = profile
        } else {
            customProfiles.append(profile)
        }
        return profile
    }

    func deleteCustomProfile(id: String) {
        customProfiles.removeAll { $0.id == id && !$0.isBuiltIn }
    }

    enum AudioSource: String, StoredAppSetting, Codable {
        case microphone
        case systemAudio
        case microphoneAndSystemAudio

        var displayName: String {
            switch self {
            case .microphone: return "Microphone"
            case .systemAudio: return "System Audio"
            case .microphoneAndSystemAudio: return "Microphone and System Audio"
            }
        }

        var capturesMicrophone: Bool { self != .systemAudio }
        var capturesSystemAudio: Bool { self != .microphone }
    }

    enum CameraOverlayPosition: String, StoredAppSetting {
        case bottomLeft
        case bottomRight
        case topLeft
        case topRight

        var displayName: String {
            switch self {
            case .bottomLeft: return "Bottom Left"
            case .bottomRight: return "Bottom Right"
            case .topLeft: return "Top Left"
            case .topRight: return "Top Right"
            }
        }

        /// Returns normalized (x, y) coordinates for this corner position.
        /// X: 0.0 = left, 1.0 = right
        /// Y: 0.0 = bottom, 1.0 = top (Core Image coordinate system)
        var normalizedCoordinates: (x: CGFloat, y: CGFloat) {
            switch self {
            case .bottomLeft: return (0.0, 0.0)
            case .bottomRight: return (1.0, 0.0)
            case .topLeft: return (0.0, 1.0)
            case .topRight: return (1.0, 1.0)
            }
        }
    }

    enum CameraOverlaySize: String, StoredAppSetting {
        case small
        case medium
        case large

        var displayName: String {
            switch self {
            case .small: return "Small"
            case .medium: return "Medium"
            case .large: return "Large"
            }
        }

        var fraction: CGFloat {
            switch self {
            case .small: return 0.15
            case .medium: return 0.2
            case .large: return 0.25
            }
        }
    }

    enum CameraOverlayShape: String, StoredAppSetting {
        /// Stored as "rectangle", its name before it was called what it is.
        case roundedSquare = "rectangle"
        case circle

        var displayName: String {
            switch self {
            case .roundedSquare: return "Rounded Square"
            case .circle: return "Circle"
            }
        }

        /// Older builds stored the label, which read "Rectangle".
        static func fromStored(_ stored: String?) -> CameraOverlayShape? {
            guard let stored else { return nil }
            if stored == "Rectangle" {
                return .roundedSquare
            }
            return Self(rawValue: stored) ?? allCases.first { $0.displayName == stored }
        }
    }

    enum TextOverlayPosition: String, StoredAppSetting {
        case topLeft
        case top
        case topRight
        case center
        case bottomLeft
        case bottom
        case bottomRight

        var displayName: String {
            switch self {
            case .topLeft: return "Top Left"
            case .top: return "Top Center"
            case .topRight: return "Top Right"
            case .center: return "Center"
            case .bottomLeft: return "Bottom Left"
            case .bottom: return "Bottom Center"
            case .bottomRight: return "Bottom Right"
            }
        }

        /// Older builds persisted the display labels "Top" and "Bottom".
        static func fromStored(_ stored: String?) -> TextOverlayPosition? {
            guard let stored else { return nil }
            switch stored {
            case "Top": return .top
            case "Bottom": return .bottom
            default:
                return Self(rawValue: stored) ?? allCases.first { $0.displayName == stored }
            }
        }
    }

    var activeTextOverlayText: String? {
        guard textOverlayEnabled else { return nil }
        let text = textOverlayText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    var availableAudioDevices: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    var selectedAudioDevice: AVCaptureDevice? {
        guard let id = audioDeviceID else {
            return AVCaptureDevice.default(for: .audio)
        }
        return availableAudioDevices.first { $0.uniqueID == id }
    }

    /// Resolves the microphone to capture, falling back to the system default
    /// with a non-blocking warning when a saved external mic is disconnected.
    func resolvedAudioDevice() -> (device: AVCaptureDevice?, warning: String?) {
        if let selected = selectedAudioDevice {
            return (selected, nil)
        }
        guard audioDeviceID != nil else { return (nil, nil) }
        guard let fallback = AVCaptureDevice.default(for: .audio) else {
            return (nil, nil)
        }
        return (
            fallback,
            DeviceFallbackLogic.fallbackWarning(
                missingName: audioDeviceName,
                fallbackName: fallback.localizedName,
                kind: "microphone"
            )
        )
    }

    var availableCameras: [AVCaptureDevice] {
        // Deployment target is macOS 26, so .deskViewCamera (macOS 13) and
        // .continuityCamera (macOS 14) are always available.
        let deviceTypes: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera, .external, .deskViewCamera, .continuityCamera,
        ]
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        ).devices
    }

    var selectedCamera: AVCaptureDevice? {
        guard let id = cameraDeviceID else {
            return AVCaptureDevice.default(for: .video)
        }
        return availableCameras.first { $0.uniqueID == id }
    }

    /// Resolves the camera to capture, falling back to the system default with
    /// a non-blocking warning when a saved external camera is disconnected.
    func resolvedCameraDevice() -> (device: AVCaptureDevice?, warning: String?) {
        if let selected = selectedCamera {
            return (selected, nil)
        }
        guard cameraDeviceID != nil else { return (nil, nil) }
        guard let fallback = AVCaptureDevice.default(for: .video) else {
            return (nil, nil)
        }
        return (
            fallback,
            DeviceFallbackLogic.fallbackWarning(
                missingName: cameraDeviceName,
                fallbackName: fallback.localizedName,
                kind: "camera"
            )
        )
    }

    enum WindowBackground: String, StoredAppSetting {
        case charcoal
        case slate
        case linen
        case dusk
        case mist

        var displayName: String {
            switch self {
            case .charcoal: return "Charcoal"
            case .slate: return "Slate"
            case .linen: return "Linen"
            case .dusk: return "Dusk (gradient)"
            case .mist: return "Mist (gradient)"
            }
        }

        var fill: FrameCompositor.BackgroundFill {
            switch self {
            case .charcoal:
                return .solid(CIColor(red: 0.11, green: 0.11, blue: 0.13))
            case .slate:
                return .solid(CIColor(red: 0.20, green: 0.25, blue: 0.33))
            case .linen:
                return .solid(CIColor(red: 0.93, green: 0.91, blue: 0.87))
            case .dusk:
                return .linearGradient(
                    from: CIColor(red: 0.13, green: 0.11, blue: 0.28),
                    to: CIColor(red: 0.45, green: 0.24, blue: 0.44)
                )
            case .mist:
                return .linearGradient(
                    from: CIColor(red: 0.85, green: 0.89, blue: 0.93),
                    to: CIColor(red: 0.68, green: 0.75, blue: 0.84)
                )
            }
        }
    }

    enum VideoCodec: String, StoredAppSetting, Codable {
        case h264
        case hevc

        var displayName: String {
            switch self {
            case .h264: return "H.264 (most compatible)"
            case .hevc: return "HEVC (smaller files)"
            }
        }

        var avCodec: AVVideoCodecType {
            switch self {
            case .h264: return .h264
            case .hevc: return .hevc
            }
        }

        /// Only H.264 gets an explicit profile level; HEVC is left to pick its
        /// own, since the H.264 constant is not a valid value for it.
        var profileLevel: String? {
            switch self {
            case .h264: return AVVideoProfileLevelH264HighAutoLevel
            case .hevc: return nil
            }
        }

        /// Conservative dimension ceiling for broad AVAssetWriter
        /// compatibility. HEVC handles considerably larger frames than H.264.
        var maxDimensions: CGSize {
            switch self {
            case .h264: return CGSize(width: 4096, height: 2304)
            case .hevc: return CGSize(width: 8192, height: 4320)
            }
        }
    }

    /// Caps the recorded height. A Retina display captured natively produces
    /// an unusually large, oddly sized file; most demos are shown at 1080p or
    /// less, and the smaller frame is cheaper to encode as well.
    enum VideoResolution: String, StoredAppSetting, Codable {
        case p720
        case p1080
        case p1440
        case native

        var displayName: String {
            switch self {
            case .p720: return "720p"
            case .p1080: return "1080p"
            case .p1440: return "1440p"
            case .native: return "Native (full detail)"
            }
        }

        /// Maximum output height in pixels, or nil to keep the source size.
        var maxHeight: CGFloat? {
            switch self {
            case .p720: return 720
            case .p1080: return 1080
            case .p1440: return 1440
            case .native: return nil
            }
        }
    }

    /// Named for what each level produces. The encoder targets a quality
    /// rather than a bitrate, so file size follows the frame size and how
    /// much changes on screen.
    enum VideoQuality: String, StoredAppSetting, Codable {
        case low
        case medium
        case high
        case maximum

        var displayName: String {
            switch self {
            case .low: return "Smaller file"
            case .medium: return "Balanced"
            case .high: return "High"
            case .maximum: return "Best"
            }
        }

        /// AVVideoQualityKey value. Balanced matches what the old fixed
        /// 10 Mbps produced on a Retina display.
        var encoderQuality: Double {
            switch self {
            case .low: return 0.5
            case .medium: return 0.75
            case .high: return 0.85
            case .maximum: return 0.95
            }
        }

        /// About twice what scrolling text needs at this quality, so disk
        /// space checks err toward stopping early.
        private var estimatedBitsPerPixel: Double {
            switch self {
            case .low: return 0.08
            case .medium: return 0.12
            case .high: return 0.17
            case .maximum: return 0.3
            }
        }

        /// A generous bitrate estimate for planning disk space, and the
        /// bitrate given to an encoder that cannot target a quality.
        func estimatedBitrate(width: Int, height: Int, frameRate: Int) -> Int {
            Int((Double(max(0, width) * max(0, height) * max(0, frameRate)) * estimatedBitsPerPixel).rounded())
        }

        /// Older builds stored labels that named a fixed bitrate.
        static func fromStored(_ stored: String?) -> VideoQuality? {
            guard let stored else { return nil }
            let legacyLabels: [String: VideoQuality] = [
                "Low (5 Mbps)": .low,
                "Medium (10 Mbps)": .medium,
                "High (20 Mbps)": .high,
                "Maximum (50 Mbps)": .maximum,
            ]
            return Self(rawValue: stored) ?? legacyLabels[stored] ?? allCases.first { $0.displayName == stored }
        }
    }

    static let supportedFrameRates = [30, 60]

    /// 0 disables the countdown entirely.
    static let supportedCountdownDurations = [0, 3, 5, 10]

    static func sanitizedCountdownDuration(_ duration: Int) -> Int {
        supportedCountdownDurations.contains(duration) ? duration : 3
    }

    static let defaultFrameRate = 30

    static func sanitizedFrameRate(_ frameRate: Int) -> Int {
        guard frameRate > 0 else { return defaultFrameRate }
        if supportedFrameRates.contains(frameRate) { return frameRate }

        let closest = supportedFrameRates.min(by: { abs($0 - frameRate) < abs($1 - frameRate) }) ?? defaultFrameRate
        return closest
    }

    struct HotkeyCombo: Codable, Hashable {
        var keyCode: UInt16
        var modifiers: UInt32

        // Device-independent modifier mask (works for both NSEvent and CGEvent)
        static let modifierMask: UInt32 = 0x1E0000  // Cmd|Opt|Ctrl|Shift
        private static let nonShiftModifierMask: UInt32 = 0x1C0000  // Cmd|Opt|Ctrl

        static let `default` = HotkeyCombo(keyCode: 15, modifiers: 0x120000)  // Cmd+Shift+R
        static let discardDefault = HotkeyCombo(keyCode: 15, modifiers: 0x1A0000)  // Cmd+Opt+Shift+R
        static let pauseDefault = HotkeyCombo(keyCode: 35, modifiers: 0x120000)  // Cmd+Shift+P

        var isUsableGlobalShortcut: Bool {
            Self.keyCodeNames[keyCode] != nil && modifiers & Self.nonShiftModifierMask != 0
        }

        var displayString: String {
            var parts: [String] = []
            if modifiers & 0x40000 != 0 { parts.append("⌃") }  // Control
            if modifiers & 0x80000 != 0 { parts.append("⌥") }  // Option
            if modifiers & 0x20000 != 0 { parts.append("⇧") }  // Shift
            if modifiers & 0x100000 != 0 { parts.append("⌘") }  // Command

            let keyString = keyCodeToString(keyCode)
            parts.append(keyString)
            return parts.joined()
        }

        static let keyCodeNames: [UInt16: String] = [
            // Letters
            KeyCode.a: "A", KeyCode.b: "B", KeyCode.c: "C", KeyCode.d: "D",
            KeyCode.e: "E", KeyCode.f: "F", KeyCode.g: "G", KeyCode.h: "H",
            KeyCode.i: "I", KeyCode.j: "J", KeyCode.k: "K", KeyCode.l: "L",
            KeyCode.m: "M", KeyCode.n: "N", KeyCode.o: "O", KeyCode.p: "P",
            KeyCode.q: "Q", KeyCode.r: "R", KeyCode.s: "S", KeyCode.t: "T",
            KeyCode.u: "U", KeyCode.v: "V", KeyCode.w: "W", KeyCode.x: "X",
            KeyCode.y: "Y", KeyCode.z: "Z",
            // Numbers
            KeyCode.zero: "0", KeyCode.one: "1", KeyCode.two: "2",
            KeyCode.three: "3", KeyCode.four: "4", KeyCode.five: "5",
            KeyCode.six: "6", KeyCode.seven: "7", KeyCode.eight: "8",
            KeyCode.nine: "9",
            // Function keys
            KeyCode.f1: "F1", KeyCode.f2: "F2", KeyCode.f3: "F3",
            KeyCode.f4: "F4", KeyCode.f5: "F5", KeyCode.f6: "F6",
            KeyCode.f7: "F7", KeyCode.f8: "F8", KeyCode.f9: "F9",
            KeyCode.f10: "F10", KeyCode.f11: "F11", KeyCode.f12: "F12",
            // Special keys
            KeyCode.space: "Space", KeyCode.return: "↩", KeyCode.tab: "⇥",
            KeyCode.delete: "⌫", KeyCode.forwardDelete: "⌦", KeyCode.escape: "⎋",
        ]

        private func keyCodeToString(_ keyCode: UInt16) -> String {
            Self.keyCodeNames[keyCode] ?? "Key \(keyCode)"
        }
    }

    static func loadHotkey(
        from defaults: UserDefaults,
        key: String,
        fallback: HotkeyCombo?
    ) -> HotkeyCombo? {
        if let data = defaults.data(forKey: key) {
            do {
                guard let combo = try JSONDecoder().decode(HotkeyCombo?.self, from: data) else {
                    return nil
                }
                // Migrate old broken default modifier value (0x180500) to new correct value (0x120000)
                // Old value masked to 0x100000 (Cmd only), new value masks to 0x120000 (Cmd+Shift)
                if combo.keyCode == HotkeyCombo.default.keyCode && combo.modifiers == 0x180500 {
                    logger.info("Migrating hotkey from old modifier format")
                    return fallback
                }
                guard combo.isUsableGlobalShortcut else {
                    logger.warning(
                        "Stored hotkey \(key) is not suitable for a global shortcut; falling back to default")
                    return fallback
                }
                return combo
            } catch {
                logger.warning("Failed to decode stored hotkey \(key): \(error.localizedDescription)")
            }
        }

        return fallback
    }

    static func deduplicatedHotkeys(_ loaded: [HotkeyAction: HotkeyCombo?]) -> [HotkeyAction: HotkeyCombo?] {
        var resolved: [HotkeyAction: HotkeyCombo?] = [:]
        var used: Set<HotkeyCombo> = []

        for action in HotkeyAction.allCases {
            guard let combo = loaded[action] ?? nil else {
                resolved[action] = nil
                continue
            }
            if used.insert(combo).inserted {
                resolved[action] = combo
            } else if let defaultCombo = action.defaultCombo, used.insert(defaultCombo).inserted {
                logger.warning(
                    "Stored hotkey for \(action.displayName) collided with another action; falling back to default")
                resolved[action] = defaultCombo
            } else {
                logger.warning(
                    "Stored hotkey and default for \(action.displayName) collided with another action; turning off")
                resolved[action] = nil
            }
        }

        return resolved
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults

        self.launchAtLogin = defaults.bool(forKey: DefaultsKey.launchAtLogin)
        self.hasShownWelcome = defaults.bool(forKey: DefaultsKey.hasShownWelcome)
        self.showCursor = defaults.object(forKey: DefaultsKey.showCursor) as? Bool ?? true
        self.highlightClicks = defaults.object(forKey: DefaultsKey.highlightClicks) as? Bool ?? true
        self.frameWindowRecordings = defaults.bool(forKey: DefaultsKey.frameWindowRecordings)
        self.windowBackground =
            WindowBackground.fromStored(defaults.string(forKey: DefaultsKey.windowBackground)) ?? .charcoal
        self.frameRate = Self.sanitizedFrameRate(
            defaults.object(forKey: DefaultsKey.frameRate) as? Int ?? Self.defaultFrameRate)
        self.videoQuality = VideoQuality.fromStored(defaults.string(forKey: DefaultsKey.videoQuality)) ?? .medium
        self.videoResolution =
            VideoResolution.fromStored(defaults.string(forKey: DefaultsKey.videoResolution)) ?? .native
        self.videoCodec = VideoCodec.fromStored(defaults.string(forKey: DefaultsKey.videoCodec)) ?? .h264
        self.openFinderAfterRecording = defaults.object(forKey: DefaultsKey.openFinderAfterRecording) as? Bool ?? true
        self.showPreviewAfterRecording = defaults.object(forKey: DefaultsKey.showPreviewAfterRecording) as? Bool ?? true
        self.playSoundCues = defaults.object(forKey: DefaultsKey.playSoundCues) as? Bool ?? true

        if let path = defaults.string(forKey: DefaultsKey.outputDirectory) {
            let candidate = URL(fileURLWithPath: path, isDirectory: true)
            if Self.isWritableDirectory(candidate) {
                self.outputDirectory = candidate
                self.unavailableOutputDirectory = nil
            } else {
                logger.warning("Stored outputDirectory is currently unwritable, using default in memory: \(path)")
                self.outputDirectory = Self.defaultOutputDirectory()
                self.unavailableOutputDirectory = candidate
            }
        } else {
            self.outputDirectory = Self.defaultOutputDirectory()
            self.unavailableOutputDirectory = nil
        }

        self.askWhereToSave = defaults.bool(forKey: DefaultsKey.askWhereToSave)

        let loadedHotkeys: [HotkeyAction: HotkeyCombo?] = [
            .toggleRecording: Self.loadHotkey(
                from: defaults,
                key: DefaultsKey.recordingHotkey,
                fallback: .default
            ),
            .discardRecording: Self.loadHotkey(
                from: defaults,
                key: DefaultsKey.discardHotkey,
                fallback: .discardDefault
            ),
            .pauseRecording: Self.loadHotkey(
                from: defaults,
                key: DefaultsKey.pauseHotkey,
                fallback: .pauseDefault
            ),
            .openRecordingPicker: Self.loadHotkey(
                from: defaults,
                key: DefaultsKey.openPickerHotkey,
                fallback: nil
            ),
        ]
        let resolvedHotkeys = Self.deduplicatedHotkeys(loadedHotkeys)
        self.recordingHotkey = resolvedHotkeys[.toggleRecording] ?? nil
        self.discardHotkey = resolvedHotkeys[.discardRecording] ?? nil
        self.pauseHotkey = resolvedHotkeys[.pauseRecording] ?? nil
        self.openPickerHotkey = resolvedHotkeys[.openRecordingPicker] ?? nil

        self.countdownDuration = Self.sanitizedCountdownDuration(
            defaults.object(forKey: DefaultsKey.countdownDuration) as? Int ?? 3
        )

        self.recordAudio = defaults.bool(forKey: DefaultsKey.recordAudio)
        self.audioSource = AudioSource.fromStored(defaults.string(forKey: DefaultsKey.audioSource)) ?? .microphone
        self.audioDeviceID = defaults.string(forKey: DefaultsKey.audioDeviceID)
        self.audioDeviceName = defaults.string(forKey: DefaultsKey.audioDeviceName)
        self.micVolume = Self.sanitizedAudioVolume(defaults.object(forKey: DefaultsKey.micVolume) as? Double ?? 1.0)
        self.systemAudioVolume = Self.sanitizedAudioVolume(
            defaults.object(forKey: DefaultsKey.systemAudioVolume) as? Double ?? 1.0
        )
        self.keepSeparateAudioTracks = defaults.bool(forKey: DefaultsKey.keepSeparateAudioTracks)

        self.recordCamera = defaults.bool(forKey: DefaultsKey.recordCamera)
        self.cameraDeviceID = defaults.string(forKey: DefaultsKey.cameraDeviceID)
        self.cameraDeviceName = defaults.string(forKey: DefaultsKey.cameraDeviceName)
        self.cameraPosition =
            CameraOverlayPosition.fromStored(defaults.string(forKey: DefaultsKey.cameraPosition)) ?? .bottomRight
        self.cameraOverlayNormalizedOrigin = Self.loadNormalizedOrigin(from: defaults)
        if let storedFraction = defaults.object(forKey: DefaultsKey.cameraSizeFraction) as? Double {
            self.cameraSizeFraction = Self.sanitizedCameraSizeFraction(storedFraction)
        } else {
            // Migrate from the legacy Small/Medium/Large preset key.
            let legacyPreset = CameraOverlaySize.fromStored(defaults.string(forKey: DefaultsKey.cameraSize)) ?? .medium
            self.cameraSizeFraction = legacyPreset.fraction
        }
        self.cameraShape = CameraOverlayShape.fromStored(defaults.string(forKey: DefaultsKey.cameraShape)) ?? .circle

        self.textOverlayEnabled = defaults.bool(forKey: DefaultsKey.textOverlayEnabled)
        self.textOverlayText = defaults.string(forKey: DefaultsKey.textOverlayText) ?? ""
        self.textOverlayPosition =
            TextOverlayPosition.fromStored(defaults.string(forKey: DefaultsKey.textOverlayPosition)) ?? .bottomRight

        self.recentRecordingPaths = RecentRecordingsLogic.normalizedPaths(
            defaults.stringArray(forKey: DefaultsKey.recentRecordings) ?? [],
            limit: Self.maxRecentRecordings,
            fileExists: FileManager.default.fileExists(atPath:)
        )
        self.rememberedTarget = Self.loadRememberedTarget(from: defaults)
        self.customProfiles = Self.loadCustomProfiles(from: defaults)
    }

    private func updateLaunchAtLogin() {
        launchAtLoginError = nil
        do {
            if launchAtLogin {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            logger.error("Failed to update launch at login: \(error)")
            launchAtLoginError = SettingsErrorText.launchAtLoginUpdateFailed
            isSyncingLaunchAtLogin = true
            launchAtLogin = SMAppService.mainApp.status == .enabled
            isSyncingLaunchAtLogin = false
        }
    }

    func checkLaunchAtLoginStatus() {
        launchAtLoginError = nil
        let isEnabled = SMAppService.mainApp.status == .enabled
        // Only update if different, and skip the registration call since we're just syncing state
        if launchAtLogin != isEnabled {
            isSyncingLaunchAtLogin = true
            launchAtLogin = isEnabled
            isSyncingLaunchAtLogin = false
        }
    }
}
