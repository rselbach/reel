import Foundation

struct TimelineSpan: Equatable, Sendable {
    let start: Double
    let end: Double

    var duration: Double { end - start }
}

enum TrimEdge: Equatable, Sendable {
    case start
    case end
}

struct TimelineClip: Identifiable, Equatable, Sendable {
    let id: UUID
    let span: TimelineSpan
    var isDeleted: Bool
}

struct UnitPoint2D: Equatable, Hashable, Sendable {
    static let center = UnitPoint2D(uncheckedX: 0.5, y: 0.5)

    let x: Double
    let y: Double

    init?(x: Double, y: Double) {
        guard x.isFinite, y.isFinite, (0...1).contains(x), (0...1).contains(y) else {
            return nil
        }
        self.init(uncheckedX: x, y: y)
    }

    private init(uncheckedX x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

struct ZoomSceneSettings: Equatable, Sendable {
    struct Level: Equatable, Hashable, Sendable {
        static let minimumScale = 1.25
        static let maximumScale = 3.0
        static let sliderStep = 0.05

        let scale: Double

        init(scale: Double) {
            guard scale.isFinite else {
                self.scale = 1.5
                return
            }
            self.scale = min(max(scale, Self.minimumScale), Self.maximumScale)
        }

        private var percentage: Int { Int((scale * 100).rounded()) }

        var label: String {
            "\(percentage)%"
        }

        var accessibilityLabel: String {
            "\(percentage) percent"
        }
    }

    enum TransitionSpeed: Double, CaseIterable, Hashable, Sendable {
        case fast = 0.15
        case normal = 0.25
        case slow = 0.4

        var duration: Double { rawValue }

        var label: String {
            switch self {
            case .fast:
                return "Fast"
            case .normal:
                return "Normal"
            case .slow:
                return "Slow"
            }
        }
    }

    static let standard = ZoomSceneSettings(level: Level(scale: 1.5), transitionSpeed: .normal)

    var level: Level
    var transitionSpeed: TransitionSpeed
}

struct ZoomScene: Identifiable, Equatable, Sendable {
    let id: UUID
    let span: TimelineSpan
    var focalPoint: UnitPoint2D
    fileprivate(set) var settings: ZoomSceneSettings
}

enum ZoomSceneDeletedOverlap: Equatable, Sendable {
    case none
    case partial
    case full
}

enum ZoomSceneEditError: LocalizedError, Equatable {
    case duplicateID
    case invalidSpan
    case overlapsExistingScene
    case sceneNotFound

    var errorDescription: String? {
        switch self {
        case .duplicateID:
            return "A zoom scene with this identity already exists."
        case .invalidSpan:
            return "Zoom scenes must be at least 0.25 seconds and stay within the recording."
        case .overlapsExistingScene:
            return "Zoom scenes cannot overlap."
        case .sceneNotFound:
            return "The selected zoom scene no longer exists."
        }
    }
}

struct TimelineEdit: Equatable, Sendable {
    static let minimumDuration: Double = 0.5
    static let minimumClipDuration: Double = 0.05
    static let minimumZoomSceneDuration: Double = 0.25
    private static let durationEpsilon: Double = 1e-9

    let sourceDuration: Double
    private(set) var clips: [TimelineClip]
    private(set) var zoomScenes: [ZoomScene]

    init?(sourceDuration: Double, initialClipID: UUID = UUID()) {
        guard sourceDuration.isFinite, sourceDuration > 0 else { return nil }
        self.sourceDuration = sourceDuration
        clips = [
            TimelineClip(
                id: initialClipID,
                span: TimelineSpan(start: 0, end: sourceDuration),
                isDeleted: false
            )
        ]
        zoomScenes = []
    }

    var keptRanges: [TimelineSpan] {
        var ranges: [TimelineSpan] = []
        for clip in clips where !clip.isDeleted {
            guard let previous = ranges.last, previous.end == clip.span.start else {
                ranges.append(clip.span)
                continue
            }
            ranges.removeLast()
            ranges.append(TimelineSpan(start: previous.start, end: clip.span.end))
        }
        return ranges
    }

    var deletedClips: [TimelineClip] {
        clips.filter(\.isDeleted)
    }

    var editedDuration: Double {
        keptRanges.reduce(0) { $0 + $1.duration }
    }

    var firstKeptTime: Double? {
        keptRanges.first?.start
    }

    var lastKeptTime: Double? {
        keptRanges.last?.end
    }

    var hasMeaningfulChanges: Bool {
        !deletedClips.isEmpty || !zoomScenes.isEmpty
    }

    func clip(id: TimelineClip.ID) -> TimelineClip? {
        clips.first { $0.id == id }
    }

    func clipID(at time: Double) -> TimelineClip.ID? {
        guard time.isFinite, time >= 0, time <= sourceDuration else { return nil }
        for (index, clip) in clips.enumerated() {
            let includesFinalBoundary = index == clips.count - 1 && time == clip.span.end
            if time >= clip.span.start && (time < clip.span.end || includesFinalBoundary) {
                return clip.id
            }
        }
        return nil
    }

    func zoomScene(id: ZoomScene.ID) -> ZoomScene? {
        zoomScenes.first { $0.id == id }
    }

    func zoomScene(atSourceTime time: Double) -> ZoomScene? {
        guard time.isFinite else { return nil }
        return zoomScenes.first { time >= $0.span.start && time < $0.span.end }
    }

    func availableZoomSpan(containing time: Double) -> TimelineSpan? {
        guard time.isFinite, time >= 0, time <= sourceDuration else { return nil }
        guard zoomScene(atSourceTime: time) == nil else { return nil }

        let start = zoomScenes.last { $0.span.end <= time }?.span.end ?? 0
        let end = zoomScenes.first { $0.span.start >= time }?.span.start ?? sourceDuration
        guard end - start >= Self.minimumZoomSceneDuration else { return nil }
        return TimelineSpan(start: start, end: end)
    }

    @discardableResult
    mutating func addZoomScene(
        span: TimelineSpan,
        focalPoint: UnitPoint2D = .center,
        settings: ZoomSceneSettings = .standard,
        id: UUID = UUID()
    ) throws -> ZoomScene.ID {
        guard zoomScene(id: id) == nil else {
            throw ZoomSceneEditError.duplicateID
        }
        try validateZoomSceneSpan(span)

        let scene = ZoomScene(
            id: id,
            span: span,
            focalPoint: focalPoint,
            settings: settings
        )
        let index = zoomScenes.firstIndex { $0.span.start > span.start } ?? zoomScenes.endIndex
        zoomScenes.insert(scene, at: index)
        return id
    }

    mutating func setZoomFocalPoint(_ point: UnitPoint2D, for id: ZoomScene.ID) throws {
        guard let index = zoomScenes.firstIndex(where: { $0.id == id }) else {
            throw ZoomSceneEditError.sceneNotFound
        }
        zoomScenes[index].focalPoint = point
    }

    mutating func setZoomSettings(
        _ settings: ZoomSceneSettings,
        for id: ZoomScene.ID
    ) throws {
        guard let index = zoomScenes.firstIndex(where: { $0.id == id }) else {
            throw ZoomSceneEditError.sceneNotFound
        }
        zoomScenes[index].settings = settings
    }

    func zoomSceneResizeBounds(id: ZoomScene.ID) -> TimelineSpan? {
        guard let index = zoomScenes.firstIndex(where: { $0.id == id }) else { return nil }
        let start = index == zoomScenes.startIndex ? 0 : zoomScenes[index - 1].span.end
        let end =
            index == zoomScenes.index(before: zoomScenes.endIndex)
            ? sourceDuration
            : zoomScenes[index + 1].span.start
        return TimelineSpan(start: start, end: end)
    }

    mutating func resizeZoomScene(id: ZoomScene.ID, to span: TimelineSpan) throws {
        guard let index = zoomScenes.firstIndex(where: { $0.id == id }) else {
            throw ZoomSceneEditError.sceneNotFound
        }
        try validateZoomSceneSpan(span, excluding: id)
        let scene = zoomScenes[index]
        zoomScenes[index] = ZoomScene(
            id: scene.id,
            span: span,
            focalPoint: scene.focalPoint,
            settings: scene.settings
        )
        zoomScenes.sort { $0.span.start < $1.span.start }
    }

    mutating func removeZoomScene(id: ZoomScene.ID) {
        zoomScenes.removeAll { $0.id == id }
    }

    /// Computes a non-overlapping span of the same duration moved by `offset`
    /// seconds, clamped between adjacent zoom scenes and the recording edges.
    func clampedMovedZoomSpan(id: ZoomScene.ID, offset: Double) -> TimelineSpan? {
        guard
            offset.isFinite,
            let scene = zoomScene(id: id),
            let bounds = zoomSceneResizeBounds(id: id)
        else { return nil }
        let duration = scene.span.duration
        let maxStart = max(bounds.start, bounds.end - duration)
        let start = min(max(bounds.start, scene.span.start + offset), maxStart)
        let end = min(bounds.end, start + duration)
        guard end - start >= Self.minimumZoomSceneDuration else { return nil }
        return TimelineSpan(start: start, end: end)
    }

    func deletedClipOverlap(for scene: ZoomScene) -> ZoomSceneDeletedOverlap {
        var deletedOverlap = 0.0
        for clip in deletedClips {
            let start = max(scene.span.start, clip.span.start)
            let end = min(scene.span.end, clip.span.end)
            if end > start {
                deletedOverlap += end - start
            }
        }
        guard deletedOverlap > Self.durationEpsilon else { return .none }
        if deletedOverlap + Self.durationEpsilon >= scene.span.duration {
            return .full
        }
        return .partial
    }

    var zoomScenesOverlappingDeletedClips: [ZoomScene] {
        zoomScenes.filter { deletedClipOverlap(for: $0) != .none }
    }

    /// Removes zoom scenes completely inside deleted footage and trims scenes
    /// that partially overlap deleted footage to their longest remaining kept
    /// segment (or removes them if too short).
    mutating func cleanUpZoomScenesOverlappingDeletedClips() {
        var cleaned: [ZoomScene] = []
        for scene in zoomScenes {
            let overlap = deletedClipOverlap(for: scene)
            switch overlap {
            case .none:
                cleaned.append(scene)
            case .full:
                continue
            case .partial:
                let keptIntersections = keptRanges.compactMap { range -> TimelineSpan? in
                    let start = max(scene.span.start, range.start)
                    let end = min(scene.span.end, range.end)
                    guard end - start >= Self.minimumZoomSceneDuration else { return nil }
                    return TimelineSpan(start: start, end: end)
                }
                if let best = keptIntersections.max(by: { $0.duration < $1.duration }) {
                    cleaned.append(
                        ZoomScene(
                            id: scene.id,
                            span: best,
                            focalPoint: scene.focalPoint,
                            settings: scene.settings
                        )
                    )
                }
            }
        }
        zoomScenes = cleaned
    }

    /// Returns an unedited copy with the same source duration.
    func revertedToOriginal(initialClipID: UUID = UUID()) -> TimelineEdit {
        TimelineEdit(sourceDuration: sourceDuration, initialClipID: initialClipID) ?? self
    }

    /// Chooses which clip to select right after splitting at a playhead:
    /// on a second split inside a trailing clip (e.g., isolating a middle
    /// section with two cuts), selects the newly isolated middle clip so the
    /// user can press Delete right away.
    func preferredClipSelectionAfterSplit(rightClipID: TimelineClip.ID) -> TimelineClip.ID {
        guard let rightIndex = clips.firstIndex(where: { $0.id == rightClipID }) else {
            return rightClipID
        }
        let leftIndex = rightIndex - 1
        if leftIndex > 0, !clips[leftIndex].isDeleted {
            return clips[leftIndex].id
        }
        return rightClipID
    }

    private func validateZoomSceneSpan(
        _ span: TimelineSpan,
        excluding excludedID: ZoomScene.ID? = nil
    ) throws {
        guard
            span.start.isFinite,
            span.end.isFinite,
            span.start >= 0,
            span.end <= sourceDuration,
            span.duration >= Self.minimumZoomSceneDuration
        else {
            throw ZoomSceneEditError.invalidSpan
        }
        guard
            !zoomScenes.contains(where: { scene in
                scene.id != excludedID
                    && span.start < scene.span.end
                    && scene.span.start < span.end
            })
        else {
            throw ZoomSceneEditError.overlapsExistingScene
        }
    }

    func canSplit(at time: Double) -> Bool {
        guard let id = clipID(at: time), let clip = clip(id: id), !clip.isDeleted else {
            return false
        }
        return time - clip.span.start >= Self.minimumClipDuration
            && clip.span.end - time >= Self.minimumClipDuration
    }

    @discardableResult
    mutating func splitClip(at time: Double, rightClipID: UUID = UUID()) -> TimelineClip.ID? {
        guard canSplit(at: time), let id = clipID(at: time) else { return nil }
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return nil }
        let clip = clips[index]
        clips.replaceSubrange(
            index...index,
            with: [
                TimelineClip(
                    id: clip.id,
                    span: TimelineSpan(start: clip.span.start, end: time),
                    isDeleted: false
                ),
                TimelineClip(
                    id: rightClipID,
                    span: TimelineSpan(start: time, end: clip.span.end),
                    isDeleted: false
                ),
            ]
        )
        return rightClipID
    }

    func canDeleteClip(id: TimelineClip.ID) -> Bool {
        guard let clip = clip(id: id), !clip.isDeleted else { return false }
        let minimum = min(Self.minimumDuration, sourceDuration)
        let remainingKeptDuration = Self.keptDuration(of: clips.lazy.filter { $0.id != id })
        return remainingKeptDuration + Self.durationEpsilon >= minimum
    }

    @discardableResult
    mutating func deleteClip(id: TimelineClip.ID) -> Bool {
        guard canDeleteClip(id: id), let index = clips.firstIndex(where: { $0.id == id }) else {
            return false
        }
        clips[index].isDeleted = true
        return true
    }

    mutating func restoreClip(id: TimelineClip.ID) {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[index].isDeleted = false
    }

    /// How far a trim can move each end: the start no later, and the end no
    /// earlier, than leaves the minimum duration kept.
    func trimLimit(for edge: TrimEdge) -> Double {
        let minimum = min(Self.minimumDuration, sourceDuration)
        switch edge {
        case .start:
            return sourceTime(forEditedTime: max(0, editedDuration - minimum)) ?? 0
        case .end:
            return sourceTime(forEditedTime: min(minimum, editedDuration)) ?? sourceDuration
        }
    }

    /// Moves one end of the kept recording to `time`. Everything beyond it
    /// becomes a single deleted clip at that end, so a trim shows, restores,
    /// and exports like any other deleted clip. Moving an end back out
    /// returns footage to the nearest kept clip.
    mutating func trim(_ edge: TrimEdge, to time: Double, trimmedClipID: UUID = UUID()) {
        guard time.isFinite else { return }
        let trimmedClips: [TimelineClip]?
        switch edge {
        case .start:
            trimmedClips = clipsTrimmingStart(to: time, trimmedClipID: trimmedClipID)
        case .end:
            trimmedClips = clipsTrimmingEnd(to: time, trimmedClipID: trimmedClipID)
        }
        guard let trimmedClips else { return }

        // Leave the clips alone when the kept footage does not change, rather
        // than merging deleted clips at that end for nothing.
        let previousClips = clips
        let previousRanges = keptRanges
        clips = trimmedClips
        if keptRanges == previousRanges {
            clips = previousClips
        }
    }

    private func clipsTrimmingStart(to time: Double, trimmedClipID: UUID) -> [TimelineClip]? {
        guard let firstKeptIndex = clips.firstIndex(where: { !$0.isDeleted }) else { return nil }
        var cut = min(max(0, time), trimLimit(for: .start))
        var remaining = Array(clips[firstKeptIndex...])

        if cut <= remaining[0].span.start {
            if cut < Self.minimumClipDuration {
                cut = 0
            }
            remaining[0] = TimelineClip(
                id: remaining[0].id,
                span: TimelineSpan(start: cut, end: remaining[0].span.end),
                isDeleted: false
            )
        } else {
            remaining.removeAll { $0.span.end <= cut }
            if let clip = remaining.first, !clip.isDeleted, clip.span.start < cut {
                // Never leave a sliver too short to split on either side of
                // the cut; move the cut to the clip's edge instead.
                if cut - clip.span.start < Self.minimumClipDuration {
                    cut = clip.span.start
                } else if clip.span.end - cut < Self.minimumClipDuration {
                    if Self.keptDuration(of: remaining.dropFirst()) + Self.durationEpsilon
                        >= min(Self.minimumDuration, sourceDuration)
                    {
                        cut = clip.span.end
                        remaining.removeFirst()
                    } else {
                        var clampedCut = clip.span.end - Self.minimumClipDuration
                        if clip.span.end - clampedCut < Self.minimumClipDuration {
                            clampedCut = clampedCut.nextDown
                        }
                        if clampedCut < Self.minimumClipDuration || clampedCut <= clip.span.start {
                            cut = clip.span.start
                        } else {
                            cut = clampedCut
                            remaining[0] = TimelineClip(
                                id: clip.id,
                                span: TimelineSpan(start: cut, end: clip.span.end),
                                isDeleted: false
                            )
                        }
                    }
                } else {
                    remaining[0] = TimelineClip(
                        id: clip.id,
                        span: TimelineSpan(start: cut, end: clip.span.end),
                        isDeleted: false
                    )
                }
            }
            // A cut inside deleted footage takes all of it.
            while let clip = remaining.first, clip.isDeleted {
                cut = clip.span.end
                remaining.removeFirst()
            }
        }
        guard !remaining.isEmpty else { return nil }

        guard cut > 0 else { return remaining }
        let id = clips[0].isDeleted ? clips[0].id : trimmedClipID
        return [TimelineClip(id: id, span: TimelineSpan(start: 0, end: cut), isDeleted: true)] + remaining
    }

    private func clipsTrimmingEnd(to time: Double, trimmedClipID: UUID) -> [TimelineClip]? {
        guard let lastKeptIndex = clips.lastIndex(where: { !$0.isDeleted }) else { return nil }
        var cut = max(min(sourceDuration, time), trimLimit(for: .end))
        var remaining = Array(clips[...lastKeptIndex])
        let lastIndex = remaining.count - 1

        if cut >= remaining[lastIndex].span.end {
            if sourceDuration - cut < Self.minimumClipDuration {
                cut = sourceDuration
            }
            remaining[lastIndex] = TimelineClip(
                id: remaining[lastIndex].id,
                span: TimelineSpan(start: remaining[lastIndex].span.start, end: cut),
                isDeleted: false
            )
        } else {
            remaining.removeAll { $0.span.start >= cut }
            if let clip = remaining.last, !clip.isDeleted, clip.span.end > cut {
                if clip.span.end - cut < Self.minimumClipDuration {
                    cut = clip.span.end
                } else if cut - clip.span.start < Self.minimumClipDuration {
                    if Self.keptDuration(of: remaining.dropLast()) + Self.durationEpsilon
                        >= min(Self.minimumDuration, sourceDuration)
                    {
                        cut = clip.span.start
                        remaining.removeLast()
                    } else {
                        var clampedCut = clip.span.start + Self.minimumClipDuration
                        if clampedCut - clip.span.start < Self.minimumClipDuration {
                            clampedCut = clampedCut.nextUp
                        }
                        if sourceDuration - clampedCut < Self.minimumClipDuration || clampedCut >= clip.span.end {
                            cut = clip.span.end
                        } else {
                            cut = clampedCut
                            remaining[remaining.count - 1] = TimelineClip(
                                id: clip.id,
                                span: TimelineSpan(start: clip.span.start, end: cut),
                                isDeleted: false
                            )
                        }
                    }
                } else {
                    remaining[remaining.count - 1] = TimelineClip(
                        id: clip.id,
                        span: TimelineSpan(start: clip.span.start, end: cut),
                        isDeleted: false
                    )
                }
            }
            while let clip = remaining.last, clip.isDeleted {
                cut = clip.span.start
                remaining.removeLast()
            }
        }
        guard !remaining.isEmpty else { return nil }

        guard cut < sourceDuration, let lastClip = clips.last else { return remaining }
        let id = lastClip.isDeleted ? lastClip.id : trimmedClipID
        return remaining + [TimelineClip(id: id, span: TimelineSpan(start: cut, end: sourceDuration), isDeleted: true)]
    }

    private static func keptDuration(of clips: some Sequence<TimelineClip>) -> Double {
        clips.filter { !$0.isDeleted }.reduce(0) { $0 + $1.span.duration }
    }

    func playableSourceTime(atOrAfter time: Double) -> Double? {
        guard time.isFinite else { return nil }
        let clamped = min(max(0, time), sourceDuration)

        if let deleted = deletedClips.first(where: {
            clamped >= $0.span.start && clamped < $0.span.end
        }) {
            return keptRanges.first { $0.start >= deleted.span.end }?.start
        }

        for range in keptRanges {
            if clamped < range.start {
                return range.start
            }
            if clamped <= range.end {
                return clamped
            }
        }
        return nil
    }

    /// The latest kept time at or before `time`, for playing and stepping
    /// backward over deleted clips.
    func playableSourceTime(atOrBefore time: Double) -> Double? {
        guard time.isFinite else { return nil }
        let clamped = min(max(0, time), sourceDuration)
        for range in keptRanges.reversed() {
            if clamped > range.end {
                return range.end
            }
            if clamped >= range.start {
                return clamped
            }
        }
        return nil
    }

    func sourceTime(forEditedTime time: Double) -> Double? {
        guard time.isFinite, time >= 0, time <= editedDuration else { return nil }
        var cursor = 0.0
        for (index, range) in keptRanges.enumerated() {
            let next = cursor + range.duration
            if time < next - 1e-12 || index == keptRanges.count - 1 {
                let candidate = min(range.end, max(range.start, range.start + time - cursor))
                if index < keptRanges.count - 1 && candidate >= range.end {
                    return keptRanges[index + 1].start
                }
                return candidate
            }
            cursor = next
        }
        return nil
    }

    func editedTime(forSourceTime time: Double) -> Double? {
        guard time.isFinite else { return nil }
        var cursor = 0.0
        for (index, range) in keptRanges.enumerated() {
            let includesFinalBoundary = index == keptRanges.count - 1 && time == range.end
            if time >= range.start && (time < range.end || includesFinalBoundary) {
                return cursor + time - range.start
            }
            cursor += range.duration
        }
        return nil
    }
}

/// Undo and redo for the preview's timeline. Each step keeps the whole edit
/// from before a change, since a TimelineEdit is a small value.
struct TimelineHistory: Sendable {
    /// Changes to one zoom scene's focus or settings this close together,
    /// such as the moves of a slider drag, undo as one step.
    static let coalescingInterval: TimeInterval = 1

