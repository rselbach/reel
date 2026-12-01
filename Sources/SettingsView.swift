import AVFoundation
import AppKit
import SwiftUI
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel", category: "SettingsView")

/// Shared live runtime status observed by Settings panes so changes made
/// mid-recording display a banner, pause microphone metering, and badge
/// shortcuts that failed global registration.
@MainActor
final class SettingsRuntimeState: ObservableObject {
    static let shared = SettingsRuntimeState()

    @Published var isRecording = false
    @Published var failedHotkeyActions: Set<HotkeyAction> = []
}

enum SettingsText {
    static let launchAtLogin = "Launch at login"
    static let saving = "Saving"
    static let saveRecordingsTo = "Save recordings to"
    static let askEachTime = "Ask each time"
    static let fixedFolder = "Fixed folder"
    static let outputFolder = "Folder"
    static let fallbackFolder = "Fallback folder"
    static let askEachTimeFolderHelp = "Used as the starting folder in the Save dialog, and if you click Cancel."
    static let choose = "Choose..."
    static let useDefault = "Use Default"
    static let outputDirectoryNotWritable = "Cannot write to selected folder. Pick another location."
    static let whenRecordingEnds = "When a recording ends"
    static let playSoundCues = "Play a sound when recording starts and stops"
    static let recordingBanner = "Recording in progress — changes apply to your next recording."
    static let meterPausedWhileRecording = "Input level meter is paused while recording."
    static let profiles = "Profile"
    static let customProfile = "Custom"
    static let saveProfile = "Save Current..."
    static let saveProfileConfirm = "Save"
    static let cancel = "Cancel"
    static let deleteProfile = "Delete"
    static let profileNamePrompt = "Profile name"
    static let capture = "Capture"
    static let format = "Format"
    static let showCursor = "Show cursor in recording"
    static let highlightClicks = "Highlight clicks"
    static let clickHighlights = "Click Highlights"
    static let windowFraming = "Window Framing"
    static let frameWindowRecordings = "Frame window recordings on a background"
    static let windowBackgroundLabel = "Background"
    static let frameRate = "Frame rate"
    static let videoQuality = "Video quality"
    static let videoQualityFooter = "File size grows with the frame size and with how much changes on screen."
    static let videoResolution = "Resolution"
    static let videoCodec = "Codec"
    static let countdown = "Countdown"
    static let countdownOff = "Off"
    static let audio = "Audio"
    static let recordAudio = "Record audio"
    static let audioSource = "Source"
    static let audioInput = "Microphone"
    static let keepSeparateAudioTracks = "Keep separate audio tracks"
    static let keepSeparateAudioTracksHelp =
        "Leave microphone and system audio on separate tracks for post-editing. Slack and browsers only play the first track."
    static let micVolume = "Microphone volume"
    static let systemAudioVolume = "System audio volume"
    static let recordCamera = "Record camera overlay"
    static let camera = "Camera"
    static let position = "Position"
    static let customCameraPositionNote = "Using custom dragged position. Pick a corner to reset."
    static let size = "Size"
    static let shape = "Shape"
    static let textOverlay = "Text Overlay"
    static let addTextOverlay = "Add text overlay"
    static let text = "Text"
    static let textPrompt = "Shown on every frame"
    static let emptyTextOverlayWarning = "Enter text above or no text overlay will appear in recordings."
    static let pressShortcut = "Press shortcut..."
    static let noShortcut = "None"
    static let turnOffShortcut = "Turn Off Shortcut"
    static let shortcutHelp = "Press the button and type your desired shortcut."
    static let restoreDefaultShortcuts = "Restore Default Shortcuts"
    static let shortcutConflictBadge = "Conflict"
    static let shortcutConflictHelp =
        "This shortcut could not be registered because macOS or another app is using it."
    static let shortcutMissingModifier = "Shortcut must include ⌘, ⌥, or ⌃."
    static let shortcutUnsupportedKey = "That key cannot be used as a global shortcut."
    static let defaultDevice = "Default"
    static let unavailableDevice = "Unavailable device"
    static let disconnectedDeviceFallback = "Device is disconnected. Reel will fall back to the default device."
}

/// What Reel shows once a take is saved. Stored as two settings because the
/// preview, when on, replaces the Finder reveal.
enum AfterRecordingAction: CaseIterable {
    case showPreview
    case revealInFinder
    case nothing

    init(showPreview: Bool, openFinder: Bool) {
        switch (showPreview, openFinder) {
        case (true, _): self = .showPreview
        case (false, true): self = .revealInFinder
        case (false, false): self = .nothing
        }
    }

    var displayName: String {
        switch self {
        case .showPreview: return "Show the preview"
        case .revealInFinder: return "Reveal in Finder"
        case .nothing: return "Do nothing"
        }
    }

