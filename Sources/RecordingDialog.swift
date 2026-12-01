import AVFoundation
import ScreenCaptureKit
import SwiftUI

enum RecordingSelection: Equatable {
    case display(CGDirectDisplayID)
    case window(SCWindow)
    /// Draw a new area.
    case region
    /// Record the area drawn last time, without drawing it again.
    case lastRegion

    static func == (lhs: RecordingSelection, rhs: RecordingSelection) -> Bool {
        switch (lhs, rhs) {
        case (.display(let l), .display(let r)): return l == r
        case (.window(let l), .window(let r)): return l.windowID == r.windowID
        case (.region, .region): return true
        case (.lastRegion, .lastRegion): return true
        default: return false
        }
    }
}

/// The three kinds of thing the picker records, one tab each.
enum RecordingPickerMode: CaseIterable, Identifiable {
    case display
    case window
    case area

    var id: Self { self }

    var title: String {
        switch self {
        case .display: return "Display"
        case .window: return "Window"
        case .area: return "Area"
        }
    }

    /// The tab that shows a selection.
    init(selection: RecordingSelection?) {
        switch selection {
        case .window:
            self = .window
        case .region, .lastRegion:
            self = .area
        case .display, .none:
            self = .display
        }
    }
}

enum RecordingDialogText {
    static let search = "Search"
    static let clearSearch = "Clear search"
    static let refreshHelp = "Refresh displays and windows (⌘R)"
    static let refresh = "Refresh"
    static let noWindows = "No open windows found."
    static let noWindowsHint =
        "Minimized windows and windows on other Spaces are hidden by macOS. Open or unminimize a window, then refresh."
    static let noSearchResults = "No windows match your search."
    static let selectArea = "Select Area..."
    static let startRecording = "Start Recording"
    static let newArea = "New Area"
    static let newAreaHint = "Drag across the screen to choose an area, then click Record or press Return."
    static let lastAreaHint = "Records the same part of the screen as last time."
    static let modeLabel = "Record"
    static let forThisRecording = "For this recording"
    static let recordCamera = "Camera"
    static let systemDefaultDevice = "System Default"
    static let cameraAccessDenied =
        "Camera access denied. Enable it in System Settings → Privacy & Security → Camera."
    static let noCameraAvailable = "No camera available."

    static func recordAudio(source: AppSettings.AudioSource) -> String {
        source.displayName
    }
}

enum RecordingDialogLogic {
    /// Each display's own name, as System Settings shows it, numbered only
    /// when two displays share one. A display macOS does not name falls
    /// back to "Display" and its position.
    static func displayTitles(names: [String?]) -> [String] {
        let titles = names.enumerated().map { index, name in
            guard let name, !name.isEmpty else {
                return names.count == 1 ? "Display" : "Display \(index + 1)"
            }
            return name
        }
        return titles.enumerated().map { index, title in
            guard titles.filter({ $0 == title }).count > 1 else { return title }
            let ordinal = titles[..<index].filter { $0 == title }.count + 1
            return "\(title) \(ordinal)"
        }
    }

    /// The names macOS gives the displays, in the order listed.
    @MainActor
    static func screenNames(for displayIDs: [CGDirectDisplayID]) -> [String?] {
        displayIDs.map { displayID in
            NSScreen.screens.first { $0.displayID == displayID }?.localizedName
        }
    }

    /// Legacy quick-record display label kept for backwards compatibility with
    /// existing tests. Prefer `quickRecordTargetLabel(titles:index:)`.
    static func quickRecordDisplayLabel(titles: [String], index: Int) -> String? {
        guard titles.indices.contains(index) else { return nil }
        return titles.count == 1 ? "Entire Screen" : titles[index]
    }

    /// Standardized quick-record display label using "Display" terminology.
    static func quickRecordTargetLabel(titles: [String], index: Int) -> String? {
        guard titles.indices.contains(index) else { return nil }
        return titles.count == 1 ? "Display" : titles[index]
    }

    /// Compact resolution badge shown on Display cards (e.g. "2560 × 1440").
    static func displayResolutionBadge(width: Int, height: Int) -> String? {
        guard width > 0, height > 0 else { return nil }
        return "\(width) × \(height)"
    }

    static func windowTitle(appName: String?, windowTitle: String?) -> String {
        let fallbackName = appName?.isEmpty == false ? appName! : "Unknown"
        guard let title = windowTitle, !title.isEmpty, title != fallbackName else {
            return fallbackName
        }
        return "\(title) — \(fallbackName)"
    }