    private struct Entry: Sendable {
        let edit: TimelineEdit
        let actionName: String
    }

    private var undoStack: [Entry] = []
    private var redoStack: [Entry] = []
    private var lastAdjustment: (adjustment: Adjustment, date: Date)?

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoActionName: String? { undoStack.last?.actionName }
    var redoActionName: String? { redoStack.last?.actionName }

    mutating func record(
        from previous: TimelineEdit,
        to current: TimelineEdit,
        actionName: String? = nil,
        at date: Date = .now
    ) {
        guard previous != current else { return }
        redoStack.removeAll()
        let adjustment = Adjustment(from: previous, to: current)
        if let adjustment, let lastAdjustment, lastAdjustment.adjustment == adjustment,
            date.timeIntervalSince(lastAdjustment.date) < Self.coalescingInterval
        {
            if undoStack.last?.edit == current {
                undoStack.removeLast()
                self.lastAdjustment = nil
            } else {
                self.lastAdjustment = (adjustment, date)
            }
            return
        }
        lastAdjustment = adjustment.map { ($0, date) }
        let name = actionName ?? Self.describeChange(from: previous, to: current)
        undoStack.append(Entry(edit: previous, actionName: name))
    }

    /// Returns the edit to show instead of `current`, or nil when there is
    /// nothing to undo.
    mutating func undo(from current: TimelineEdit) -> TimelineEdit? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(Entry(edit: current, actionName: previous.actionName))
        lastAdjustment = nil
        return previous.edit
    }