    var showsPreview: Bool { self == .showPreview }
    var revealsInFinder: Bool { self == .revealInFinder }
}

/// One toolbar tab of the Settings window.
enum SettingsPane: CaseIterable {
    case general
    case video
    case audio
    case overlays
    case shortcuts

    var title: String {
        switch self {
        case .general: return "General"
        case .video: return "Video"
        case .audio: return "Audio"
        case .overlays: return "Overlays"
        case .shortcuts: return "Shortcuts"
        }
    }

    var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .video: return "video"
        case .audio: return "mic"
        case .overlays: return "square.on.square"
        case .shortcuts: return "keyboard"
        }
    }

    @MainActor
    @ViewBuilder
    private func content(
        isRecording: Bool,
        failedHotkeyActions: Set<HotkeyAction>
    ) -> some View {
        let settings = AppSettings.shared
        switch self {
        case .general:
            GeneralPane(settings: settings, isRecording: isRecording)
        case .video:
            VideoPane(settings: settings, isRecording: isRecording)
        case .audio:
            AudioPane(settings: settings, isRecording: isRecording)
        case .overlays:
            OverlaysPane(settings: settings, isRecording: isRecording)
        case .shortcuts:
            ShortcutsPane(
                settings: settings,
                isRecording: isRecording,
                failedHotkeyActions: failedHotkeyActions
            )
        }
    }

    /// Toolbar tabs, one per pane. Each pane reports its natural height, so
    /// the window fits whichever pane is showing and grows with it.
    @MainActor
    static func makeTabViewController(
        isRecording: Bool = false,
        failedHotkeyActions: Set<HotkeyAction> = []
    ) -> NSTabViewController {
        let tabs = NSTabViewController()
        tabs.tabStyle = .toolbar
        // Keeps the window titled Reel Settings instead of renaming it after
        // each pane.
        tabs.canPropagateSelectedChildViewControllerTitle = false
        for pane in allCases {
            let controller = NSHostingController(
                rootView: pane.content(
                    isRecording: isRecording,
                    failedHotkeyActions: failedHotkeyActions
                )
            )
            controller.sizingOptions = [.preferredContentSize]
            let item = NSTabViewItem(viewController: controller)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbolName, accessibilityDescription: pane.title)
            tabs.addTabViewItem(item)
        }
        return tabs
    }
}

/// A grouped form with scrolling off, so it reports its natural height.
private struct SettingsForm<Content: View>: View {
    var isRecording = false
    @ViewBuilder let content: Content