    /// Names the remembered area by its size, so it is obvious which area is
    /// about to be reused.
    static func lastAreaLabel(size: CGSize) -> String {
        "Last Area (\(Int(size.width.rounded())) × \(Int(size.height.rounded())) px)"
    }

    /// Secondary label describing which display hosts the remembered area.
    static func lastAreaSubtitle(displayName: String?) -> String? {
        guard let displayName, !displayName.isEmpty else { return nil }
        return "On \(displayName)"
    }

    /// A new area is drawn before anything records, so the button says so.
    static func startTitle(for selection: RecordingSelection?) -> String {
        selection == .region ? RecordingDialogText.selectArea : RecordingDialogText.startRecording
    }

    /// Keeps a preselected target only when it is actually listed, so Start
    /// Recording is never enabled for a window or display that has gone away
    /// since it was remembered.
    static func validPreselection(
        _ selection: RecordingSelection?,
        displayIDs: [CGDirectDisplayID],
        windowIDs: [CGWindowID]
    ) -> RecordingSelection? {
        switch selection {
        case .display(let displayID):
            return displayIDs.contains(displayID) ? selection : nil
        case .window(let window):
            return windowIDs.contains(window.windowID) ? selection : nil
        case .region, .lastRegion, .none:
            return selection
        }
    }

    static func windowMatchesSearch(appName: String?, windowTitle: String?, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let normalizedQuery = query.lowercased()
        return (appName ?? "").lowercased().contains(normalizedQuery)
            || (windowTitle ?? "").lowercased().contains(normalizedQuery)
    }

    /// Keeps the selected window only when it appears in the currently visible
    /// (search-filtered) window list, so Return / Start Recording never targets
    /// a window hidden by search.
    static func visibleWindowSelection(
        selectedWindowID: CGWindowID?,
        visibleWindowIDs: [CGWindowID]
    ) -> CGWindowID? {
        guard let selectedWindowID, visibleWindowIDs.contains(selectedWindowID) else {
            return nil
        }
        return selectedWindowID
    }

    /// Auto-selects the first matching window when a search query is active and
    /// the previous selection is absent or no longer visible.
    static func selectionAfterSearch(
        currentWindowID: CGWindowID?,
        filteredWindowIDs: [CGWindowID],
        query: String
    ) -> CGWindowID? {
        if let currentWindowID, filteredWindowIDs.contains(currentWindowID) {
            return currentWindowID
        }
        guard !query.isEmpty else { return currentWindowID }
        return filteredWindowIDs.first
    }

    /// Pressing Esc clears an active Window search query before closing the dialog.
    static func shouldClearSearchOnEscape(mode: RecordingPickerMode, searchText: String) -> Bool {
        mode == .window && !searchText.isEmpty
    }

    /// Inline pre-countdown camera warning shown in RecordingDialog when camera
    /// recording is enabled but access is denied or no camera is connected.
    static func cameraStatusWarning(
        recordCamera: Bool,
        authStatus: AVAuthorizationStatus,
        hasAvailableCamera: Bool
    ) -> String? {
        guard recordCamera else { return nil }
        switch authStatus {
        case .denied, .restricted:
            return RecordingDialogText.cameraAccessDenied
        case .authorized, .notDetermined:
            return hasAvailableCamera ? nil : RecordingDialogText.noCameraAvailable
        @unknown default:
            return nil
        }
    }
}

enum PickerNavigation {
    /// Columns the adaptive grid lays out at a given width. Mirrors the
    /// GridItem configuration, so arrow keys step by the row the user sees.
    static func columnCount(availableWidth: CGFloat, minimum: CGFloat, spacing: CGFloat) -> Int {
        guard availableWidth > 0, minimum > 0 else { return 1 }
        return max(1, Int((availableWidth + spacing) / (minimum + spacing)))
    }

    /// Next selected index for an arrow key. Movement is clamped rather than
    /// wrapped, so holding an arrow settles at an end instead of cycling.
    static func nextIndex(
        from index: Int?,
        direction: MoveCommandDirection,
        count: Int,
        columns: Int
    ) -> Int {
        guard count > 0 else { return 0 }
        guard let index else { return 0 }
        let step: Int
        switch direction {
        case .left: step = -1
        case .right: step = 1
        case .up: step = -max(1, columns)
        case .down: step = max(1, columns)
        @unknown default: step = 0
        }
        return min(max(0, index + step), count - 1)
    }
}