    mutating func redo(from current: TimelineEdit) -> TimelineEdit? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(Entry(edit: current, actionName: next.actionName))
        lastAdjustment = nil
        return next.edit
    }

    static func describeChange(from previous: TimelineEdit, to current: TimelineEdit) -> String {
        if !current.hasMeaningfulChanges && current.clips.count == 1 && previous.hasMeaningfulChanges
            && (previous.deletedClips.count > 1 || (!previous.deletedClips.isEmpty && !previous.zoomScenes.isEmpty)
                || previous.zoomScenes.count > 1)
        {
            return "Revert to Original"
        }
        if previous.clips == current.clips {
            if current.zoomScenes.count > previous.zoomScenes.count {
                return "Add Zoom"
            }
            if current.zoomScenes.count < previous.zoomScenes.count {
                return current.zoomScenes.isEmpty && previous.zoomScenes.count > 1
                    ? "Clean Up Zooms"
                    : "Delete Zoom"
            }
            let changed = zip(previous.zoomScenes, current.zoomScenes).filter { $0 != $1 }
            if changed.count == 1, let (before, after) = changed.first {
                if before.span != after.span {
                    if abs(before.span.duration - after.span.duration) < 1e-6 {
                        return "Move Zoom"
                    }
                    return "Resize Zoom"
                }
                if before.focalPoint != after.focalPoint {
                    return "Aim Zoom"
                }
                if before.settings != after.settings {
                    return "Zoom Settings"
                }
            }
            return "Edit Zoom"
        }

        if previous.zoomScenes != current.zoomScenes {
            return "Revert to Original"
        }

        if current.clips.count == previous.clips.count + 1
            && previous.deletedClips.count == current.deletedClips.count
        {
            return "Split Clip"
        }
        if current.clips.count == previous.clips.count {
            let newlyDeleted = zip(previous.clips, current.clips).filter { !$0.isDeleted && $1.isDeleted }.count
            let newlyRestored = zip(previous.clips, current.clips).filter { $0.isDeleted && !$1.isDeleted }.count
            if newlyDeleted == 1 && newlyRestored == 0 {
                return "Delete Clip"
            }
            if newlyRestored == 1 && newlyDeleted == 0 {
                return "Restore Clip"
            }
        }
        if previous.firstKeptTime != current.firstKeptTime || previous.lastKeptTime != current.lastKeptTime {
            return "Trim"
        }
        return "Timeline Edit"
    }

    /// A change to only the focus or only the settings of one zoom scene.
    private enum Adjustment: Equatable {
        case focalPoint(ZoomScene.ID)
        case settings(ZoomScene.ID)

        init?(from previous: TimelineEdit, to current: TimelineEdit) {
            guard
                previous.clips == current.clips,
                previous.zoomScenes.map(\.id) == current.zoomScenes.map(\.id)
            else { return nil }
            let changed = zip(previous.zoomScenes, current.zoomScenes).filter { $0 != $1 }
            guard changed.count == 1, let (before, after) = changed.first, before.span == after.span else {
                return nil
            }
            if before.settings == after.settings {
                self = .focalPoint(after.id)
            } else if before.focalPoint == after.focalPoint {
                self = .settings(after.id)
            } else {
                return nil
            }
        }
    }
}