    var body: some View {
        Form {
            if isRecording {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "record.circle.fill")
                            .foregroundStyle(.red)
                        Text(SettingsText.recordingBanner)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            content
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 500)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CaptionText: View {
    let text: String
    var color: Color = .secondary

    init(_ text: String, color: Color = .secondary) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct GeneralPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var runtimeState = SettingsRuntimeState.shared
    var isRecording = false

    @State private var outputDirectoryError: String?
    @State private var isSavingProfile = false
    @State private var newProfileName = ""

    private var effectiveIsRecording: Bool {
        isRecording || runtimeState.isRecording
    }

    private var afterRecording: Binding<AfterRecordingAction> {
        Binding(
            get: {
                AfterRecordingAction(
                    showPreview: settings.showPreviewAfterRecording,
                    openFinder: settings.openFinderAfterRecording
                )
            },
            set: { action in
                settings.showPreviewAfterRecording = action.showsPreview
                settings.openFinderAfterRecording = action.revealsInFinder
            }
        )
    }

    private var selectedProfileID: Binding<String?> {
        Binding(
            get: { settings.matchingProfile?.id },
            set: { newID in
                guard let newID, let profile = settings.allProfiles.first(where: { $0.id == newID }) else { return }
                settings.applyProfile(profile)
            }
        )
    }

    var body: some View {
        SettingsForm(isRecording: effectiveIsRecording) {
            Section(SettingsText.profiles) {
                HStack(spacing: 8) {
                    Picker(SettingsText.profiles, selection: selectedProfileID) {
                        if settings.matchingProfile == nil {
                            Text(SettingsText.customProfile).tag(nil as String?)
                        }
                        ForEach(RecordingProfile.builtInProfiles) { profile in
                            Text(profile.name).tag(profile.id as String?)
                        }
                        if !settings.customProfiles.isEmpty {
                            Divider()
                            ForEach(settings.customProfiles) { profile in
                                Text(profile.name).tag(profile.id as String?)
                            }
                        }
                    }

                    Button(SettingsText.saveProfile) {
                        newProfileName = ""
                        isSavingProfile = true
                    }

                    if let active = settings.matchingProfile, !active.isBuiltIn {
                        Button(SettingsText.deleteProfile, role: .destructive) {
                            settings.deleteCustomProfile(id: active.id)
                        }
                    }
                }

                if isSavingProfile {
                    HStack(spacing: 8) {
                        TextField(SettingsText.profileNamePrompt, text: $newProfileName)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { commitProfileSave() }
                        Button(SettingsText.saveProfileConfirm) {
                            commitProfileSave()
                        }
                        .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Button(SettingsText.cancel) {
                            isSavingProfile = false
                            newProfileName = ""
                        }
                    }
                }
            }

            Section {
                Toggle(SettingsText.launchAtLogin, isOn: $settings.launchAtLogin)
                if let launchError = settings.launchAtLoginError {
                    CaptionText(launchError, color: .orange)
                }
                Picker(SettingsText.countdown, selection: $settings.countdownDuration) {
                    ForEach(AppSettings.supportedCountdownDurations, id: \.self) { duration in
                        Text(duration == 0 ? SettingsText.countdownOff : "\(duration) seconds").tag(duration)
                    }
                }
                Toggle(SettingsText.playSoundCues, isOn: $settings.playSoundCues)
            }

            Section(SettingsText.saving) {
                Picker(SettingsText.saveRecordingsTo, selection: $settings.askWhereToSave) {
                    Text(SettingsText.askEachTime).tag(true)
                    Text(SettingsText.fixedFolder).tag(false)
                }

                LabeledContent(settings.askWhereToSave ? SettingsText.fallbackFolder : SettingsText.outputFolder) {
                    HStack(spacing: 8) {
                        OutputFolderLabel(url: settings.unavailableOutputDirectory ?? settings.outputDirectory)
                        Button(SettingsText.choose) {
                            selectOutputDirectory()
                        }
                    }
                }

                if settings.askWhereToSave {
                    CaptionText(SettingsText.askEachTimeFolderHelp)
                }

                if let warning = settings.outputDirectoryFallbackWarning {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        CaptionText(warning, color: .orange)
                        Spacer()
                        Button(SettingsText.useDefault) {
                            settings.resetOutputDirectoryToDefault()
                        }
                        .controlSize(.small)
                    }
                }

                if let outputDirectoryError {
                    CaptionText(outputDirectoryError, color: .red)
                }

                Picker(SettingsText.whenRecordingEnds, selection: afterRecording) {
                    ForEach(AfterRecordingAction.allCases, id: \.self) { action in
                        Text(action.displayName).tag(action)
                    }
                }
            }
        }
        .onChange(of: settings.askWhereToSave) {
            outputDirectoryError = nil
        }
        .onDisappear {
            outputDirectoryError = nil
            isSavingProfile = false
        }
    }

    private func commitProfileSave() {
        if settings.saveCurrentAsProfile(named: newProfileName) != nil {
            isSavingProfile = false
            newProfileName = ""
        }
    }

    private func selectOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.effectiveOutputDirectory().url

        if panel.runModal() == .OK, let url = panel.url {
            guard isValidWritableDirectory(url) else {
                outputDirectoryError = SettingsText.outputDirectoryNotWritable
                return
            }
            outputDirectoryError = nil
            settings.outputDirectory = url
        }
    }

    private func isValidWritableDirectory(_ url: URL) -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else { return false }
            return FileManager.default.isWritableFile(atPath: url.path(percentEncoded: false))
        } catch {
            logger.warning(
                "Failed to read directory attributes for \(url.path(percentEncoded: false)): \(error.localizedDescription)"
            )
            return false
        }
    }
}

/// The folder as Finder shows it, by icon and name. The full path is in the
/// tooltip rather than squeezed into the row.
private struct OutputFolderLabel: View {
    let url: URL

    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false)))
                .resizable()
                .frame(width: 16, height: 16)
            Text(FileManager.default.displayName(atPath: url.path(percentEncoded: false)))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help(url.path(percentEncoded: false))
        .accessibilityElement(children: .combine)
    }
}

