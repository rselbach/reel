import AVKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import os.log

private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel",
    category: "PostRecordingView"
)

extension Notification.Name {
    /// Posted by PreviewWindow when the user presses ⌘C and no text field is active.
    /// `object` may be the target `NSWindow` or nil for the key window.
    static let reelPreviewCopyRequested = Notification.Name("reelPreviewCopyRequested")
    /// Posted when closing a preview window during an active export is confirmed.
    /// `object` may be the target `NSWindow` or nil for the key window.
    static let reelPreviewCancelExportRequested = Notification.Name(
        "reelPreviewCancelExportRequested"
    )
}

struct VideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerLayerView, context: Context) {
        nsView.player = player
    }

    static func dismantleNSView(_ nsView: PlayerLayerView, coordinator: ()) {
        nsView.player = nil
    }
}

/// Shows the player's video and nothing else. AVPlayerView would add Live
/// Text, which makes text in a paused frame selectable, and its own Space,
/// J, K, L, and arrow keys, which play straight through deleted clips.
final class PlayerLayerView: NSView {
    private let playerLayer = AVPlayerLayer()

    var player: AVPlayer? {
        get { playerLayer.player }
        set { playerLayer.player = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func makeBackingLayer() -> CALayer {
        playerLayer
    }
}

enum PlaybackIntent: Equatable {
    case paused
    case playing
}

enum PostRecordingText {
    static let loading = "Loading..."
    static let revealInFinder = "Reveal in Finder"
    static let revealOriginalInFinder = "Reveal Original in Finder"
    static let unexportedEditsNotice =
        "Edits saved in Reel — Export, Copy, or Share to produce an edited file"
    static let copy = "Copy"
    static let copyAsGIF = "Copy as GIF"
    static let copied = "Copied!"
    static let copyHelp = "Copy the recording, with your edits, to paste into Slack, Mail, or Finder (⌘C)"
    static let share = "Share"
    static let shareHelp = "Share the recording, with your edits"
    static let more = "More"
    static let undo = "Undo"
    static let redo = "Redo"
    static let revertToOriginal = "Revert to Original..."
    static let revertConfirmationTitle = "Revert to Original?"
    static let revertConfirmationMessage =
        "This removes all trims, cuts, and zoom scenes. You can still Undo this action while the preview stays open."
    static let confirmRevert = "Revert"
    static let delete = "Move to Trash..."
    static let confirmDelete = "Move to Trash"
    static let timeline = "Timeline"
    static let timelineHelp = "Drag either end to trim. To remove a middle part, split around it and delete it."
    static let split = "Split"
    static let splitHelp = "Split the clip at the playhead (⌘B)"
    static let addZoom = "Zoom"
    static let addZoomHelp = "Add a zoom scene at the playhead (Z)"
    static let deleteZoom = "Delete Zoom"
    static let cleanUpZooms = "Clean Up Zooms"
    static let cleanUpZoomsHelp = "Remove or trim zoom scenes that overlap deleted clips"
    static let trimStart = "Trim start"
    static let trimEnd = "Trim end"
    static let trimHandleHelp =
        "Drag to trim, or press I or O to trim to the playhead. Trimmed footage stays on the timeline so you can restore it."
    static let splitClipAtPlayhead = "Split Clip at Playhead"
    static let deleteClip = "Delete Clip"
    static let restoreClip = "Restore Clip"
    static let clip = "Clip"
    static let deletedClip = "Deleted clip"
    static let deleted = "Deleted"
    static let clipHint = "Select this clip to delete or restore it."
    static let zoomLane = "Zoom lane"
    static let zoomLaneEmpty = "Drag to add a 150% zoom"
    static let zoomLaneHint = "Drag empty space to create a zoom scene lasting at least 0.25 seconds."
    static let zoomScene = "Zoom scene"
    static let zoomSceneHint = "Select this scene to set its focal point."
    static let addZoomSceneAtPlayhead = "Add Zoom Scene at Playhead"
    static let deleteZoomScene = "Delete Zoom Scene"
    static let zoomSettings = "Zoom Settings..."
    static let editClipFailedTitle = "Could Not Edit Timeline"
    static let splitClipFailedMessage =
        "Move the playhead at least 0.05 seconds from either edge of a clip, then split again."
    static let deleteClipFailedMessage =
        "The edited recording must keep at least 0.5 seconds."
    static let playhead = "Playhead"
    static let playheadHint = "Drag to seek. Split to cut the clip here."
    static let backFiveSeconds = "Back 5 seconds"
    static let forwardFiveSeconds = "Forward 5 seconds"
    static let play = "Play"
    static let pause = "Pause"
    static let playHelp = "Play or pause (Space). J, K, and L play backward, pause, and play forward."
    static let mute = "Mute"
    static let unmute = "Unmute"
    static let editedPlaybackTime = "Edited playback time"
    static let export = "Export"
    static let exportEdited = "Edited Video..."
    static let exportEditedHelp = "Full size, with your edits"
    static let export1080p = "Smaller Copy (1080p)..."
    static let export1080pHelp = "Balanced size and sharpness"
    static let exportSmaller = "Smaller Copy (720p)..."
    static let exportSmallerHelp = "For chat, issues, and pull requests"
    static let exportGIF = "Animated GIF..."
    static let exportGIFHelp = "Silent and looping, for READMEs and issues"
    static let exporting = "Exporting"
    static let preparingToCopy = "Preparing to Copy…"
    static let preparingToShare = "Preparing to Share…"
    static let preparingGIF = "Preparing GIF…"
    static let cancelExport = "Cancel"
    static let done = "Done"
    static let recordAgain = "Record Again"
    static let discardAndRecordAgain = "Discard & Record Again"
    static let changeTarget = "Change Target..."
    static let deleteConfirmationTitle = "Move recording to Trash?"
    static let deleteConfirmationMessage = "You can recover it from the Trash."
}

enum GIFExport {
    static let frameRate: Double = 12
    static let maxWidth: CGFloat = 800
    static let maxFrames = 300
    static let maxFullRateDuration: Double = Double(maxFrames) / frameRate

    static func frames(edit: TimelineEdit) -> (times: [Double], delay: Double) {
        let duration = edit.editedDuration
        guard duration > 0 else { return ([], 1 / frameRate) }

        let ideal = Int((duration * frameRate).rounded())
        let count = min(maxFrames, max(1, ideal))
        let spacing = duration / Double(count)

        let times = (0..<count).compactMap {
            edit.sourceTime(forEditedTime: spacing * Double($0))
        }
        return (times, spacing)
    }

    static func effectiveFrameRate(for edit: TimelineEdit) -> Double {
        let duration = edit.editedDuration
        guard duration > 0 else { return frameRate }
        let ideal = Int((duration * frameRate).rounded())
        let count = min(maxFrames, max(1, ideal))
        return Double(count) / duration
    }

    static func reducedFrameRateWarning(for edit: TimelineEdit) -> String? {
        guard edit.editedDuration > maxFullRateDuration else { return nil }
        let fps = effectiveFrameRate(for: edit)
        return String(format: "Over 25s — frame rate drops to %.1f fps", fps)
    }
}

enum ExportFileNaming {
    static func temporaryURL(for outputURL: URL, identifier: String = UUID().uuidString) -> URL {
        let fileExtension = outputURL.pathExtension
        return
            outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(
                ".\(outputURL.deletingPathExtension().lastPathComponent)-\(identifier).\(fileExtension)"
            )
    }
}

struct ExportedVideo: Equatable {
    let edit: TimelineEdit
    let url: URL
}

enum PostRecordingLogic {
    static func canExport(edit: TimelineEdit?, isExporting: Bool) -> Bool {
        guard let edit else { return false }
        return edit.editedDuration > 0 && !isExporting
    }

    /// The file drag and Copy hand out: the recording itself until the
    /// timeline is edited, then the latest video exported from exactly this
    /// edit. Nil while the edits exist only in the preview, since the
    /// original would not match what the preview shows.
    static func shareURL(
        original: URL,
        edit: TimelineEdit?,
        exportedVideo: ExportedVideo?,
        fileExists: (URL) -> Bool = { _ in true }
    ) -> URL? {
        guard let edit, edit.hasMeaningfulChanges else { return original }
        guard let exportedVideo, exportedVideo.edit == edit, fileExists(exportedVideo.url) else { return nil }
        return exportedVideo.url
    }

    static func existingShareURL(
        original: URL,
        edit: TimelineEdit?,
        exportedVideo: ExportedVideo?
    ) -> URL? {
        shareURL(original: original, edit: edit, exportedVideo: exportedVideo) {
            FileManager.default.fileExists(atPath: $0.path(percentEncoded: false))
        }
    }

    /// Continuous focal-point and zoom-settings drags only change parameters
    /// of existing zoom scenes, so saving their xattr can be debounced.
    static func shouldDebounceSave(from previous: TimelineEdit, to current: TimelineEdit) -> Bool {
        previous.clips == current.clips
            && previous.zoomScenes.map(\.id) == current.zoomScenes.map(\.id)
            && previous.zoomScenes.map(\.span) == current.zoomScenes.map(\.span)
    }
}

enum ShareTempStorage {
    static var rootDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Reel Shares", isDirectory: true)
    }

    static func makeFolder(in root: URL = rootDirectory) -> URL {
        root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    static func isManagedShareFolder(_ folder: URL, in root: URL = rootDirectory) -> Bool {
        let normalizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let normalizedFolder = folder.standardizedFileURL.resolvingSymlinksInPath()
        return normalizedFolder != normalizedRoot && normalizedFolder.deletingLastPathComponent() == normalizedRoot
    }

    static func removeFolderIfManaged(_ folder: URL, in root: URL = rootDirectory) {
        guard isManagedShareFolder(folder, in: root) else { return }
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) else { return }
        do {
            try FileManager.default.removeItem(at: folder)
        } catch {
            let folderPath = folder.path(percentEncoded: false)
            let message = error.localizedDescription
            logger.error("Failed to remove share folder \(folderPath, privacy: .public): \(message, privacy: .public)")
        }
    }

    static func removeManagedParentFolder(of fileURL: URL, in root: URL = rootDirectory) {
        removeFolderIfManaged(fileURL.deletingLastPathComponent(), in: root)
    }

    static func cleanupStaleShareFolders(
        olderThan age: TimeInterval = 24 * 60 * 60,
        now: Date = .now,
        in root: URL = rootDirectory
    ) {
        guard
            let entries = try? FileManager.default.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
        else { return }

        for entry in entries where isManagedShareFolder(entry, in: root) {
            let values = try? entry.resourceValues(
                forKeys: [.contentModificationDateKey, .creationDateKey, .isDirectoryKey]
            )
            guard values?.isDirectory == true else { continue }
            let timestamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            if now.timeIntervalSince(timestamp) >= age {
                removeFolderIfManaged(entry, in: root)
            }
        }
    }
}

/// Hands out the file that Copy, Share, and a drag of the title bar's icon
/// share: the recording itself until it is edited, then a video rendered
/// from the edits. The preview fills in the closures.
@MainActor
final class PreviewShareSource {
    /// The file to share if it exists already, without rendering.
    var readyFile: () -> URL? = { nil }
    /// The file to share, rendering the edits first if needed.
    var file: () async throws -> URL = { throw CancellationError() }
    /// What the shared file is called.
    var fileName: () -> String = { "Recording.mp4" }