/// The edits saved with a recording, so closing the preview keeps them. They
/// live in an extended attribute on the video, which follows the file when
/// it is renamed or moved and stays behind when the file is shared.
enum SavedTimelineEdit {
    static let attributeName = "com.rselbach.reel.edits"

    private struct Stored: Codable {
        struct Clip: Codable {
            let start: Double
            let end: Double
            let isDeleted: Bool
        }

        struct Zoom: Codable {
            let start: Double
            let end: Double
            let focalX: Double
            let focalY: Double
            let scale: Double
            let transition: Double
        }

        var version = 1
        let sourceDuration: Double
        let clips: [Clip]
        let zoomScenes: [Zoom]
    }

    static func encode(_ edit: TimelineEdit) throws -> Data {
        try JSONEncoder().encode(
            Stored(
                sourceDuration: edit.sourceDuration,
                clips: edit.clips.map { Stored.Clip(start: $0.span.start, end: $0.span.end, isDeleted: $0.isDeleted) },
                zoomScenes: edit.zoomScenes.map {
                    Stored.Zoom(
                        start: $0.span.start,
                        end: $0.span.end,
                        focalX: $0.focalPoint.x,
                        focalY: $0.focalPoint.y,
                        scale: $0.settings.level.scale,
                        transition: $0.settings.transitionSpeed.rawValue
                    )
                }
            ))
    }