struct VideoPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var runtimeState = SettingsRuntimeState.shared
    var isRecording = false

    private var effectiveIsRecording: Bool {
        isRecording || runtimeState.isRecording
    }

    private var storageEstimateSummary: String {
        let mainScreen = NSScreen.main
        let scale = mainScreen?.backingScaleFactor ?? 2.0
        let sourceSize =
            mainScreen.map {
                CGSize(width: $0.frame.width * scale, height: $0.frame.height * scale)
            } ?? VideoStorageEstimate.defaultReferenceSize
        let dimensions = ScreenRecorder.outputDimensions(
            width: Int(sourceSize.width.rounded()),
            height: Int(sourceSize.height.rounded()),
            maxHeight: settings.videoResolution.maxHeight,
            codec: settings.videoCodec
        )
        let availableBytes = RecordingFileStore.availableCapacity(at: settings.effectiveOutputDirectory().url)
        return VideoStorageEstimate.formattedSummary(
            width: dimensions.width,
            height: dimensions.height,
            frameRate: settings.frameRate,
            quality: settings.videoQuality,
            availableBytes: availableBytes
        )
    }

    var body: some View {
        SettingsForm(isRecording: effectiveIsRecording) {
            Section(SettingsText.capture) {
                Toggle(SettingsText.showCursor, isOn: $settings.showCursor)
            }

            Section {
                Picker(SettingsText.videoResolution, selection: $settings.videoResolution) {
                    ForEach(AppSettings.VideoResolution.allCases, id: \.self) { resolution in
                        Text(resolution.displayName).tag(resolution)
                    }
                }

                Picker(SettingsText.frameRate, selection: $settings.frameRate) {
                    ForEach(AppSettings.supportedFrameRates, id: \.self) { frameRate in
                        Text("\(frameRate) fps").tag(frameRate)
                    }
                }

                Picker(SettingsText.videoCodec, selection: $settings.videoCodec) {
                    ForEach(AppSettings.VideoCodec.allCases, id: \.self) { codec in
                        Text(codec.displayName).tag(codec)
                    }
                }

                Picker(SettingsText.videoQuality, selection: $settings.videoQuality) {
                    ForEach(AppSettings.VideoQuality.allCases, id: \.self) { quality in
                        Text(quality.displayName).tag(quality)
                    }
                }
            } header: {
                Text(SettingsText.format)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    CaptionText(storageEstimateSummary)
                    if let capNote = VideoStorageEstimate.h264CapNote(
                        codec: settings.videoCodec,
                        resolution: settings.videoResolution
                    ) {
                        CaptionText(capNote, color: .orange)
                    }
                    CaptionText(SettingsText.videoQualityFooter)
                }
            }
        }
    }
}

struct DevicePicker: View {
    let title: String
    let devices: [AVCaptureDevice]
    @Binding var selection: String?
    var savedDeviceName: String? = nil

    var body: some View {
        Picker(title, selection: $selection) {
            Text(SettingsText.defaultDevice).tag(nil as String?)
            if let selection, !devices.contains(where: { $0.uniqueID == selection }) {
                Text(
                    DeviceFallbackLogic.disconnectedLabel(
                        savedName: savedDeviceName,
                        fallbackLabel: SettingsText.unavailableDevice
                    )
                )
                .tag(selection as String?)
            }
            ForEach(devices, id: \.uniqueID) { device in
                Text(device.localizedName).tag(device.uniqueID as String?)
            }
        }
    }
}