enum ThumbnailLoading {
    static let maxConcurrentCaptures = 6

    static func batches(
        count: Int,
        limit: Int = maxConcurrentCaptures
    ) -> [Range<Int>] {
        guard count > 0, limit > 0 else { return [] }
        return stride(from: 0, to: count, by: limit).map {
            $0..<min(count, $0 + limit)
        }
    }
}

/// Read-only snapshot wrapper for fanning ScreenCaptureKit objects (and the
/// NSImages made from them) out to concurrent thumbnail tasks. SCDisplay/
/// SCWindow/NSImage are not Sendable, but these are immutable snapshots that
/// are only read.
private struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
}

@MainActor
private enum AppIconCache {
    static let images: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    static func icon(bundleID: String) -> NSImage? {
        if let image = images.object(forKey: bundleID as NSString) {
            return image
        }
        guard
            let appURL = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: bundleID
            )
        else {
            return nil
        }
        let image = NSWorkspace.shared.icon(forFile: appURL.path(percentEncoded: false))
        images.setObject(image, forKey: bundleID as NSString)
        return image
    }
}

struct RecordingDialog: View {
    let onStart: (RecordingSelection, RecordingOverrides) -> Void
    let onCancel: () -> Void
    let onGrantAccess: () -> Void
    let onRefresh:
        @MainActor () async -> (
            displays: [SCDisplay],
            windows: [SCWindow],
            excludedApplications: [SCRunningApplication]
        )
    /// Output pixel size of the remembered area, when there is one to reuse.
    let lastRegionOutputSize: CGSize?
    /// Remembered area geometry (optional) used to show display name and preview thumbnail.
    let lastRegion: RecordingRegion?
    /// Explicit display name for the remembered area when not derived from `lastRegion`.
    let lastRegionDisplayName: String?

    private enum FocusField: Hashable {
        case picker
        case search
    }

    @State private var displays: [SCDisplay]
    @State private var windows: [SCWindow]
    @State private var excludedApplications: [SCRunningApplication]
    @State private var mode: RecordingPickerMode
    // Each tab keeps its own pick, so switching tabs never loses one.
    @State private var selectedDisplayID: CGDirectDisplayID?
    @State private var selectedWindow: SCWindow?
    @State private var reusesLastArea: Bool
    @State private var displayThumbnails: [CGDirectDisplayID: NSImage] = [:]
    @State private var windowThumbnails: [CGWindowID: NSImage] = [:]
    @State private var lastRegionThumbnail: NSImage?
    @State private var isLoading = true
    @State private var refreshToken = 0
    @State private var searchText = ""
    @State private var recordAudio: Bool
    @State private var recordCamera: Bool
    @State private var cameraAuthStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var levelMonitor = AudioLevelMonitor()
    /// Arrow keys reach onMoveCommand only through a focused view.
    @FocusState private var focusedField: FocusField?
    @Environment(\.displayScale) private var displayScale

    init(
        availableDisplays: [SCDisplay],
        availableWindows: [SCWindow],
        excludedApplications: [SCRunningApplication],
        initialSelection: RecordingSelection?,
        lastRegionOutputSize: CGSize?,
        initialOverrides: RecordingOverrides,
        onStart: @escaping (RecordingSelection, RecordingOverrides) -> Void,
        onCancel: @escaping () -> Void,
        onGrantAccess: @escaping () -> Void,
        onRefresh:
            @escaping @MainActor () async -> (
                displays: [SCDisplay],
                windows: [SCWindow],
                excludedApplications: [SCRunningApplication]
            ),
        lastRegion: RecordingRegion? = nil,
        lastRegionDisplayName: String? = nil,
        lastRegionThumbnail: NSImage? = nil
    ) {
        self.onStart = onStart
        self.onCancel = onCancel
        self.onGrantAccess = onGrantAccess
        self.onRefresh = onRefresh
        self.lastRegionOutputSize = lastRegionOutputSize
        self.lastRegion = lastRegion
        self.lastRegionDisplayName = lastRegionDisplayName
        _lastRegionThumbnail = State(initialValue: lastRegionThumbnail)
        _recordAudio = State(initialValue: initialOverrides.recordAudio ?? false)
        _recordCamera = State(initialValue: initialOverrides.recordCamera ?? false)
        _displays = State(initialValue: availableDisplays)
        _windows = State(initialValue: availableWindows)
        _excludedApplications = State(initialValue: excludedApplications)
        let preselection = RecordingDialogLogic.validPreselection(
            initialSelection,
            displayIDs: availableDisplays.map(\.displayID),
            windowIDs: availableWindows.map(\.windowID)
        )
        _mode = State(initialValue: RecordingPickerMode(selection: preselection))
        var displayID = availableDisplays.first?.displayID
        var window: SCWindow?
        switch preselection {
        case .display(let id):
            displayID = id
        case .window(let preselectedWindow):
            window = preselectedWindow
        case .region, .lastRegion, .none:
            break
        }
        _selectedDisplayID = State(initialValue: displayID)
        _selectedWindow = State(initialValue: window)
        _reusesLastArea = State(initialValue: preselection == .lastRegion && lastRegionOutputSize != nil)
    }