    /// Rebuilds the edit through the same operations the timeline uses, so
    /// saved data that breaks the timeline's rules, or belongs to a file of
    /// another length, is ignored rather than trusted.
    static func decode(_ data: Data, sourceDuration: Double) -> TimelineEdit? {
        guard
            let stored = try? JSONDecoder().decode(Stored.self, from: data),
            stored.version == 1,
            stored.sourceDuration.isFinite,
            stored.sourceDuration > 0,
            abs(stored.sourceDuration - sourceDuration) <= 0.05,
            isValidStoredClips(stored.clips, sourceDuration: stored.sourceDuration),
            var edit = TimelineEdit(sourceDuration: sourceDuration)
        else { return nil }

        for clip in stored.clips.dropFirst() {
            let splitTime = min(clip.start, sourceDuration)
            guard edit.splitClip(at: splitTime) != nil else { return nil }
        }
        for clip in stored.clips where clip.isDeleted {
            let start = min(clip.start, sourceDuration)
            guard let id = edit.clipID(at: start), edit.deleteClip(id: id) else { return nil }
        }
        for zoom in stored.zoomScenes {
            guard
                zoom.start.isFinite,
                zoom.end.isFinite,
                zoom.start >= 0,
                zoom.end <= stored.sourceDuration
            else { return nil }
            let clampedEnd = min(zoom.end, sourceDuration)
            guard
                let focalPoint = UnitPoint2D(x: zoom.focalX, y: zoom.focalY),
                let speed = ZoomSceneSettings.TransitionSpeed(rawValue: zoom.transition),
                (try? edit.addZoomScene(
                    span: TimelineSpan(start: zoom.start, end: clampedEnd),
                    focalPoint: focalPoint,
                    settings: ZoomSceneSettings(level: .init(scale: zoom.scale), transitionSpeed: speed)
                )) != nil
            else { return nil }
        }
        return edit
    }