struct AudioPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var runtimeState = SettingsRuntimeState.shared
    var isRecording = false

    @StateObject private var levelMonitor = AudioLevelMonitor()
    @State private var silentSince: Date?
    @State private var isLikelySilent = false

    private var effectiveIsRecording: Bool {
        isRecording || runtimeState.isRecording
    }

    private var shouldMeter: Bool {
        settings.recordAudio && settings.audioSource.capturesMicrophone && !effectiveIsRecording
    }

    private var isSavedAudioDisconnected: Bool {
        settings.audioDeviceID != nil && settings.selectedAudioDevice == nil
    }

    var body: some View {
        SettingsForm(isRecording: effectiveIsRecording) {
            Section(SettingsText.audio) {
                Toggle(SettingsText.recordAudio, isOn: $settings.recordAudio)

                if settings.recordAudio {
                    Picker(SettingsText.audioSource, selection: $settings.audioSource) {
                        ForEach(AppSettings.AudioSource.allCases, id: \.self) { source in
                            Text(source.displayName).tag(source)
                        }
                    }

                    if settings.audioSource.capturesMicrophone {
                        DevicePicker(
                            title: SettingsText.audioInput,
                            devices: settings.availableAudioDevices,
                            selection: $settings.audioDeviceID,
                            savedDeviceName: settings.audioDeviceName
                        )

                        if isSavedAudioDisconnected {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                CaptionText(SettingsText.disconnectedDeviceFallback, color: .orange)
                                Spacer()
                                Button(SettingsText.useDefault) {
                                    settings.audioDeviceID = nil
                                }
                                .controlSize(.small)
                            }
                        }

                        // A muted or misrouted input is otherwise only
                        // discovered after a take is already ruined.
                        if effectiveIsRecording {
                            CaptionText(SettingsText.meterPausedWhileRecording)
                        } else {
                            LabeledContent(AudioLevelText.label) {
                                AudioLevelMeter(level: levelMonitor.level)
                                    .frame(width: 160)
                            }

                            if let error = levelMonitor.errorMessage {
                                CaptionText(error, color: .orange)
                            } else if levelMonitor.isRunning && isLikelySilent {
                                CaptionText(AudioLevelText.silent, color: .orange)
                            }
                        }
                    }

                    if settings.audioSource == .microphoneAndSystemAudio {
                        Toggle(SettingsText.keepSeparateAudioTracks, isOn: $settings.keepSeparateAudioTracks)
                        CaptionText(SettingsText.keepSeparateAudioTracksHelp)

                        if !settings.keepSeparateAudioTracks {
                            LabeledContent(SettingsText.micVolume) {
                                HStack(spacing: 8) {
                                    Slider(value: $settings.micVolume, in: 0.0...2.0, step: 0.05)
                                        .frame(width: 140)
                                    Text("\(Int((settings.micVolume * 100).rounded()))%")
                                        .monospacedDigit()
                                        .frame(width: 42, alignment: .trailing)
                                }
                            }
                            LabeledContent(SettingsText.systemAudioVolume) {
                                HStack(spacing: 8) {
                                    Slider(value: $settings.systemAudioVolume, in: 0.0...2.0, step: 0.05)
                                        .frame(width: 140)
                                    Text("\(Int((settings.systemAudioVolume * 100).rounded()))%")
                                        .monospacedDigit()
                                        .frame(width: 42, alignment: .trailing)
                                }
                            }
                        }
                    }
                }
            }
        }
        .onAppear { refreshMetering() }
        .onDisappear {
            levelMonitor.stop()
            resetSilenceTracking()
        }
        .onChange(of: shouldMeter) { refreshMetering() }
        .onChange(of: settings.audioDeviceID) { refreshMetering() }
        .onChange(of: levelMonitor.level) { updateSilenceState() }
        .onChange(of: levelMonitor.isRunning) { updateSilenceState() }
        .onReceive(
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
        ) { _ in
            settings.objectWillChange.send()
            refreshMetering()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
        ) { _ in
            settings.objectWillChange.send()
            refreshMetering()
        }
    }

    private func refreshMetering() {
        resetSilenceTracking()
        guard shouldMeter else {
            levelMonitor.stop()
            return
        }
        levelMonitor.start(device: settings.resolvedAudioDevice().device)
    }

    private func resetSilenceTracking() {
        silentSince = nil
        isLikelySilent = false
    }

    private func updateSilenceState() {
        guard levelMonitor.isRunning else {
            resetSilenceTracking()
            return
        }
        if AudioLevelScale.isAudible(level: levelMonitor.level) {
            resetSilenceTracking()
        } else {
            let now = Date()
            if let silentSince {
                if now.timeIntervalSince(silentSince) >= 1.5 {
                    isLikelySilent = true
                }
            } else {
                silentSince = now
            }
        }
    }
}

typealias AudioAndCameraPane = AudioPane