    private var selection: RecordingSelection? {
        switch mode {
        case .display:
            return selectedDisplayID.map { .display($0) }
        case .window:
            guard let selectedWindow,
                RecordingDialogLogic.visibleWindowSelection(
                    selectedWindowID: selectedWindow.windowID,
                    visibleWindowIDs: filteredWindows.map(\.windowID)
                ) != nil
            else {
                return nil
            }
            return .window(selectedWindow)
        case .area:
            return reusesLastArea && lastRegionOutputSize != nil ? .lastRegion : .region
        }
    }

    private var displayTitles: [String] {
        RecordingDialogLogic.displayTitles(names: RecordingDialogLogic.screenNames(for: displays.map(\.displayID)))
    }

    private var filteredWindows: [SCWindow] {
        guard !searchText.isEmpty else { return windows }
        return windows.filter { window in
            RecordingDialogLogic.windowMatchesSearch(
                appName: window.owningApplication?.applicationName,
                windowTitle: window.title,
                query: searchText
            )
        }
    }

    private let thumbnailSize = CGSize(width: 160, height: 100)
    private let displayThumbnailSize = CGSize(width: 240, height: 150)
    private static let gridMinimum: CGFloat = 160
    private static let gridSpacing: CGFloat = 12
    private static let gridWidth: CGFloat = 540 - 32
    private let columns = [
        GridItem(.adaptive(minimum: gridMinimum, maximum: 200), spacing: gridSpacing)
    ]

    /// Moves the arrow keys through the cards on the current tab.
    private func moveSelection(_ direction: MoveCommandDirection) {
        switch mode {
        case .display:
            let ids = displays.map(\.displayID)
            guard !ids.isEmpty else { return }
            let current = selectedDisplayID.flatMap { ids.firstIndex(of: $0) }
            let next = PickerNavigation.nextIndex(from: current, direction: direction, count: ids.count, columns: 2)
            selectedDisplayID = ids[next]
        case .window:
            let candidates = filteredWindows
            guard !candidates.isEmpty else { return }
            let current = selectedWindow.flatMap { selected in
                candidates.firstIndex { $0.windowID == selected.windowID }
            }
            let columns = PickerNavigation.columnCount(
                availableWidth: Self.gridWidth,
                minimum: Self.gridMinimum,
                spacing: Self.gridSpacing
            )
            let next = PickerNavigation.nextIndex(
                from: current,
                direction: direction,
                count: candidates.count,
                columns: columns
            )
            selectedWindow = candidates[next]
        case .area:
            guard lastRegionOutputSize != nil else { return }
            switch direction {
            case .left: reusesLastArea = false
            case .right: reusesLastArea = true
            default: return
            }
        }
    }

    var body: some View {
        Group {
            // ScreenCaptureKit lists no displays only when Reel cannot capture
            // at all, which in practice means the permission is not in effect.
            if displays.isEmpty {
                permissionNeeded
            } else {
                picker
            }
        }
        .frame(width: 540, height: 540)
        .task(id: refreshToken) {
            if refreshToken == 0 {
                await loadThumbnails()
            } else {
                await refresh()
            }
        }
    }