    private static func isValidStoredClips(_ clips: [Stored.Clip], sourceDuration: Double) -> Bool {
        guard let first = clips.first, let last = clips.last else { return false }
        guard first.start == 0, abs(last.end - sourceDuration) <= 1e-9 else { return false }
        var expectedStart = 0.0
        for clip in clips {
            guard
                clip.start.isFinite,
                clip.end.isFinite,
                clip.start < clip.end,
                abs(clip.start - expectedStart) <= 1e-9
            else { return false }
            expectedStart = clip.end
        }
        return true
    }

    static func load(from url: URL, sourceDuration: Double) -> TimelineEdit? {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            let size = getxattr(path, attributeName, nil, 0, 0, 0)
            guard size > 0 else { return nil }
            var data = Data(count: size)
            let read = data.withUnsafeMutableBytes { getxattr(path, attributeName, $0.baseAddress, size, 0, 0) }
            guard read == size else { return nil }
            return decode(data, sourceDuration: sourceDuration)
        }
    }

    /// Saves the edit, or removes the saved one once nothing is edited.
    static func save(_ edit: TimelineEdit, to url: URL) throws {
        guard edit.hasMeaningfulChanges else {
            try url.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw POSIXError(.EINVAL) }
                guard removexattr(path, attributeName, 0) == 0 || errno == ENOATTR || errno == ENOTSUP else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            return
        }
        let data = try encode(edit)
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            let result = data.withUnsafeBytes { setxattr(path, attributeName, $0.baseAddress, data.count, 0, 0) }
            guard result == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }
}