struct OverlaysPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var runtimeState = SettingsRuntimeState.shared
    var isRecording = false

    private var effectiveIsRecording: Bool {
        isRecording || runtimeState.isRecording
    }

    /// Presets write their fraction; a corner-drag size that matches no
    /// preset shows as a "Custom (n%)" entry instead of lying about which
    /// preset is active.
    private var cameraSizeSelection: Binding<AppSettings.CameraOverlaySize?> {
        Binding(
            get: { settings.cameraSizePreset },
            set: { preset in
                if let preset {
                    settings.cameraSizeFraction = preset.fraction
                }
            }
        )
    }

    private var isSavedCameraDisconnected: Bool {
        settings.cameraDeviceID != nil && settings.selectedCamera == nil
    }

    var body: some View {
        SettingsForm(isRecording: effectiveIsRecording) {
            Section(SettingsText.camera) {
                Toggle(SettingsText.recordCamera, isOn: $settings.recordCamera)

                if settings.recordCamera {
                    DevicePicker(
                        title: SettingsText.camera,
                        devices: settings.availableCameras,
                        selection: $settings.cameraDeviceID,
                        savedDeviceName: settings.cameraDeviceName
                    )

                    if isSavedCameraDisconnected {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            CaptionText(SettingsText.disconnectedDeviceFallback, color: .orange)
                            Spacer()
                            Button(SettingsText.useDefault) {
                                settings.cameraDeviceID = nil
                            }
                            .controlSize(.small)
                        }
                    }

                    Picker(SettingsText.position, selection: $settings.cameraPosition) {
                        ForEach(AppSettings.CameraOverlayPosition.allCases, id: \.self) { position in
                            Text(position.displayName).tag(position)
                        }
                    }
                    if settings.cameraOverlayNormalizedOrigin != nil {
                        CaptionText(SettingsText.customCameraPositionNote)
                    }

                    Picker(SettingsText.size, selection: cameraSizeSelection) {
                        ForEach(AppSettings.CameraOverlaySize.allCases, id: \.self) { size in
                            Text(size.displayName).tag(size as AppSettings.CameraOverlaySize?)
                        }
                        if settings.cameraSizePreset == nil {
                            Text("Custom (\(Int((settings.cameraSizeFraction * 100).rounded()))%)")
                                .tag(nil as AppSettings.CameraOverlaySize?)
                        }
                    }

                    Picker(SettingsText.shape, selection: $settings.cameraShape) {
                        ForEach(AppSettings.CameraOverlayShape.allCases, id: \.self) { shape in
                            Text(shape.displayName).tag(shape)
                        }
                    }

                    CameraShapePreview(
                        shape: settings.cameraShape,
                        sizeFraction: settings.cameraSizeFraction,
                        origin: settings.effectiveCameraNormalizedOrigin
                    )
                }
            }

            Section(SettingsText.windowFraming) {
                Toggle(SettingsText.frameWindowRecordings, isOn: $settings.frameWindowRecordings)

                if settings.frameWindowRecordings {
                    LabeledContent(SettingsText.windowBackgroundLabel) {
                        HStack(spacing: 8) {
                            ForEach(AppSettings.WindowBackground.allCases, id: \.self) { background in
                                BackgroundSwatch(
                                    background: background,
                                    isSelected: settings.windowBackground == background,
                                    onSelect: { settings.windowBackground = background }
                                )
                            }
                        }
                    }

                    WindowFramingPreview(background: settings.windowBackground)
                }
            }

            Section(SettingsText.clickHighlights) {
                Toggle(SettingsText.highlightClicks, isOn: $settings.highlightClicks)
            }

            Section(SettingsText.textOverlay) {
                Toggle(SettingsText.addTextOverlay, isOn: $settings.textOverlayEnabled)

                if settings.textOverlayEnabled {
                    TextField(SettingsText.text, text: $settings.textOverlayText, prompt: Text(SettingsText.textPrompt))

                    if settings.activeTextOverlayText == nil {
                        CaptionText(SettingsText.emptyTextOverlayWarning, color: .orange)
                    }

                    Picker(SettingsText.position, selection: $settings.textOverlayPosition) {
                        ForEach(AppSettings.TextOverlayPosition.allCases, id: \.self) { position in
                            Text(position.displayName).tag(position)
                        }
                    }

                    TextOverlayPreview(
                        text: settings.activeTextOverlayText ?? "Sample text",
                        position: settings.textOverlayPosition,
                        isPlaceholder: settings.activeTextOverlayText == nil
                    )
                }
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasConnectedNotification)
        ) { _ in
            settings.objectWillChange.send()
        }
        .onReceive(
            NotificationCenter.default.publisher(for: AVCaptureDevice.wasDisconnectedNotification)
        ) { _ in
            settings.objectWillChange.send()
        }
    }
}

private struct CameraShapePreview: View {
    let shape: AppSettings.CameraOverlayShape
    let sizeFraction: CGFloat
    let origin: (x: CGFloat, y: CGFloat)

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            let side = min(h * 0.72, max(18, w * sizeFraction))
            let x = (w - side) * origin.x + side / 2
            let y = (h - side) * (1 - origin.y) + side / 2
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(nsColor: .underPageBackgroundColor))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                    )

                Group {
                    if shape == .circle {
                        Circle()
                            .fill(Color.accentColor.opacity(0.28))
                            .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 1.5))
                    } else {
                        RoundedRectangle(cornerRadius: side * 0.2)
                            .fill(Color.accentColor.opacity(0.28))
                            .overlay(
                                RoundedRectangle(cornerRadius: side * 0.2)
                                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
                            )
                    }
                }
                .overlay(
                    Image(systemName: "person.fill")
                        .font(.system(size: max(10, side * 0.42)))
                        .foregroundStyle(Color.accentColor)
                )
                .frame(width: side, height: side)
                .position(x: x, y: y)
            }
        }
        .frame(height: 64)
        .accessibilityHidden(true)
    }
}

private struct WindowFramingPreview: View {
    let background: AppSettings.WindowBackground

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(BackgroundSwatchStyle.shapeStyle(for: background))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Circle().fill(Color.red.opacity(0.85)).frame(width: 6, height: 6)
                    Circle().fill(Color.yellow.opacity(0.85)).frame(width: 6, height: 6)
                    Circle().fill(Color.green.opacity(0.85)).frame(width: 6, height: 6)
                    Spacer()
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color(nsColor: .windowBackgroundColor))

                Rectangle()
                    .fill(Color(nsColor: .textBackgroundColor))
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
            .padding(.horizontal, 26)
            .padding(.vertical, 10)
        }
        .frame(height: 68)
        .accessibilityHidden(true)
    }
}