    func shareableFile() async throws -> URL {
        try await file()
    }

    func reset() {
        readyFile = { nil }
        file = { throw CancellationError() }
        fileName = { "Recording.mp4" }
    }
}

/// Shares the preview's file through the system share menu, which asks for
/// it only once a service is chosen, so the edits render only when needed.
struct SharedRecording: Transferable {
    let source: PreviewShareSource

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Movie) { recording in
            SentTransferredFile(try await recording.source.shareableFile())
        }
    }
}

/// Lets the Edit menu's Undo and Redo reach a preview's timeline, whose
/// history lives in SwiftUI state. The preview fills in the closures.
@MainActor
final class PreviewUndoCommands {
    var canUndo: () -> Bool = { false }
    var canRedo: () -> Bool = { false }
    var undoActionName: () -> String? = { nil }
    var redoActionName: () -> String? = { nil }
    var undo: () -> Void = {}
    var redo: () -> Void = {}

    func reset() {
        canUndo = { false }
        canRedo = { false }
        undoActionName = { nil }
        redoActionName = { nil }
        undo = {}
        redo = {}
    }
}

private enum ExportActivity {
    case exporting
    case preparingCopy
    case preparingShare
    case preparingGIF

    var label: String {
        switch self {
        case .exporting:
            return PostRecordingText.exporting
        case .preparingCopy:
            return PostRecordingText.preparingToCopy
        case .preparingShare:
            return PostRecordingText.preparingToShare
        case .preparingGIF:
            return PostRecordingText.preparingGIF
        }
    }
}

private struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            onWindow(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            onWindow(nsView.window)
        }
    }
}

struct PostRecordingView: View {
    let videoURL: URL
    let undoCommands: PreviewUndoCommands
    let shareSource: PreviewShareSource
    let onDismiss: () -> Void
    let onRevealInFinder: () -> Void
    let onRecordAgain: () -> Void
    let onChangeTarget: () -> Void
    let onDelete: () -> Void
    var targetName: String? = nil
    var onDiscardAndRecordAgain: (() -> Void)? = nil
    var onExportingStateChanged: ((Bool) -> Void)? = nil