    private var permissionNeeded: some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: 16) {
                Image(systemName: "rectangle.dashed.badge.record")
                    .font(.system(size: 48))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(PermissionText.required)
                    .font(.title3)
                    .fontWeight(.semibold)
                Text(PermissionText.pickerExplainer)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(PermissionText.grantAccess, action: onGrantAccess)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 48)
            Spacer()
            Divider()
            HStack {
                Spacer()
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
    }

    private var cameraStatusWarning: String? {
        RecordingDialogLogic.cameraStatusWarning(
            recordCamera: recordCamera,
            authStatus: cameraAuthStatus,
            hasAvailableCamera: settings.selectedCamera != nil
        )
    }

    private var resolvedLastRegionDisplayName: String? {
        if let lastRegionDisplayName, !lastRegionDisplayName.isEmpty {
            return lastRegionDisplayName
        }
        guard let displayID = lastRegion?.displayID,
            let index = displays.firstIndex(where: { $0.displayID == displayID })
        else {
            return nil
        }
        let titles = displayTitles
        return titles.indices.contains(index) ? titles[index] : nil
    }

    private var picker: some View {
        VStack(spacing: 0) {
            Picker(RecordingDialogText.modeLabel, selection: $mode) {
                ForEach(RecordingPickerMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                if mode != .area {
                    refreshButton
                }
            }
            .padding(16)

            Group {
                switch mode {
                case .display:
                    displayGrid
                case .window:
                    windowList
                case .area:
                    areaOptions
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            Divider()

            // Changing the microphone or camera for one take should not mean
            // opening Settings and coming back.
            HStack(spacing: 10) {
                Text(RecordingDialogText.forThisRecording)
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack(spacing: 4) {
                    Toggle(
                        RecordingDialogText.recordAudio(source: settings.audioSource),
                        isOn: $recordAudio
                    )
                    if settings.audioSource.capturesMicrophone {
                        micDeviceMenu
                    }
                }

                HStack(spacing: 4) {
                    Toggle(RecordingDialogText.recordCamera, isOn: $recordCamera)
                    cameraDeviceMenu
                }

                if recordAudio, settings.audioSource.capturesMicrophone {
                    AudioLevelMeter(level: levelMonitor.level, isSilent: levelMonitor.isSilent)
                        .frame(width: 72)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            VStack(alignment: .leading, spacing: 4) {
                if recordAudio, settings.audioSource.capturesMicrophone {
                    AudioLevelStatusView(monitor: levelMonitor)
                }

                if let cameraWarning = cameraStatusWarning {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(cameraWarning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)

            HStack {
                Spacer()

                Button("Cancel") {
                    if RecordingDialogLogic.shouldClearSearchOnEscape(mode: mode, searchText: searchText) {
                        searchText = ""
                        focusedField = .picker
                    } else {
                        onCancel()
                    }
                }
                .keyboardShortcut(.cancelAction)

                Button(RecordingDialogLogic.startTitle(for: selection)) {
                    if let selection {
                        start(selection)
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
            .padding(16)
        }
        .background {
            keyboardShortcutButtons
        }
        .focusable()
        .focused($focusedField, equals: .picker)
        .onMoveCommand { moveSelection($0) }
        .onAppear {
            focusedField = .picker
            cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
            refreshMetering()
        }
        .onDisappear { levelMonitor.stop() }
        .onChange(of: mode) {
            if focusedField != .search {
                focusedField = .picker
            }
        }
        .onChange(of: searchText) {
            autoSelectSearchMatch()
        }
        .onChange(of: recordAudio) {
            refreshMetering()
            restorePickerFocusIfNotSearching()
        }
        .onChange(of: recordCamera) {
            cameraAuthStatus = AVCaptureDevice.authorizationStatus(for: .video)
            restorePickerFocusIfNotSearching()
        }
        .onChange(of: settings.audioSource) {
            refreshMetering()
        }
        .onChange(of: settings.audioDeviceID) {
            refreshMetering()
        }
    }

    /// Hidden keyboard-shortcut triggers for tab switching (⌘1/⌘2/⌘3), search focus (⌘F),
    /// and refresh (⌘R) without cluttering the layout.
    private var keyboardShortcutButtons: some View {
        Group {
            Button("") { mode = .display }
                .keyboardShortcut("1", modifiers: .command)
            Button("") { mode = .window }
                .keyboardShortcut("2", modifiers: .command)
            Button("") { mode = .area }
                .keyboardShortcut("3", modifiers: .command)
            Button("") {
                mode = .window
                focusedField = .search
            }
            .keyboardShortcut("f", modifiers: .command)
            Button("") {
                triggerRefresh()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isLoading)
        }
        .labelsHidden()
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private var micDeviceMenu: some View {
        let devices = settings.availableAudioDevices
        let selectedName = settings.selectedAudioDevice?.localizedName ?? RecordingDialogText.systemDefaultDevice
        return Menu {
            Button {
                settings.audioDeviceID = nil
            } label: {
                if settings.audioDeviceID == nil {
                    Label(RecordingDialogText.systemDefaultDevice, systemImage: "checkmark")
                } else {
                    Text(RecordingDialogText.systemDefaultDevice)
                }
            }
            if !devices.isEmpty {
                Divider()
                ForEach(devices, id: \.uniqueID) { device in
                    Button {
                        settings.audioDeviceID = device.uniqueID
                    } label: {
                        if settings.audioDeviceID == device.uniqueID {
                            Label(device.localizedName, systemImage: "checkmark")
                        } else {
                            Text(device.localizedName)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Microphone: \(selectedName)")
        .accessibilityLabel("Select microphone")
        .accessibilityValue(selectedName)
    }

    private var cameraDeviceMenu: some View {
        let cameras = settings.availableCameras
        let selectedName = settings.selectedCamera?.localizedName ?? RecordingDialogText.systemDefaultDevice
        return Menu {
            Button {
                settings.cameraDeviceID = nil
            } label: {
                if settings.cameraDeviceID == nil {
                    Label(RecordingDialogText.systemDefaultDevice, systemImage: "checkmark")
                } else {
                    Text(RecordingDialogText.systemDefaultDevice)
                }
            }
            if !cameras.isEmpty {
                Divider()
                ForEach(cameras, id: \.uniqueID) { camera in
                    Button {
                        settings.cameraDeviceID = camera.uniqueID
                    } label: {
                        if settings.cameraDeviceID == camera.uniqueID {
                            Label(camera.localizedName, systemImage: "checkmark")
                        } else {
                            Text(camera.localizedName)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Camera: \(selectedName)")
        .accessibilityLabel("Select camera")
        .accessibilityValue(selectedName)
    }

    private func restorePickerFocusIfNotSearching() {
        if focusedField != .search {
            focusedField = .picker
        }
    }

    private func autoSelectSearchMatch() {
        let visible = filteredWindows
        let nextID = RecordingDialogLogic.selectionAfterSearch(
            currentWindowID: selectedWindow?.windowID,
            filteredWindowIDs: visible.map(\.windowID),
            query: searchText
        )
        if let nextID {
            selectedWindow = visible.first { $0.windowID == nextID }
        } else if !searchText.isEmpty {
            selectedWindow = nil
        }
    }

    private func triggerRefresh() {
        guard !isLoading else { return }
        isLoading = true
        refreshToken &+= 1
    }

    private var refreshButton: some View {
        Button {
            triggerRefresh()
        } label: {
            Image(systemName: "arrow.clockwise")
        }
        .buttonStyle(.borderless)
        .disabled(isLoading)
        .help(RecordingDialogText.refreshHelp)
        .accessibilityLabel(RecordingDialogText.refresh)
    }

    private var displayGrid: some View {
        let titles = displayTitles
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 220, maximum: 250), spacing: Self.gridSpacing)],
                    spacing: Self.gridSpacing
                ) {
                    ForEach(Array(displays.enumerated()), id: \.element.displayID) { index, display in
                        let displayID = display.displayID
                        ThumbnailCard(
                            image: displayThumbnails[displayID],
                            title: titles[index],
                            badge: RecordingDialogLogic.displayResolutionBadge(
                                width: display.width,
                                height: display.height
                            ),
                            isSelected: selectedDisplayID == displayID,
                            isLoading: isLoading && displayThumbnails[displayID] == nil,
                            thumbnailHeight: 150,
                            action: {
                                selectedDisplayID = displayID
                                focusedField = .picker
                            },
                            onDoubleClick: { start(.display(displayID)) }
                        )
                        .id(displayID)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .onChange(of: selectedDisplayID) { _, newID in
                if let newID {
                    proxy.scrollTo(newID, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var windowList: some View {
        if windows.isEmpty {
            emptyState
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(spacing: 12) {
                HStack(spacing: 6) {
                    TextField(RecordingDialogText.search, text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .search)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                            focusedField = .picker
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .help(RecordingDialogText.clearSearch)
                        .accessibilityLabel(RecordingDialogText.clearSearch)
                    }
                }
                .padding(.horizontal, 16)

                if filteredWindows.isEmpty {
                    Text(RecordingDialogText.noSearchResults)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.horizontal, 16)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(filteredWindows, id: \.windowID) { window in
                                    ThumbnailCard(
                                        image: windowThumbnails[window.windowID],
                                        title: windowTitle(for: window),
                                        appIcon: appIcon(for: window),
                                        isSelected: selectedWindow?.windowID == window.windowID,
                                        isLoading: isLoading && windowThumbnails[window.windowID] == nil,
                                        action: {
                                            selectedWindow = window
                                            focusedField = .picker
                                        },
                                        onDoubleClick: { start(.window(window)) }
                                    )
                                    .id(window.windowID)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 16)
                        }
                        .onChange(of: selectedWindow?.windowID) { _, newID in
                            if let newID {
                                proxy.scrollTo(newID, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
    }

    private var areaOptions: some View {
        VStack(alignment: .leading, spacing: 16) {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: Self.gridSpacing),
                    GridItem(.flexible(), spacing: Self.gridSpacing),
                ],
                spacing: Self.gridSpacing
            ) {
                ThumbnailCard(
                    image: nil,
                    title: RecordingDialogText.newArea,
                    isSelected: !reusesLastArea || lastRegionOutputSize == nil,
                    isLoading: false,
                    placeholderSymbol: "rectangle.dashed",
                    thumbnailHeight: 150,
                    action: {
                        reusesLastArea = false
                        focusedField = .picker
                    },
                    onDoubleClick: { start(.region) }
                )
                if let lastRegionOutputSize {
                    ThumbnailCard(
                        image: lastRegionThumbnail,
                        title: RecordingDialogLogic.lastAreaLabel(size: lastRegionOutputSize),
                        subtitle: RecordingDialogLogic.lastAreaSubtitle(displayName: resolvedLastRegionDisplayName),
                        isSelected: reusesLastArea,
                        isLoading: false,
                        placeholderSymbol: "arrow.counterclockwise",
                        thumbnailHeight: 150,
                        action: {
                            reusesLastArea = true
                            focusedField = .picker
                        },
                        onDoubleClick: { start(.lastRegion) }
                    )
                }
            }

            Text(selection == .lastRegion ? RecordingDialogText.lastAreaHint : RecordingDialogText.newAreaHint)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
    }

    /// Shown in place of the window grid when no windows are open.
    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(RecordingDialogText.noWindows)
                .font(.subheadline)
            Text(RecordingDialogText.noWindowsHint)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(RecordingDialogText.refresh) {
                triggerRefresh()
            }
            .disabled(isLoading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    private func start(_ selection: RecordingSelection) {
        onStart(
            selection,
            RecordingOverrides(recordAudio: recordAudio, recordCamera: recordCamera)
        )
    }

    private func refreshMetering() {
        guard recordAudio, settings.audioSource.capturesMicrophone else {
            levelMonitor.stop()
            return
        }
        levelMonitor.start(device: settings.selectedAudioDevice)
    }

    private func refresh() async {
        isLoading = true
        let content = await onRefresh()
        guard !Task.isCancelled else { return }
        displays = content.displays
        windows = content.windows
        excludedApplications = content.excludedApplications
        // Keep existing thumbnails on screen while fresh captures load so
        // refreshing does not flash blank placeholders.
        let validDisplayIDs = Set(displays.map(\.displayID))
        let validWindowIDs = Set(windows.map(\.windowID))
        displayThumbnails = displayThumbnails.filter { validDisplayIDs.contains($0.key) }
        windowThumbnails = windowThumbnails.filter { validWindowIDs.contains($0.key) }
        // Replace a selected window with the refreshed ScreenCaptureKit
        // snapshot so resizing and other metadata changes reach the recorder.
        if let selected = selectedWindow {
            selectedWindow = windows.first { $0.windowID == selected.windowID }
        }
        if let displayID = selectedDisplayID, !displays.contains(where: { $0.displayID == displayID }) {
            selectedDisplayID = displays.first?.displayID
        }
        await loadThumbnails()
    }

    /// Captures all thumbnails concurrently. Each child task runs on the
    /// main actor, but the SCScreenshotManager calls suspend, so the actual
    /// captures overlap instead of loading one by one.
    private func loadThumbnails() async {
        let size = thumbnailSize
        let displaySize = displayThumbnailSize
        let scale = displayScale
        let boxedExcludedApplications = UncheckedSendable(value: excludedApplications)

        await withTaskGroup(of: UncheckedSendable<(CGDirectDisplayID, NSImage)>?.self) { group in
            for display in displays {
                let displayID = display.displayID
                let boxed = UncheckedSendable(value: display)
                group.addTask {
                    guard
                        let image = await ThumbnailCapture.captureDisplay(
                            boxed.value,
                            excludingApplications: boxedExcludedApplications.value,
                            maxSize: displaySize,
                            scale: scale
                        )
                    else {
                        return nil
                    }
                    return UncheckedSendable(value: (displayID, image))
                }
            }
            for await result in group {
                guard !Task.isCancelled else { return }
                if let result {
                    displayThumbnails[result.value.0] = result.value.1
                }
            }
        }

        if let lastRegion,
            lastRegionThumbnail == nil,
            let display = displays.first(where: { $0.displayID == lastRegion.displayID })
        {
            let boxedDisplay = UncheckedSendable(value: display)
            let regionRect = lastRegion.rect
            let regionImage = await ThumbnailCapture.captureRegion(
                boxedDisplay.value,
                rect: regionRect,
                excludingApplications: boxedExcludedApplications.value,
                maxSize: displaySize,
                scale: scale
            )
            if !Task.isCancelled, let regionImage {
                lastRegionThumbnail = regionImage
            }
        }

        for batch in ThumbnailLoading.batches(count: windows.count) {
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: UncheckedSendable<(CGWindowID, NSImage)>?.self) { group in
                for index in batch {
                    let boxed = UncheckedSendable(value: windows[index])
                    group.addTask {
                        guard
                            let image = await ThumbnailCapture.captureWindow(
                                boxed.value,
                                maxSize: size,
                                scale: scale
                            )
                        else {
                            return nil
                        }
                        return UncheckedSendable(value: (boxed.value.windowID, image))
                    }
                }
                for await result in group {
                    guard !Task.isCancelled else { return }
                    if let result {
                        windowThumbnails[result.value.0] = result.value.1
                    }
                }
            }
        }

        guard !Task.isCancelled else { return }
        isLoading = false
    }

    private func windowTitle(for window: SCWindow) -> String {
        RecordingDialogLogic.windowTitle(
            appName: window.owningApplication?.applicationName,
            windowTitle: window.title
        )
    }

    private func appIcon(for window: SCWindow) -> NSImage? {
        guard let bundleID = window.owningApplication?.bundleIdentifier else {
            return nil
        }
        return AppIconCache.icon(bundleID: bundleID)
    }
}

struct ThumbnailCard: View {
    let image: NSImage?
    let title: String
    var subtitle: String? = nil
    var badge: String? = nil
    var appIcon: NSImage? = nil
    let isSelected: Bool
    let isLoading: Bool
    var placeholderSymbol = "rectangle.dashed"
    var thumbnailHeight: CGFloat = 100
    let action: () -> Void
    var onDoubleClick: (() -> Void)? = nil

    /// A real button rather than stacked tap gestures: those made every
    /// single click wait to see whether a second one followed, and left the
    /// card unreachable from the keyboard.
    var body: some View {
        Button(action: action) {
            card
        }
        .buttonStyle(.plain)
        .help(subtitle.map { "\(title)\n\($0)" } ?? title)
        .accessibilityLabel(subtitle.map { "\(title), \($0)" } ?? title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .simultaneousGesture(
            TapGesture(count: 2).onEnded { onDoubleClick?() }
        )
    }

    private var card: some View {
        VStack(spacing: 4) {
            ZStack {
                // A faint fill rather than the control background, which
                // matches the window and left icon-only cards without a box.
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.primary.opacity(0.06))
                    .frame(height: thumbnailHeight)

                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxHeight: thumbnailHeight - 4)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                } else if isLoading {
                    ProgressView()
                        .scaleEffect(0.6)
                } else {
                    Image(systemName: placeholderSymbol)
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.black.opacity(0.65)))
                        .padding(6)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 3)
            )

            VStack(spacing: 1) {
                HStack(spacing: 4) {
                    if let appIcon {
                        Image(nsImage: appIcon)
                            .resizable()
                            .frame(width: 14, height: 14)
                    }
                    Text(title)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundColor(isSelected ? .accentColor : .primary)

                if let subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .contentShape(Rectangle())
    }
}