private struct TextOverlayPreview: View {
    let text: String
    let position: AppSettings.TextOverlayPosition
    let isPlaceholder: Bool

    private var alignment: Alignment {
        switch position {
        case .topLeft: return .topLeading
        case .top: return .top
        case .topRight: return .topTrailing
        case .center: return .center
        case .bottomLeft: return .bottomLeading
        case .bottom: return .bottom
        case .bottomRight: return .bottomTrailing
        }
    }

    var body: some View {
        ZStack(alignment: alignment) {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(nsColor: .underPageBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )

            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(.white.opacity(isPlaceholder ? 0.6 : 0.95))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                .padding(8)
        }
        .frame(height: 58)
        .accessibilityHidden(true)
    }
}

private enum BackgroundSwatchStyle {
    static func shapeStyle(for background: AppSettings.WindowBackground) -> AnyShapeStyle {
        switch background.fill {
        case .solid(let color):
            return AnyShapeStyle(self.color(color))
        case .linearGradient(let from, let to):
            return AnyShapeStyle(
                LinearGradient(
                    colors: [self.color(from), self.color(to)],
                    startPoint: .bottomLeading,
                    endPoint: .topTrailing
                ))
        }
    }

    private static func color(_ color: CIColor) -> Color {
        Color(red: color.red, green: color.green, blue: color.blue, opacity: color.alpha)
    }
}

/// A background shown as itself, painted from the same fill the compositor
/// draws behind framed windows.
private struct BackgroundSwatch: View {
    let background: AppSettings.WindowBackground
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            RoundedRectangle(cornerRadius: 5)
                .fill(BackgroundSwatchStyle.shapeStyle(for: background))
                .frame(width: 30, height: 20)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                )
                .padding(2)
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2)
                )
        }
        .buttonStyle(.plain)
        .help(background.displayName)
        .accessibilityLabel(background.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct ShortcutsPane: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject private var runtimeState = SettingsRuntimeState.shared
    var isRecording = false
    var failedHotkeyActions: Set<HotkeyAction> = []

    @State private var recordingAction: HotkeyAction?

    private var effectiveIsRecording: Bool {
        isRecording || runtimeState.isRecording
    }

    private var effectiveFailedHotkeys: Set<HotkeyAction> {
        failedHotkeyActions.union(runtimeState.failedHotkeyActions)
    }

    var body: some View {
        SettingsForm(isRecording: effectiveIsRecording) {
            Section {
                ForEach(HotkeyAction.allCases, id: \.rawValue) { action in
                    ShortcutRow(
                        action: action,
                        combo: settings.hotkey(for: action),
                        isRecording: recordingAction == action,
                        hasConflict: effectiveFailedHotkeys.contains(action),
                        onBeginRecording: {
                            settings.hotkeyError = nil
                            recordingAction = action
                        },
                        onRecorded: { combo in
                            settings.setHotkey(combo, for: action)
                            recordingAction = nil
                        },
                        onRejected: { reason in
                            settings.hotkeyError = reason
                        },
                        onCancel: {
                            settings.hotkeyError = nil
                            recordingAction = nil
                        },
                        onTurnOff: {
                            settings.setHotkey(nil, for: action)
                            recordingAction = nil
                        }
                    )
                }

                if let error = settings.hotkeyError {
                    CaptionText(error, color: .red)
                }
            } footer: {
                HStack(alignment: .firstTextBaseline) {
                    CaptionText(SettingsText.shortcutHelp)
                    Spacer()
                    Button(SettingsText.restoreDefaultShortcuts) {
                        recordingAction = nil
                        settings.resetHotkeys()
                    }
                    .disabled(settings.usesDefaultHotkeys)
                }
            }
        }
        .onDisappear {
            recordingAction = nil
            settings.hotkeyError = nil
        }
    }
}

private struct ShortcutRow: View {
    let action: HotkeyAction
    let combo: AppSettings.HotkeyCombo?
    let isRecording: Bool
    let hasConflict: Bool
    let onBeginRecording: () -> Void
    let onRecorded: (AppSettings.HotkeyCombo) -> Void
    let onRejected: (String) -> Void
    let onCancel: () -> Void
    let onTurnOff: () -> Void