    @State private var hostWindow: NSWindow?
    @State private var player: AVPlayer?
    @State private var timeObserver: Any?
    @State private var endOfPlaybackObserver: NSObjectProtocol?
    @State private var deletedClipBoundaryObservers: [Any] = []
    @State private var durationLoadTask: Task<Void, Never>?
    @State private var frameRateLoadTask: Task<Void, Never>?
    @State private var cursorLoadTask: Task<Void, Never>?
    @State private var zoomCompositionTask: Task<Void, Never>?
    @State private var saveEditTask: Task<Void, Never>?
    @State private var pendingSaveEdit: TimelineEdit?
    @State private var isCleanedUp = false
    @State private var edit: TimelineEdit?
    @State private var draftEdit: TimelineEdit?
    @State private var cursorTimeline: CursorTimeline = .empty
    @State private var history = TimelineHistory()
    @State private var exportedVideo: ExportedVideo?
    @State private var currentTime: Double = 0
    @State private var playbackIntent: PlaybackIntent = .paused
    @State private var playbackRate: Float = 0
    @State private var isMuted = false
    @State private var volume: Float = 1
    @State private var showHundredths = false
    /// One frame of the recording, for the arrow keys.
    @State private var frameDuration: Double = 1.0 / 30
    /// While a timeline drag shows frames from footage that may be deleted,
    /// playback must not move the playhead back onto kept footage.
    @State private var isScrubbing = false
    @State private var resumePlaybackAfterScrub = false
    @State private var timelineSelection: TimelineSelection = .none
    @State private var isExporting = false
    @State private var activeExportActivity: ExportActivity = .exporting
    /// How far the file being written has got; nil while nothing is written.
    @State private var exportProgress: Double?
    /// The file the last export wrote, until the edit changes.
    @State private var lastExportURL: URL?
    @State private var exportWarning: String?
    @State private var exportTask: Task<Void, Never>?
    @State private var copyTask: Task<Void, Never>?
    @State private var justCopiedResetTask: Task<Void, Never>?
    /// Rendering the edits for Copy, Share, or a drag, so later requests for
    /// the same edit wait for it instead of starting another.
    @State private var shareRender: (edit: TimelineEdit, task: Task<URL, Error>)?
    @State private var showDeleteConfirmation = false
    @State private var showRevertConfirmation = false
    @State private var exportError: String?
    @State private var justCopied = false