    private var canTurnOff: Bool {
        combo != nil && !isRecording
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                if hasConflict && combo != nil {
                    Label(SettingsText.shortcutConflictBadge, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .help(SettingsText.shortcutConflictHelp)
                }

                Button(action: onBeginRecording) {
                    Text(label)
                        .foregroundStyle(combo == nil && !isRecording ? .secondary : .primary)
                        .frame(minWidth: 100)
                }
                .background(
                    HotkeyRecorder(
                        isRecording: isRecording,
                        onRecorded: onRecorded,
                        onCancel: onCancel,
                        onRejected: onRejected
                    ))

                // Kept in the layout while hidden, so the shortcut buttons
                // stay aligned across rows.
                Button(action: onTurnOff) {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(SettingsText.turnOffShortcut)
                .accessibilityLabel("\(SettingsText.turnOffShortcut), \(action.displayName)")
                .opacity(canTurnOff ? 1 : 0)
                .disabled(!canTurnOff)
                .accessibilityHidden(!canTurnOff)
            }
        } label: {
            Text(action.displayName)
        }
    }

    private var label: String {
        if isRecording {
            return SettingsText.pressShortcut
        }
        return combo?.displayString ?? SettingsText.noShortcut
    }
}

struct HotkeyRecorder: NSViewRepresentable {
    let isRecording: Bool
    let onRecorded: (AppSettings.HotkeyCombo) -> Void
    let onCancel: () -> Void
    var onRejected: ((String) -> Void)? = nil

    func makeNSView(context: Context) -> HotkeyRecorderView {
        HotkeyRecorderView()
    }

    func updateNSView(_ nsView: HotkeyRecorderView, context: Context) {
        nsView.onHotkeyRecorded = { keyCode, modifiers in
            onRecorded(AppSettings.HotkeyCombo(keyCode: keyCode, modifiers: modifiers))
        }
        nsView.onCancel = onCancel
        nsView.onRejected = onRejected

        if isRecording {
            nsView.startRecording()
        } else {
            nsView.stopRecording()
        }
    }
}

enum HotkeyRecorderLogic {
    enum Decision: Equatable {
        case cancel
        case record(keyCode: UInt16, modifiers: UInt32)
        case reject
        case passThrough
    }

    static func decision(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> Decision {
        if keyCode == KeyCode.escape {
            return .cancel
        }

        guard
            modifierFlags.contains(.command) || modifierFlags.contains(.control) || modifierFlags.contains(.option)
                || modifierFlags.contains(.shift)
        else {
            return .passThrough
        }

        let modifiers = UInt32(modifierFlags.rawValue) & AppSettings.HotkeyCombo.modifierMask
        let combo = AppSettings.HotkeyCombo(keyCode: keyCode, modifiers: modifiers)
        guard combo.isUsableGlobalShortcut else {
            return .reject
        }

        return .record(keyCode: keyCode, modifiers: modifiers)
    }

    /// Explains why a rejected key press cannot be used as a global shortcut,
    /// so the UI can show inline validation text rather than only beeping.
    static func rejectionMessage(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags) -> String? {
        guard decision(keyCode: keyCode, modifierFlags: modifierFlags) == .reject else {
            return nil
        }
        if AppSettings.HotkeyCombo.keyCodeNames[keyCode] == nil {
            return SettingsText.shortcutUnsupportedKey
        }
        return SettingsText.shortcutMissingModifier
    }
}

class HotkeyRecorderView: NSView {
    var onHotkeyRecorded: ((UInt16, UInt32) -> Void)?
    var onCancel: (() -> Void)?
    var onRejected: ((String) -> Void)?
    private let hotkeyManager: HotkeyManager
    private var monitor: Any?

    init(frame frameRect: NSRect = .zero, hotkeyManager: HotkeyManager = .shared) {
        self.hotkeyManager = hotkeyManager
        super.init(frame: frameRect)
    }

    required init?(coder: NSCoder) {
        self.hotkeyManager = .shared
        super.init(coder: coder)
    }

    isolated deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            hotkeyManager.resume()
        }
    }

    func startRecording() {
        guard monitor == nil else { return }
        hotkeyManager.suspend()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            switch HotkeyRecorderLogic.decision(keyCode: event.keyCode, modifierFlags: event.modifierFlags) {
            case .cancel:
                self?.stopRecording()
                self?.onCancel?()
                return nil
            case .record(let keyCode, let modifiers):
                // Restore the current shortcuts first, so the new one is
                // registered against them and conflicts are reported.
                self?.stopRecording()
                self?.onHotkeyRecorded?(keyCode, modifiers)
                return nil
            case .reject:
                if let reason = HotkeyRecorderLogic.rejectionMessage(
                    keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags
                ) {
                    self?.onRejected?(reason)
                }
                NSSound.beep()
                return nil
            case .passThrough:
                return event
            }
        }
    }

    func stopRecording() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        hotkeyManager.resume()
    }

    /// Closing Settings or switching tabs mid-capture must not leave the
    /// global shortcuts suspended or the row wedged in capture mode.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, monitor != nil {
            stopRecording()
            onCancel?()
        }
    }
}