    var body: some View {
        VStack(spacing: 14) {
            if !isScrubbing, case .zoomScene(let sceneID) = timelineSelection,
                let edit, let scene = edit.zoomScene(id: sceneID)
            {
                ZoomFocusEditor(
                    videoURL: videoURL,
                    sourceTime: min(currentTime, max(0, edit.sourceDuration - frameDuration)),
                    focalPoint: scene.focalPoint,
                    scale: scene.settings.level.scale,
                    onChange: { point in
                        updateZoomFocalPoint(point, sceneID: sceneID)
                    }
                )
                .frame(minWidth: 700, minHeight: 300, maxHeight: .infinity)
                .layoutPriority(1)
                .disabled(isExporting)
            } else if let player {
                VideoPlayerView(player: player)
                    .frame(minWidth: 700, minHeight: 300, maxHeight: .infinity)
                    .layoutPriority(1)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !isExporting else { return }
                        togglePlayback()
                    }
            } else {
                ProgressView(PostRecordingText.loading)
                    .frame(minWidth: 700, minHeight: 300, maxHeight: .infinity)
                    .layoutPriority(1)
            }

            PlaybackTransport(
                intent: playbackIntent,
                playbackRate: playbackRate,
                currentTime: editedCurrentTime,
                duration: displayedDuration,
                showHundredths: showHundredths,
                isMuted: Binding(
                    get: { isMuted },
                    set: { setMuted($0) }
                ),
                volume: Binding(
                    get: { volume },
                    set: { setVolume($0) }
                ),
                isEnabled: player != nil && edit != nil && !isExporting,
                onTogglePlayback: togglePlayback,
                onSkip: skipEditedSeconds
            )
            .padding(.horizontal)
            .background {
                playbackShortcuts
            }

            if let loadedEdit = edit {
                PostRecordingTimelineView(
                    videoURL: videoURL,
                    edit: Binding(
                        get: { self.edit ?? loadedEdit },
                        set: { applyEdit($0) }
                    ),
                    currentSourceTime: $currentTime,
                    selection: $timelineSelection,
                    onSeek: seekPlayer,
                    onScrub: scrub,
                    onSelectZoomScene: selectZoomScene,
                    cursorTimeline: cursorTimeline,
                    canClearSelectionOnEscape: !isExporting,
                    onDraftEditChanged: { draftEdit = $0 }
                )
                .padding(.horizontal)
                .disabled(isExporting)
            }

            HStack(spacing: 12) {
                Menu {
                    Button(PostRecordingText.changeTarget, action: onChangeTarget)
                    if let onDiscardAndRecordAgain {
                        Divider()
                        Button(PostRecordingText.discardAndRecordAgain, role: .destructive) {
                            onDiscardAndRecordAgain()
                        }
                    }
                } label: {
                    Text(PostRecordingText.recordAgain)
                } primaryAction: {
                    onRecordAgain()
                }
                .fixedSize()
                .keyboardShortcut("r", modifiers: .command)
                .help(recordAgainHelp)
                .disabled(isExporting)

                // The space stays when there is no status, keeping Done at
                // the trailing edge.
                Color.clear
                    .frame(maxWidth: .infinity)
                    .overlay { statusLine }

                if hasUnexportedEdits {
                    Button(PostRecordingText.done) {
                        onDismiss()
                    }
                    .buttonStyle(.bordered)
                    .disabled(isExporting)
                } else {
                    Button(PostRecordingText.done) {
                        onDismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isExporting)
                }
            }
            // Fixed, so a status message never moves the video or timeline.
            .frame(height: 30)
            .padding(.horizontal)
        }
        .background {
            WindowAccessor { window in
                hostWindow = window
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button {
                    undoEdit()
                } label: {
                    Label(undoButtonLabel, systemImage: "arrow.uturn.backward")
                }
                .help(undoButtonLabel)
                .disabled(!canUndo)

                Button {
                    redoEdit()
                } label: {
                    Label(redoButtonLabel, systemImage: "arrow.uturn.forward")
                }
                .help(redoButtonLabel)
                .disabled(!canRedo)

                draggableFileChip
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button(PostRecordingText.copy) {
                        copyToPasteboard()
                    }
                    Button(PostRecordingText.copyAsGIF) {
                        copyGIFToPasteboard()
                    }
                } label: {
                    Label(
                        justCopied ? PostRecordingText.copied : PostRecordingText.copy,
                        systemImage: justCopied ? "checkmark" : "doc.on.doc"
                    )
                } primaryAction: {
                    copyToPasteboard()
                }
                .help(PostRecordingText.copyHelp)
                .disabled(isExporting || edit == nil)

                ShareLink(
                    item: SharedRecording(source: shareSource),
                    preview: SharePreview(shareFileName)
                ) {
                    Label(PostRecordingText.share, systemImage: "square.and.arrow.up")
                }
                .help(PostRecordingText.shareHelp)
                .disabled(isExporting || edit == nil)

                exportMenu

                Menu {
                    Button(
                        hasEdits ? PostRecordingText.revealOriginalInFinder : PostRecordingText.revealInFinder,
                        action: onRevealInFinder
                    )
                    if hasEdits {
                        Button(PostRecordingText.revertToOriginal) {
                            showRevertConfirmation = true
                        }
                    }
                    Divider()
                    Button(PostRecordingText.delete, role: .destructive) {
                        showDeleteConfirmation = true
                    }
                } label: {
                    Label(PostRecordingText.more, systemImage: "ellipsis.circle")
                }
                .help(PostRecordingText.more)
                .disabled(isExporting)
            }
        }
        .padding()
        .frame(minWidth: 780, minHeight: 700)
        .alert(PostRecordingText.deleteConfirmationTitle, isPresented: $showDeleteConfirmation) {
            Button(PostRecordingText.confirmDelete, role: .destructive) {
                onDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(PostRecordingText.deleteConfirmationMessage)
        }
        .alert(PostRecordingText.revertConfirmationTitle, isPresented: $showRevertConfirmation) {
            Button(PostRecordingText.confirmRevert, role: .destructive) {
                revertToOriginal()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(PostRecordingText.revertConfirmationMessage)
        }
        .onAppear {
            setupPlayer()
            connectUndoCommands()
            connectShareSource()
        }
        .onChange(of: isExporting) { _, exporting in
            onExportingStateChanged?(exporting)
        }
        .onReceive(NotificationCenter.default.publisher(for: .reelPreviewCopyRequested)) { notification in
            guard matchesNotificationWindow(notification) else { return }
            guard !isExporting, edit != nil else { return }
            copyToPasteboard()
        }
        .onReceive(NotificationCenter.default.publisher(for: .reelPreviewCancelExportRequested)) { notification in
            guard matchesNotificationWindow(notification) else { return }
            cancelActiveExport()
        }
        .onChange(of: edit) { previousEdit, changedEdit in
            lastExportURL = nil
            exportWarning = nil
            guard let changedEdit else {
                timelineSelection = .none
                player?.currentItem?.videoComposition = nil
                return
            }
            timelineSelection = timelineSelection.validated(for: changedEdit)
            if let previousEdit {
                scheduleSaveEdit(changedEdit, from: previousEdit)
            }
            if previousEdit?.clips != changedEdit.clips {
                refreshDeletedClipBoundaryObservers()
            }
            if previousEdit?.zoomScenes != changedEdit.zoomScenes {
                refreshZoomPreviewComposition(scenes: changedEdit.zoomScenes)
            }
        }
        .onChange(of: timelineSelection) { previousSelection, changedSelection in
            if case .zoomScene = previousSelection, case .zoomScene = changedSelection {
                return
            }
            guard case .zoomScene = previousSelection else { return }
            guard playbackIntent == .paused else { return }
            if let edit, edit.editedTime(forSourceTime: currentTime) == nil {
                seekPlayer(to: currentTime)
            }
        }
        .onDisappear {
            flushPendingSaveEdit()
            cancelActiveExport()
            justCopiedResetTask?.cancel()
            justCopiedResetTask = nil
            if isExporting {
                isExporting = false
                onExportingStateChanged?(false)
            }
            undoCommands.reset()
            shareSource.reset()
            cleanupPlayer()
        }
    }

    private func matchesNotificationWindow(_ notification: Notification) -> Bool {
        if let targetWindow = notification.object as? NSWindow {
            return targetWindow === hostWindow
        }
        return hostWindow?.isKeyWindow == true || hostWindow == nil
    }

    private func cancelActiveExport() {
        exportTask?.cancel()
        exportTask = nil
        copyTask?.cancel()
        copyTask = nil
        shareRender?.task.cancel()
        shareRender = nil
    }

    private var hasEdits: Bool {
        edit?.hasMeaningfulChanges == true
    }

    private var hasUnexportedEdits: Bool {
        guard let edit, edit.hasMeaningfulChanges else { return false }
        if let exportedVideo, exportedVideo.edit == edit {
            return false
        }
        return lastExportURL == nil
    }

    private var displayedDuration: Double {
        (draftEdit ?? edit)?.editedDuration ?? 0
    }

    private var undoButtonLabel: String {
        if let name = history.undoActionName {
            return "\(PostRecordingText.undo) \(name)"
        }
        return PostRecordingText.undo
    }

    private var redoButtonLabel: String {
        if let name = history.redoActionName {
            return "\(PostRecordingText.redo) \(name)"
        }
        return PostRecordingText.redo
    }

    private var recordAgainHelp: String {
        if let targetName, !targetName.isEmpty {
            return "Record \(targetName) again (⌘R)"
        }
        return "Record again (⌘R)"
    }

    private var draggableFileChip: some View {
        HStack(spacing: 4) {
            Image(systemName: "film")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(shareFileName)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule()
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    Capsule()
                        .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                )
        )
        .draggable(SharedRecording(source: shareSource))
        .help("Drag to share \(shareFileName) into another app")
        .accessibilityLabel("Draggable recording \(shareFileName)")
    }

    private var shareURL: URL? {
        PostRecordingLogic.existingShareURL(original: videoURL, edit: edit, exportedVideo: exportedVideo)
    }

    /// Export progress, the last error, the file just saved, or an honest
    /// notice about unexported edits, one at a time in the bottom bar.
    @ViewBuilder
    private var statusLine: some View {
        if let exportProgress {
            HStack(spacing: 8) {
                Text("\(activeExportActivity.label) \(Int((exportProgress * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                ProgressView(value: exportProgress)
                    .frame(width: 120)
                    .accessibilityLabel(activeExportActivity.label)
                Button(PostRecordingText.cancelExport) {
                    cancelActiveExport()
                }
                .keyboardShortcut(.cancelAction)
            }
        } else if let lastExportURL {
            exportedNote(for: lastExportURL, warning: exportWarning)
        } else if let exportError {
            Text(exportError)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
                .truncationMode(.middle)
        } else if hasUnexportedEdits {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(PostRecordingText.unexportedEditsNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    @ViewBuilder
    private var exportMenu: some View {
        let menu = Menu(PostRecordingText.export) {
            Button {
                startExport(.video(.source, suffix: "edited"))
            } label: {
                Text(PostRecordingText.exportEdited)
                Text(PostRecordingText.exportEditedHelp)
            }
            .disabled(!hasEdits)

            Button {
                startExport(.video(.p1080, suffix: "1080p"))
            } label: {
                Text(PostRecordingText.export1080p)
                Text(PostRecordingText.export1080pHelp)
            }

            Button {
                startExport(.video(.p720, suffix: "720p"))
            } label: {
                Text(PostRecordingText.exportSmaller)
                Text(PostRecordingText.exportSmallerHelp)
            }

            Button {
                startExport(.gif)
            } label: {
                Text(PostRecordingText.exportGIF)
                if let edit, let warning = GIFExport.reducedFrameRateWarning(for: edit) {
                    Text(warning)
                } else {
                    Text(PostRecordingText.exportGIFHelp)
                }
            }
        }
        .fixedSize()
        .help(PostRecordingText.export)
        .disabled(!canExport)

        if hasUnexportedEdits {
            menu.buttonStyle(.borderedProminent)
        } else {
            menu
        }
    }

    private func exportedNote(for url: URL, warning: String?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: warning == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(warning == nil ? .green : .orange)
                .accessibilityHidden(true)
            Text("Saved “\(url.lastPathComponent)”")
                .lineLimit(1)
                .truncationMode(.middle)
            Button(PostRecordingText.revealInFinder) {
                if !NSWorkspace.shared.selectFile(url.path(percentEncoded: false), inFileViewerRootedAtPath: "") {
                    exportError = "Finder could not reveal \(url.lastPathComponent)."
                }
            }
            .buttonStyle(.link)
            if let warning {
                Text("— \(warning)")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(warning)
            }
        }
        .font(.caption)
    }

    private var canExport: Bool {
        PostRecordingLogic.canExport(edit: edit, isExporting: isExporting)
    }

    private var isEditingZoomFocus: Bool {
        guard case .zoomScene(let id) = timelineSelection else { return false }
        return edit?.zoomScene(id: id) != nil
    }

    private var editedCurrentTime: Double {
        guard let edit else { return 0 }
        return PostRecordingTimelineMath.editedTime(forSourceTime: currentTime, edit: edit)
    }

    private func copyToPasteboard() {
        copyTask?.cancel()
        copyTask = Task { @MainActor in
            defer { copyTask = nil }
            do {
                writeToPasteboard(try await fileToShare(activity: .preparingCopy))
            } catch is CancellationError {
                return
            } catch {
                exportError = "Could not prepare the recording to copy: \(error.localizedDescription)"
            }
        }
    }

    private func copyGIFToPasteboard() {
        guard !isExporting, let edit else { return }
        copyTask?.cancel()
        pausePlayback()
        copyTask = Task { @MainActor in
            isExporting = true
            activeExportActivity = .preparingGIF
            exportError = nil
            exportWarning = nil
            exportProgress = 0
            defer {
                isExporting = false
                exportProgress = nil
                copyTask = nil
            }
            let folder = ShareTempStorage.makeFolder()
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let baseName = videoURL.deletingPathExtension().lastPathComponent
                let url = folder.appendingPathComponent("\(baseName).gif")
                try await GIFExporter.export(
                    sourceURL: videoURL,
                    outputURL: url,
                    edit: edit,
                    onProgress: { exportProgress = $0 }
                )
                try Task.checkCancellation()
                writeToPasteboard(url)
            } catch is CancellationError {
                ShareTempStorage.removeFolderIfManaged(folder)
                return
            } catch {
                ShareTempStorage.removeFolderIfManaged(folder)
                exportError = "Could not prepare the GIF to copy: \(error.localizedDescription)"
            }
        }
    }

    private func writeToPasteboard(_ url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([url as NSURL]) else {
            exportError = "Could not copy the recording to the clipboard."
            justCopiedResetTask?.cancel()
            justCopiedResetTask = nil
            justCopied = false
            return
        }
        exportError = nil
        justCopied = true
        justCopiedResetTask?.cancel()
        justCopiedResetTask = Task { @MainActor in
            defer { justCopiedResetTask = nil }
            do {
                try await Task.sleep(for: .seconds(1.5))
            } catch {
                return
            }
            justCopied = false
        }
    }

    private var shareFileName: String {
        guard hasEdits else { return videoURL.lastPathComponent }
        return "\(videoURL.deletingPathExtension().lastPathComponent)-edited.mp4"
    }

    private func connectShareSource() {
        shareSource.readyFile = { shareURL }
        shareSource.file = { try await fileToShare(activity: .preparingShare) }
        shareSource.fileName = { shareFileName }
    }

    private func replaceExportedVideo(_ newExport: ExportedVideo) {
        let previous = exportedVideo
        exportedVideo = newExport
        if let previous, previous.url != newExport.url,
            !Self.isReferencedByPasteboard(previous.url)
        {
            ShareTempStorage.removeManagedParentFolder(of: previous.url)
        }
    }

    /// Checks whether the general pasteboard currently points at `url` so we
    /// never delete a temporary file the user just copied and hasn't pasted yet.
    static func isReferencedByPasteboard(
        _ url: URL,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] else {
            return false
        }
        let target = url.standardizedFileURL
        return urls.contains { $0.standardizedFileURL == target }
    }

    /// The recording while it is unedited, else a full-size video of the
    /// edits, rendered once into a temporary folder and reused until the
    /// edits change.
    private func fileToShare(activity: ExportActivity = .preparingShare) async throws -> URL {
        if let shareURL {
            return shareURL
        }
        guard let edit else { throw CancellationError() }
        if let shareRender, shareRender.edit == edit {
            return try await shareRender.task.value
        }
        guard !isExporting else { throw CancellationError() }

        let fileName = shareFileName
        let task = Task { @MainActor () throws -> URL in
            isExporting = true
            activeExportActivity = activity
            exportError = nil
            exportWarning = nil
            exportProgress = 0
            defer {
                isExporting = false
                exportProgress = nil
            }
            let folder = ShareTempStorage.makeFolder()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(fileName)
            do {
                try await VideoEditExporter.export(
                    sourceURL: videoURL,
                    outputURL: url,
                    quality: .source,
                    edit: edit,
                    onProgress: { exportProgress = $0 }
                )
                try Task.checkCancellation()
            } catch is CancellationError {
                ShareTempStorage.removeFolderIfManaged(folder)
                throw CancellationError()
            } catch {
                ShareTempStorage.removeFolderIfManaged(folder)
                exportError = "Could not prepare the recording: \(error.localizedDescription)"
                throw error
            }
            replaceExportedVideo(ExportedVideo(edit: edit, url: url))
            return url
        }
        shareRender = (edit, task)
        defer {
            if shareRender?.edit == edit {
                shareRender = nil
            }
        }
        return try await task.value
    }

    private func cleanupPlayer() {
        isCleanedUp = true
        pausePlayback()

        if let endOfPlaybackObserver {
            NotificationCenter.default.removeObserver(endOfPlaybackObserver)
            self.endOfPlaybackObserver = nil
        }
        if let player, let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let player {
            for observer in deletedClipBoundaryObservers {
                player.removeTimeObserver(observer)
            }
        }
        deletedClipBoundaryObservers = []
        durationLoadTask?.cancel()
        durationLoadTask = nil
        frameRateLoadTask?.cancel()
        frameRateLoadTask = nil
        cursorLoadTask?.cancel()
        cursorLoadTask = nil
        zoomCompositionTask?.cancel()
        zoomCompositionTask = nil
        timeObserver = nil
        player = nil
    }

    private func setupPlayer() {
        isCleanedUp = false
        let asset = AVURLAsset(url: videoURL)
        let playerItem = AVPlayerItem(asset: asset)
        let newPlayer = AVPlayer(playerItem: playerItem)
        newPlayer.isMuted = isMuted
        newPlayer.volume = volume
        player = newPlayer

        endOfPlaybackObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak newPlayer] _ in
            MainActor.assumeIsolated {
                guard !isCleanedUp, let newPlayer, newPlayer === player else { return }
                newPlayer.pause()
                playbackIntent = .paused
                playbackRate = 0
                guard let edit else { return }
                let end = edit.lastKeptTime ?? edit.sourceDuration
                currentTime = end
                if end < edit.sourceDuration {
                    newPlayer.seek(
                        to: CMTime(seconds: end, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                }
            }
        }

        cursorLoadTask?.cancel()
        cursorLoadTask = Task { @MainActor [self] in
            defer { cursorLoadTask = nil }
            do {
                let loaded = try await CursorMetadataTrack.load(from: videoURL)
                try Task.checkCancellation()
                guard !isCleanedUp else { return }
                cursorTimeline = loaded
            } catch is CancellationError {
                return
            } catch {
                // Recordings without a cursor metadata track simply fall back to center.
                cursorTimeline = .empty
            }
        }

        durationLoadTask?.cancel()
        durationLoadTask = Task { @MainActor [self] in
            defer { durationLoadTask = nil }
            do {
                let durationTime = try await asset.load(.duration)
                try Task.checkCancellation()
                guard !isCleanedUp else { return }
                let seconds = CMTimeGetSeconds(durationTime)
                if let freshEdit = TimelineEdit(sourceDuration: seconds) {
                    let loadedEdit = SavedTimelineEdit.load(from: videoURL, sourceDuration: seconds) ?? freshEdit
                    edit = loadedEdit
                    let startTime = loadedEdit.firstKeptTime ?? 0
                    currentTime = startTime
                    if startTime > 0 {
                        _ = await newPlayer.seek(
                            to: CMTime(seconds: startTime, preferredTimescale: 600),
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        )
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard !isCleanedUp else { return }
                exportError = "Unable to load recording duration: \(error.localizedDescription)"
            }
        }

        frameRateLoadTask?.cancel()
        frameRateLoadTask = Task { @MainActor [self] in
            defer { frameRateLoadTask = nil }
            do {
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { return }
                let rate = try await track.load(.nominalFrameRate)
                try Task.checkCancellation()
                guard !isCleanedUp, rate > 0 else { return }
                frameDuration = 1 / Double(rate)
            } catch is CancellationError {
                return
            } catch {
                guard !isCleanedUp else { return }
                logger.warning("Unable to load the frame rate: \(error.localizedDescription)")
            }
        }

        // 30Hz observer keeps the playhead smooth during playback and scrubbing.
        let interval = CMTime(value: 20, timescale: 600)
        timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak newPlayer] time in
            MainActor.assumeIsolated {
                guard !isCleanedUp, !isScrubbing, let newPlayer else { return }
                let seconds = CMTimeGetSeconds(time)
                guard seconds.isFinite, let edit else { return }
                if newPlayer.rate < 0 {
                    followReversePlayback(at: seconds, edit: edit)
                    return
                }
                guard seconds < edit.sourceDuration else {
                    let end = edit.lastKeptTime ?? edit.sourceDuration
                    newPlayer.pause()
                    playbackIntent = .paused
                    playbackRate = 0
                    currentTime = end
                    if end < edit.sourceDuration {
                        newPlayer.seek(
                            to: CMTime(seconds: end, preferredTimescale: 600),
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        )
                    }
                    return
                }
                guard let playableTime = edit.playableSourceTime(atOrAfter: seconds) else {
                    let end = edit.lastKeptTime ?? edit.sourceDuration
                    newPlayer.pause()
                    playbackIntent = .paused
                    playbackRate = 0
                    currentTime = end
                    newPlayer.seek(
                        to: CMTime(seconds: end, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                    return
                }
                currentTime = playableTime
                if playableTime > seconds + 0.001 {
                    newPlayer.seek(
                        to: CMTime(seconds: playableTime, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                }
            }
        }
    }

    /// Playing backward, the player skips deleted clips toward the start and
    /// pauses on the first kept frame.
    private func followReversePlayback(at seconds: Double, edit: TimelineEdit) {
        let first = edit.firstKeptTime ?? 0
        guard seconds > first + 0.01, let playable = edit.playableSourceTime(atOrBefore: seconds) else {
            pausePlayback()
            seekPlayer(to: first)
            return
        }
        currentTime = playable
        guard playable < seconds - 0.001 else { return }
        player?.seek(
            to: CMTime(seconds: playable, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func refreshDeletedClipBoundaryObservers() {
        guard let player else { return }
        for observer in deletedClipBoundaryObservers {
            player.removeTimeObserver(observer)
        }
        deletedClipBoundaryObservers = []
        guard let edit else { return }

        deletedClipBoundaryObservers = edit.deletedClips.map { clip in
            let boundary = NSValue(time: CMTime(seconds: clip.span.start, preferredTimescale: 600))
            return player.addBoundaryTimeObserver(forTimes: [boundary], queue: .main) { [weak player] in
                MainActor.assumeIsolated {
                    guard
                        !isCleanedUp,
                        let player,
                        // Reverse playback is handled by the periodic observer.
                        player.rate > 0,
                        let deletedClip = self.edit?.deletedClips.first(where: { $0.id == clip.id })
                    else { return }
                    let seconds = CMTimeGetSeconds(player.currentTime())
                    guard
                        seconds >= deletedClip.span.start - 0.05,
                        seconds < deletedClip.span.end
                    else { return }
                    guard
                        let nextTime = self.edit?.playableSourceTime(
                            atOrAfter: deletedClip.span.start
                        )
                    else {
                        let end = self.edit?.lastKeptTime ?? deletedClip.span.start
                        player.pause()
                        playbackIntent = .paused
                        currentTime = end
                        player.seek(
                            to: CMTime(seconds: end, preferredTimescale: 600),
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        )
                        return
                    }
                    currentTime = nextTime
                    player.seek(
                        to: CMTime(seconds: nextTime, preferredTimescale: 600),
                        toleranceBefore: .zero,
                        toleranceAfter: .zero
                    )
                }
            }
        }
    }

    private func refreshZoomPreviewComposition(scenes: [ZoomScene]) {
        guard let item = player?.currentItem else { return }
        zoomCompositionTask?.cancel()
        guard !scenes.isEmpty else {
            item.videoComposition = nil
            zoomCompositionTask = nil
            return
        }
        zoomCompositionTask = Task { @MainActor in
            do {
                let composition = try await ZoomVideoComposition.preview(
                    asset: item.asset,
                    scenes: scenes
                )
                try Task.checkCancellation()
                guard item === player?.currentItem else { return }
                item.videoComposition = composition
            } catch is CancellationError {
                return
            } catch {
                logger.error("Could not build zoom preview: \(error.localizedDescription)")
            }
        }
    }

    private func seekPlayer(to time: Double) {
        guard let edit else { return }
        let boundedTime = min(max(0, time), edit.sourceDuration)
        let playableTime =
            edit.playableSourceTime(atOrAfter: boundedTime)
            ?? edit.lastKeptTime
            ?? boundedTime
        currentTime = playableTime
        player?.seek(
            to: CMTime(seconds: playableTime, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func scrub(to time: Double?) {
        guard let time else {
            let shouldResume = resumePlaybackAfterScrub
            resumePlaybackAfterScrub = false
            isScrubbing = false
            if shouldResume, let player, let edit,
                editedCurrentTime < edit.editedDuration - 0.01
            {
                playbackIntent = .playing
                playbackRate = 1
                player.play()
            }
            return
        }
        if !isScrubbing {
            resumePlaybackAfterScrub = playbackIntent == .playing
            pausePlayback()
            isScrubbing = true
        }
        currentTime = time
        player?.seek(
            to: CMTime(seconds: time, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func selectZoomScene(id: ZoomScene.ID) {
        guard let scene = edit?.zoomScene(id: id) else { return }
        pausePlayback()
        let midpoint = scene.span.start + scene.span.duration / 2
        currentTime = midpoint
        player?.seek(
            to: CMTime(seconds: midpoint, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func updateZoomFocalPoint(_ point: UnitPoint2D, sceneID: ZoomScene.ID) {
        guard var changed = edit else { return }
        do {
            try changed.setZoomFocalPoint(point, for: sceneID)
        } catch {
            exportError = error.localizedDescription
            return
        }
        applyEdit(changed)
    }

    private func scheduleSaveEdit(_ changed: TimelineEdit, from previous: TimelineEdit) {
        guard PostRecordingLogic.shouldDebounceSave(from: previous, to: changed) else {
            saveEditTask?.cancel()
            saveEditTask = nil
            pendingSaveEdit = nil
            saveEdit(changed)
            return
        }
        pendingSaveEdit = changed
        saveEditTask?.cancel()
        saveEditTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
            flushPendingSaveEdit()
        }
    }

    private func flushPendingSaveEdit() {
        saveEditTask?.cancel()
        saveEditTask = nil
        guard let editToSave = pendingSaveEdit else { return }
        pendingSaveEdit = nil
        saveEdit(editToSave)
    }

    /// Edits are kept with the recording as they are made, so closing the
    /// preview never loses them.
    private func saveEdit(_ edit: TimelineEdit) {
        do {
            try SavedTimelineEdit.save(edit, to: videoURL)
        } catch {
            logger.error("Could not save edits: \(error.localizedDescription, privacy: .public)")
            exportError = "Reel could not save your edits with the recording: \(error.localizedDescription)"
        }
    }

    /// Every change to the edit comes through here so it can be undone.
    private func applyEdit(_ changed: TimelineEdit) {
        guard let edit else { return }
        history.record(from: edit, to: changed)
        self.edit = changed
    }

    private func undoEdit() {
        guard let edit, let previous = history.undo(from: edit) else { return }
        showRestoredEdit(previous)
    }

    private func redoEdit() {
        guard let edit, let next = history.redo(from: edit) else { return }
        showRestoredEdit(next)
    }

    private var canUndo: Bool {
        history.canUndo && !isExporting
    }

    private var canRedo: Bool {
        history.canRedo && !isExporting
    }

    private func connectUndoCommands() {
        undoCommands.canUndo = { canUndo }
        undoCommands.canRedo = { canRedo }
        undoCommands.undoActionName = { history.undoActionName }
        undoCommands.redoActionName = { history.redoActionName }
        undoCommands.undo = undoEdit
        undoCommands.redo = redoEdit
    }

    private func revertToOriginal() {
        guard let edit, edit.hasMeaningfulChanges else { return }
        let reverted = edit.revertedToOriginal()
        history.record(from: edit, to: reverted, actionName: "Revert to Original")
        self.edit = reverted
        timelineSelection = .none
        seekPlayer(to: 0)
    }

    private func showRestoredEdit(_ restored: TimelineEdit) {
        edit = restored
        // Moves the playhead off footage the restored edit deletes.
        seekPlayer(to: currentTime)
    }

    private func setMuted(_ muted: Bool) {
        isMuted = muted
        player?.isMuted = muted
    }

    private func setVolume(_ newVolume: Float) {
        let clamped = min(max(0, newVolume), 1)
        volume = clamped
        player?.volume = clamped
        if clamped > 0 && isMuted {
            isMuted = false
            player?.isMuted = false
        }
    }

    private func togglePlayback() {
        guard let player, let edit else { return }
        if case .zoomScene(let id) = timelineSelection, let scene = edit.zoomScene(id: id) {
            playZoomScene(scene)
            return
        }
        switch playbackIntent {
        case .playing:
            pausePlayback()
        case .paused:
            showHundredths = false
            if editedCurrentTime >= edit.editedDuration - 0.01,
                let firstKeptTime = edit.sourceTime(forEditedTime: 0)
            {
                seekPlayer(to: firstKeptTime)
            }
            playbackIntent = .playing
            playbackRate = 1
            player.play()
        }
    }

    /// Playing while a zoom scene is being aimed leaves the focal point
    /// editor and plays from just before the scene, so its zoom shows in
    /// motion.
    private func playZoomScene(_ scene: ZoomScene) {
        showHundredths = false
        timelineSelection = .none
        seekPlayer(to: max(0, scene.span.start - 1))
        playbackIntent = .playing
        playbackRate = 1
        player?.play()
    }

    /// L plays forward and J backward, each faster with another press, up to
    /// four times normal speed.
    private func shuttle(forward: Bool) {
        guard let player, let edit else { return }
        showHundredths = false
        if isEditingZoomFocus {
            timelineSelection = .none
        }
        let direction: Float = forward ? 1 : -1
        let speed = playbackIntent == .playing && player.rate * direction > 0 ? min(abs(player.rate) * 2, 4) : 1
        if forward, editedCurrentTime >= edit.editedDuration - 0.01, let first = edit.firstKeptTime {
            seekPlayer(to: first)
        }
        if !forward {
            guard player.currentItem?.canPlayReverse == true, currentTime > (edit.firstKeptTime ?? 0) + 0.01 else {
                return
            }
        }
        playbackIntent = .playing
        let newRate = speed * direction
        playbackRate = newRate
        player.rate = newRate
    }

    private func stepFrames(_ count: Int) {
        pausePlayback()
        showHundredths = true
        if isEditingZoomFocus {
            timelineSelection = .none
        }
        guard
            let edit,
            let target = PostRecordingTimelineMath.sourceTimeBySkipping(
                fromSourceTime: currentTime,
                seconds: Double(count) * frameDuration,
                edit: edit
            )
        else { return }
        seekPlayer(to: target)
    }

    private func trimToPlayhead(_ edge: TrimEdge) {
        guard var changed = edit else { return }
        changed.trim(edge, to: currentTime)
        guard changed != edit else { return }
        applyEdit(changed)
        seekPlayer(to: currentTime)
    }

    private func seekToEdge(end: Bool) {
        guard let edit else { return }
        let target = end ? (edit.lastKeptTime ?? edit.sourceDuration) : (edit.firstKeptTime ?? 0)
        if case .zoomScene(let id) = timelineSelection,
            let scene = edit.zoomScene(id: id),
            target < scene.span.start || target >= scene.span.end
        {
            timelineSelection = .none
        }
        seekPlayer(to: target)
    }

    /// Keys a video editor is expected to have: the arrows step a frame,
    /// J, K, and L shuttle, I and O trim to the playhead, and Home and End
    /// go to either end.
    private var playbackShortcuts: some View {
        let shortcuts: [(KeyboardShortcut, () -> Void)] = [
            (KeyboardShortcut(.leftArrow, modifiers: []), { stepFrames(-1) }),
            (KeyboardShortcut(.rightArrow, modifiers: []), { stepFrames(1) }),
            (KeyboardShortcut("j", modifiers: []), { shuttle(forward: false) }),
            (KeyboardShortcut("k", modifiers: []), { pausePlayback() }),
            (KeyboardShortcut("l", modifiers: []), { shuttle(forward: true) }),
            (KeyboardShortcut("i", modifiers: []), { trimToPlayhead(.start) }),
            (KeyboardShortcut("o", modifiers: []), { trimToPlayhead(.end) }),
            (KeyboardShortcut(.home, modifiers: []), { seekToEdge(end: false) }),
            (KeyboardShortcut(.end, modifiers: []), { seekToEdge(end: true) }),
        ]
        return ZStack {
            ForEach(shortcuts.indices, id: \.self) { index in
                Button("", action: shortcuts[index].1)
                    .keyboardShortcut(shortcuts[index].0)
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .disabled(player == nil || edit == nil || isExporting)
    }

    private func pausePlayback() {
        player?.pause()
        playbackIntent = .paused
        playbackRate = 0
    }

    private func skipEditedSeconds(_ seconds: Double) {
        if isEditingZoomFocus {
            timelineSelection = .none
        }
        guard
            let edit,
            let sourceTime = PostRecordingTimelineMath.sourceTimeBySkipping(
                fromSourceTime: currentTime,
                seconds: seconds,
                edit: edit
            )
        else { return }
        seekPlayer(to: sourceTime)
    }

    private func startExport(_ format: ExportFormat) {
        guard !isExporting, let edit else { return }
        pausePlayback()
        isExporting = true
        activeExportActivity = .exporting
        exportError = nil
        exportWarning = nil
        lastExportURL = nil
        exportTask = Task { @MainActor in
            defer {
                isExporting = false
                exportProgress = nil
                exportTask = nil
            }
            guard let outputURL = await selectExportURL(for: format) else { return }
            exportProgress = 0

            do {
                let warning: FileReplacementWarning?
                switch format {
                case .video(let quality, _):
                    warning = try await exportVideo(to: outputURL, quality: quality, edit: edit)
                    // A smaller copy is not what Copy and Share should hand out.
                    if quality == .source {
                        replaceExportedVideo(ExportedVideo(edit: edit, url: outputURL))
                    }
                case .gif:
                    warning = try await exportGIF(to: outputURL, edit: edit)
                }
                lastExportURL = outputURL
                exportWarning = warning?.localizedDescription
            } catch is CancellationError {
                return
            } catch {
                exportError = "Export failed: \(error.localizedDescription)"
            }
        }
    }

    private func exportGIF(to outputURL: URL, edit: TimelineEdit) async throws -> FileReplacementWarning? {
        let tempURL = ExportFileNaming.temporaryURL(for: outputURL)
        defer {
            removeTemporaryExport(at: tempURL, kind: "GIF")
        }

        try await GIFExporter.export(
            sourceURL: videoURL,
            outputURL: tempURL,
            edit: edit,
            onProgress: { exportProgress = $0 }
        )
        try Task.checkCancellation()
        return try FileReplacement.commit(tempURL: tempURL, to: outputURL)
    }

    private func selectExportURL(for format: ExportFormat) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.contentType]
        let originalName = videoURL.deletingPathExtension().lastPathComponent
        panel.nameFieldStringValue = "\(originalName)-\(format.suffix).\(format.fileExtension)"
        panel.directoryURL = videoURL.deletingLastPathComponent()

        let response: NSApplication.ModalResponse
        if let keyWindow = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: keyWindow)
        } else {
            response = panel.runModal()
        }

        guard response == .OK else { return nil }
        return panel.url
    }

    private func exportVideo(
        to outputURL: URL,
        quality: VideoExportQuality,
        edit: TimelineEdit
    ) async throws -> FileReplacementWarning? {
        let tempURL = ExportFileNaming.temporaryURL(for: outputURL)
        defer {
            removeTemporaryExport(at: tempURL, kind: "video")
        }

        try await VideoEditExporter.export(
            sourceURL: videoURL,
            outputURL: tempURL,
            quality: quality,
            edit: edit,
            onProgress: { exportProgress = $0 }
        )
        try Task.checkCancellation()
        return try FileReplacement.commit(tempURL: tempURL, to: outputURL)
    }

    private func removeTemporaryExport(at url: URL, kind: String) {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.error(
                "Failed to remove temporary \(kind, privacy: .public) export at \(url.path(percentEncoded: false), privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }
}

private enum ExportFormat {
    case video(VideoExportQuality, suffix: String)
    case gif

    var suffix: String {
        switch self {
        case .video(_, let suffix):
            return suffix
        case .gif:
            return "gif"
        }
    }

    var contentType: UTType {
        switch self {
        case .video:
            return .mpeg4Movie
        case .gif:
            return .gif
        }
    }

    var fileExtension: String {
        switch self {
        case .video:
            return "mp4"
        case .gif:
            return "gif"
        }
    }
}

struct PlaybackTransport: View {
    let intent: PlaybackIntent
    var playbackRate: Float = 0
    let currentTime: Double
    let duration: Double
    var showHundredths: Bool = false
    var isMuted: Binding<Bool> = .constant(false)
    var volume: Binding<Float> = .constant(1)
    let isEnabled: Bool
    let onTogglePlayback: () -> Void
    let onSkip: (Double) -> Void

    private var shuttleSpeedBadge: String? {
        guard intent == .playing, playbackRate != 0, abs(playbackRate - 1) > 0.01 else {
            return nil
        }
        let rounded = Int(playbackRate.rounded())
        return "\(rounded)×"
    }

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Button {
                    isMuted.wrappedValue.toggle()
                } label: {
                    Image(
                        systemName: isMuted.wrappedValue || volume.wrappedValue == 0
                            ? "speaker.slash.fill" : "speaker.wave.2.fill"
                    )
                    .frame(width: 16)
                }
                .buttonStyle(.borderless)
                .help(isMuted.wrappedValue ? PostRecordingText.unmute : PostRecordingText.mute)
                .accessibilityLabel(isMuted.wrappedValue ? PostRecordingText.unmute : PostRecordingText.mute)

                Slider(
                    value: Binding(
                        get: { isMuted.wrappedValue ? 0 : Double(volume.wrappedValue) },
                        set: { volume.wrappedValue = Float($0) }
                    ),
                    in: 0...1
                )
                .frame(width: 72)
                .controlSize(.mini)
                .accessibilityLabel("Playback volume")
            }
            .frame(width: 150, alignment: .leading)

            Spacer()

            Button {
                onSkip(-5)
            } label: {
                Label(PostRecordingText.backFiveSeconds, systemImage: "gobackward.5")
                    .labelStyle(.iconOnly)
            }
            .help(PostRecordingText.backFiveSeconds)
            .accessibilityLabel(PostRecordingText.backFiveSeconds)

            Button(action: onTogglePlayback) {
                Label(
                    intent == .playing ? PostRecordingText.pause : PostRecordingText.play,
                    systemImage: intent == .playing ? "pause.fill" : "play.fill"
                )
                .labelStyle(.iconOnly)
                .frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            .help(PostRecordingText.playHelp)
            .accessibilityLabel(intent == .playing ? PostRecordingText.pause : PostRecordingText.play)

            Button {
                onSkip(5)
            } label: {
                Label(PostRecordingText.forwardFiveSeconds, systemImage: "goforward.5")
                    .labelStyle(.iconOnly)
            }
            .help(PostRecordingText.forwardFiveSeconds)
            .accessibilityLabel(PostRecordingText.forwardFiveSeconds)

            if let shuttleSpeedBadge {
                Text(shuttleSpeedBadge)
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor))
                    .accessibilityLabel("Playback speed \(shuttleSpeedBadge)")
            }

            Spacer()

            Text(
                "\(PostRecordingTimelineMath.formattedTime(currentTime, showHundredths: showHundredths)) / \(PostRecordingTimelineMath.formattedTime(duration, showHundredths: showHundredths))"
            )
            .font(.body.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 150, alignment: .trailing)
            .accessibilityLabel(PostRecordingText.editedPlaybackTime)
            .accessibilityValue(
                "\(PostRecordingTimelineMath.formattedTime(currentTime, showHundredths: showHundredths)) of \(PostRecordingTimelineMath.formattedTime(duration, showHundredths: showHundredths))"
            )
        }
        .disabled(!isEnabled)
    }
}
