import AppKit
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel", category: "RegionSelection")

enum RegionMath {
    /// Selections smaller than this (in points) are treated as stray clicks.
    static let minimumSelectionSize: CGFloat = 20

    /// Converts a selection rect in a screen's local Cocoa coordinates
    /// (origin bottom-left, Y up) to display-local Quartz coordinates (origin
    /// top-left, Y down) — the space SCStreamConfiguration.sourceRect expects.
    static func quartzRect(fromScreenLocalCocoa rect: CGRect, screenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: screenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Places a display-local Quartz region into global Quartz space.
    static func globalQuartzFrame(regionRect: CGRect, displayFrame: CGRect) -> CGRect {
        CGRect(
            x: displayFrame.minX + regionRect.minX,
            y: displayFrame.minY + regionRect.minY,
            width: regionRect.width,
            height: regionRect.height
        )
    }
}

enum RegionSelectionLabel {
    static let margin: CGFloat = 8
    static let padding = CGSize(width: 10, height: 5)

    @MainActor
    static func text(
        for rect: CGRect,
        backingScaleFactor: CGFloat,
        maxHeight: CGFloat?,
        codec: AppSettings.VideoCodec
    ) -> String {
        let dimensions = ScreenRecorder.outputDimensions(
            width: Int(rect.width * backingScaleFactor),
            height: Int(rect.height * backingScaleFactor),
            maxHeight: maxHeight,
            codec: codec
        )
        return "\(dimensions.width) × \(dimensions.height) px"
    }

    /// Puts the readout just above the selection, tucking it inside the top edge
    /// when the selection is close enough to the top that it would be clipped.
    static func origin(for rect: CGRect, labelSize: CGSize, in bounds: CGRect) -> CGPoint {
        let above = rect.maxY + margin
        let fitsAbove = above + labelSize.height <= bounds.maxY
        let y = fitsAbove ? above : max(bounds.minY, rect.maxY - labelSize.height - margin)
        let x = min(
            max(bounds.minX, rect.midX - labelSize.width / 2),
            max(bounds.minX, bounds.maxX - labelSize.width)
        )
        return CGPoint(x: x, y: y)
    }
}

enum RegionAspectPreset: String, CaseIterable, Equatable {
    case free
    case widescreen
    case standard
    case square

    var title: String {
        switch self {
        case .free: return "Free"
        case .widescreen: return "16:9"
        case .standard: return "4:3"
        case .square: return "1:1"
        }
    }

    var ratio: CGFloat? {
        switch self {
        case .free: return nil
        case .widescreen: return 16.0 / 9.0
        case .standard: return 4.0 / 3.0
        case .square: return 1.0
        }
    }
}

enum RegionAspectConstraint {
    /// Held while dragging to lock the selection to the shape most demo
    /// recordings are eventually shown at.
    static let ratio: CGFloat = 16.0 / 9.0
    static let label = "16:9"

    /// Reshapes an existing selection around its center to match `ratio`,
    /// clamped inside `bounds` and respecting `minimumSize`.
    static func applied(
        ratio: CGFloat,
        to rect: CGRect,
        in bounds: CGRect,
        minimumSize: CGFloat = RegionMath.minimumSelectionSize
    ) -> CGRect {
        let minHeight = max(minimumSize, minimumSize / ratio)
        var width = rect.width
        var height = width / ratio
        if height > bounds.height {
            height = bounds.height
            width = height * ratio
        }
        if width > bounds.width {
            width = bounds.width
            height = width / ratio
        }
        if height < minHeight {
            height = min(minHeight, bounds.height)
            width = min(height * ratio, bounds.width)
            height = width / ratio
        }
        let originX = min(max(bounds.minX, rect.midX - width / 2), bounds.maxX - width)
        let originY = min(max(bounds.minY, rect.midY - height / 2), bounds.maxY - height)
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    /// Builds a ratio-locked rect between the anchor and the pointer. The
    /// dominant axis of the drag drives the size, so the selection follows
    /// whichever direction the user is actually pulling.
    static func rect(anchor: CGPoint, current: CGPoint, ratio: CGFloat = ratio) -> CGRect {
        let dx = current.x - anchor.x
        let dy = current.y - anchor.y

        var width = abs(dx)
        var height = abs(dy)
        if width / ratio >= height {
            height = width / ratio
        } else {
            width = height * ratio
        }

        return CGRect(
            x: dx < 0 ? anchor.x - width : anchor.x,
            y: dy < 0 ? anchor.y - height : anchor.y,
            width: width,
            height: height
        )
    }

    /// Builds a ratio-locked rect without crossing the screen edge. Scaling
    /// both dimensions together preserves the ratio when the pointer leaves
    /// the display.
    static func rect(
        anchor: CGPoint,
        current: CGPoint,
        in bounds: CGRect,
        ratio: CGFloat = ratio,
        minimumSize: CGFloat = 0
    ) -> CGRect {
        let raw = rect(anchor: anchor, current: current, ratio: ratio)
        let minimumHeight = max(minimumSize, minimumSize / ratio)
        var height = max(raw.height, minimumHeight)
        var width = height * ratio

        let availableWidth =
            current.x < anchor.x
            ? anchor.x - bounds.minX
            : bounds.maxX - anchor.x
        let availableHeight =
            current.y < anchor.y
            ? anchor.y - bounds.minY
            : bounds.maxY - anchor.y
        let scale = min(
            1,
            min(
                max(0, availableWidth) / max(width, 1),
                max(0, availableHeight) / max(height, 1)
            )
        )
        width *= scale
        height *= scale

        return CGRect(
            x: current.x < anchor.x ? anchor.x - width : anchor.x,
            y: current.y < anchor.y ? anchor.y - height : anchor.y,
            width: width,
            height: height
        )
    }
}

enum RegionAdjustment {
    /// How close to an edge counts as grabbing a corner or edge handle rather than the body.
    static let handleHitSize: CGFloat = 14
    /// Minimum drag distance (in points) outside an existing selection before
    /// wiping it to start a fresh selection, preventing 1px misses from clearing it.
    static let redrawDragThreshold: CGFloat = 8
    static let nudgeStep: CGFloat = 1
    static let coarseNudgeStep: CGFloat = 10

    enum Handle: Equatable {
        case bottomLeft
        case bottomRight
        case topLeft
        case topRight
        case left
        case right
        case top
        case bottom
        case move
    }

    static func handle(at point: CGPoint, in rect: CGRect, hitSize: CGFloat = handleHitSize) -> Handle? {
        let effectiveHitSize = max(0, min(hitSize, rect.width / 3, rect.height / 3))
        guard rect.insetBy(dx: -effectiveHitSize, dy: -effectiveHitSize).contains(point) else { return nil }

        let nearLeft = abs(point.x - rect.minX) <= effectiveHitSize
        let nearRight = abs(point.x - rect.maxX) <= effectiveHitSize
        let nearBottom = abs(point.y - rect.minY) <= effectiveHitSize
        let nearTop = abs(point.y - rect.maxY) <= effectiveHitSize

        switch (nearLeft, nearRight, nearBottom, nearTop) {
        case (true, _, true, _): return .bottomLeft
        case (_, true, true, _): return .bottomRight
        case (true, _, _, true): return .topLeft
        case (_, true, _, true): return .topRight
        case (true, false, false, false): return .left
        case (false, true, false, false): return .right
        case (false, false, true, false): return .bottom
        case (false, false, false, true): return .top
        default: return rect.contains(point) ? .move : nil
        }
    }

    /// Nudges a selection by `(dx, dy)` while keeping it entirely within `bounds`.
    static func nudged(rect: CGRect, dx: CGFloat, dy: CGFloat, bounds: CGRect) -> CGRect {
        let x = min(max(bounds.minX, rect.origin.x + dx), max(bounds.minX, bounds.maxX - rect.width))
        let y = min(max(bounds.minY, rect.origin.y + dy), max(bounds.minY, bounds.maxY - rect.height))
        return CGRect(x: x, y: y, width: rect.width, height: rect.height)
    }

    /// Applies a drag to the selection, keeping it at least minimumSize on
    /// each edge and entirely within the screen.
    static func adjusted(
        rect: CGRect,
        handle: Handle,
        delta: CGPoint,
        bounds: CGRect,
        minimumSize: CGFloat,
        lockedRatio: CGFloat? = nil
    ) -> CGRect {
        if let lockedRatio, handle != .move {
            return ratioLockedAdjustment(
                rect: rect,
                handle: handle,
                delta: delta,
                bounds: bounds,
                minimumSize: minimumSize,
                ratio: lockedRatio
            )
        }

        if handle == .move {
            var result = rect.offsetBy(dx: delta.x, dy: delta.y).standardized
            result.size.width = min(max(minimumSize, result.width), bounds.width)
            result.size.height = min(max(minimumSize, result.height), bounds.height)
            result.origin.x = min(max(bounds.minX, result.minX), bounds.maxX - result.width)
            result.origin.y = min(max(bounds.minY, result.minY), bounds.maxY - result.height)
            return result
        }

        var minX = rect.minX
        var maxX = rect.maxX
        var minY = rect.minY
        var maxY = rect.maxY

        switch handle {
        case .bottomLeft:
            minX = max(bounds.minX, min(rect.minX + delta.x, max(bounds.minX, maxX - minimumSize)))
            minY = max(bounds.minY, min(rect.minY + delta.y, max(bounds.minY, maxY - minimumSize)))
        case .bottomRight:
            maxX = min(bounds.maxX, max(rect.maxX + delta.x, min(bounds.maxX, minX + minimumSize)))
            minY = max(bounds.minY, min(rect.minY + delta.y, max(bounds.minY, maxY - minimumSize)))
        case .topLeft:
            minX = max(bounds.minX, min(rect.minX + delta.x, max(bounds.minX, maxX - minimumSize)))
            maxY = min(bounds.maxY, max(rect.maxY + delta.y, min(bounds.maxY, minY + minimumSize)))
        case .topRight:
            maxX = min(bounds.maxX, max(rect.maxX + delta.x, min(bounds.maxX, minX + minimumSize)))
            maxY = min(bounds.maxY, max(rect.maxY + delta.y, min(bounds.maxY, minY + minimumSize)))
        case .left:
            minX = max(bounds.minX, min(rect.minX + delta.x, max(bounds.minX, maxX - minimumSize)))
        case .right:
            maxX = min(bounds.maxX, max(rect.maxX + delta.x, min(bounds.maxX, minX + minimumSize)))
        case .bottom:
            minY = max(bounds.minY, min(rect.minY + delta.y, max(bounds.minY, maxY - minimumSize)))
        case .top:
            maxY = min(bounds.maxY, max(rect.maxY + delta.y, min(bounds.maxY, minY + minimumSize)))
        case .move:
            break
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func ratioLockedAdjustment(
        rect: CGRect,
        handle: Handle,
        delta: CGPoint,
        bounds: CGRect,
        minimumSize: CGFloat,
        ratio: CGFloat
    ) -> CGRect {
        switch handle {
        case .left, .right, .top, .bottom:
            return ratioLockedEdgeAdjustment(
                rect: rect,
                handle: handle,
                delta: delta,
                bounds: bounds,
                minimumSize: minimumSize,
                ratio: ratio
            )
        case .bottomLeft, .bottomRight, .topLeft, .topRight, .move:
            break
        }

        let anchor: CGPoint
        let originalCorner: CGPoint
        switch handle {
        case .bottomLeft:
            anchor = CGPoint(x: rect.maxX, y: rect.maxY)
            originalCorner = CGPoint(x: rect.minX, y: rect.minY)
        case .bottomRight:
            anchor = CGPoint(x: rect.minX, y: rect.maxY)
            originalCorner = CGPoint(x: rect.maxX, y: rect.minY)
        case .topLeft:
            anchor = CGPoint(x: rect.maxX, y: rect.minY)
            originalCorner = CGPoint(x: rect.minX, y: rect.maxY)
        case .topRight:
            anchor = CGPoint(x: rect.minX, y: rect.minY)
            originalCorner = CGPoint(x: rect.maxX, y: rect.maxY)
        case .left, .right, .top, .bottom, .move:
            return rect
        }

        let minimumHeight = max(minimumSize, minimumSize / ratio)
        let minimumWidth = minimumHeight * ratio
        let rawCurrent = CGPoint(
            x: originalCorner.x + delta.x,
            y: originalCorner.y + delta.y
        )
        let current = CGPoint(
            x: constrainedCoordinate(
                desired: rawCurrent.x,
                anchor: anchor.x,
                original: originalCorner.x,
                minBound: bounds.minX,
                maxBound: bounds.maxX,
                minimumExtent: minimumWidth
            ),
            y: constrainedCoordinate(
                desired: rawCurrent.y,
                anchor: anchor.y,
                original: originalCorner.y,
                minBound: bounds.minY,
                maxBound: bounds.maxY,
                minimumExtent: minimumHeight
            )
        )

        return RegionAspectConstraint.rect(
            anchor: anchor,
            current: current,
            in: bounds,
            ratio: ratio,
            minimumSize: minimumSize
        )
    }

    private static func ratioLockedEdgeAdjustment(
        rect: CGRect,
        handle: Handle,
        delta: CGPoint,
        bounds: CGRect,
        minimumSize: CGFloat,
        ratio: CGFloat
    ) -> CGRect {
        let minHeight = max(minimumSize, minimumSize / ratio)
        let minWidth = minHeight * ratio

        switch handle {
        case .left:
            let maxWidth = min(rect.maxX - bounds.minX, bounds.height * ratio)
            let desiredWidth = rect.width - delta.x
            let width = min(max(desiredWidth, minWidth), max(minWidth, maxWidth))
            let height = width / ratio
            let y = min(max(bounds.minY, rect.midY - height / 2), bounds.maxY - height)
            return CGRect(x: rect.maxX - width, y: y, width: width, height: height)
        case .right:
            let maxWidth = min(bounds.maxX - rect.minX, bounds.height * ratio)
            let desiredWidth = rect.width + delta.x
            let width = min(max(desiredWidth, minWidth), max(minWidth, maxWidth))
            let height = width / ratio
            let y = min(max(bounds.minY, rect.midY - height / 2), bounds.maxY - height)
            return CGRect(x: rect.minX, y: y, width: width, height: height)
        case .bottom:
            let maxHeight = min(rect.maxY - bounds.minY, bounds.width / ratio)
            let desiredHeight = rect.height - delta.y
            let height = min(max(desiredHeight, minHeight), max(minHeight, maxHeight))
            let width = height * ratio
            let x = min(max(bounds.minX, rect.midX - width / 2), bounds.maxX - width)
            return CGRect(x: x, y: rect.maxY - height, width: width, height: height)
        case .top:
            let maxHeight = min(bounds.maxY - rect.minY, bounds.width / ratio)
            let desiredHeight = rect.height + delta.y
            let height = min(max(desiredHeight, minHeight), max(minHeight, maxHeight))
            let width = height * ratio
            let x = min(max(bounds.minX, rect.midX - width / 2), bounds.maxX - width)
            return CGRect(x: x, y: rect.minY, width: width, height: height)
        default:
            return rect
        }
    }

    private static func constrainedCoordinate(
        desired: CGFloat,
        anchor: CGFloat,
        original: CGFloat,
        minBound: CGFloat,
        maxBound: CGFloat,
        minimumExtent: CGFloat
    ) -> CGFloat {
        let lowSpace = max(0, anchor - minBound)
        let highSpace = max(0, maxBound - anchor)
        let originalLow = original < anchor
        let wantsLow = desired == anchor ? originalLow : desired < anchor
        let lowHasRoom = minimumExtent > 0 ? lowSpace >= minimumExtent : lowSpace > 0
        let highHasRoom = minimumExtent > 0 ? highSpace >= minimumExtent : highSpace > 0
        let fallbackStep = max(minimumExtent, 1)

        if wantsLow {
            if lowHasRoom {
                return desired < anchor ? desired : anchor - fallbackStep
            }
            if highSpace > lowSpace {
                return anchor + fallbackStep
            }
            return desired < anchor ? desired : anchor - fallbackStep
        } else {
            if highHasRoom {
                return desired > anchor ? desired : anchor + fallbackStep
            }
            if lowSpace > highSpace {
                return anchor - fallbackStep
            }
            return desired > anchor ? desired : anchor + fallbackStep
        }
    }
}

/// A user-selected screen region to record.
struct RecordingRegion: Equatable {
    let displayID: CGDirectDisplayID
    /// Display-local Quartz rect (origin top-left), in points.
    let rect: CGRect

    init(displayID: CGDirectDisplayID, rect: CGRect) {
        self.displayID = displayID
        self.rect = rect
    }

    init?(screen: NSScreen, screenLocalCocoaRect: CGRect) {
        guard let displayID = screen.displayID else { return nil }
        self.displayID = displayID
        self.rect = RegionMath.quartzRect(
            fromScreenLocalCocoa: screenLocalCocoaRect,
            screenHeight: screen.frame.height
        )
    }
}

/// Full-screen drag-to-select overlay, one window per display.
@MainActor
final class RegionSelector {
    private(set) var windows: [RegionSelectionWindow] = []
    private var continuation: CheckedContinuation<RecordingRegion?, Never>?
    private var keyMonitor: Any?
    private var resignObserver: NSObjectProtocol?

    /// Presents the selection overlays and resolves with the chosen region,
    /// or nil when the user cancels with Esc or the calling task is cancelled.
    func select() async -> RecordingRegion? {
        guard continuation == nil, !Task.isCancelled else { return nil }
        guard !NSScreen.screens.isEmpty else {
            logger.error("Cannot select region: no screens available")
            return nil
        }

        NSApplication.shared.activate(ignoringOtherApps: true)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                beginSelection(continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in
                self.finish(with: nil)
            }
        }
    }

    private func beginSelection(continuation: CheckedContinuation<RecordingRegion?, Never>) {
        guard !Task.isCancelled else {
            continuation.resume(returning: nil)
            return
        }

        self.continuation = continuation
        installCancelMonitors()

        for screen in NSScreen.screens {
            let window = RegionSelectionWindow(screen: screen)
            window.onSelection = { [weak self] rect in
                guard let region = RecordingRegion(screen: screen, screenLocalCocoaRect: rect) else {
                    logger.error("Selected screen has no display ID; cancelling region selection")
                    self?.finish(with: nil)
                    return
                }
                self?.finish(with: region)
            }
            window.onCancel = { [weak self] in
                self?.finish(with: nil)
            }
            window.onSelectionStart = { [weak self, weak window] in
                guard let self, let activeWindow = window else { return }
                self.clearSiblingSelections(except: activeWindow)
            }
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
        }
    }

    private func clearSiblingSelections(except activeWindow: RegionSelectionWindow) {
        for sibling in windows where sibling !== activeWindow {
            sibling.resetSelection()
        }
    }

    private func installCancelMonitors() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == KeyCode.escape {
                self?.finish(with: nil)
                return nil
            }
            return event
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApplication.shared,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.finish(with: nil)
            }
        }
    }

    private func removeCancelMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
    }

    private func finish(with region: RecordingRegion?) {
        guard let continuation else { return }
        self.continuation = nil
        removeCancelMonitors()
        for window in windows {
            window.orderOut(nil)
            window.close()
        }
        windows = []
        continuation.resume(returning: region)
    }
}

final class RegionSelectionWindow: NSWindow {
    var onSelection: ((CGRect) -> Void)? {
        get { selectionView?.onSelection }
        set { selectionView?.onSelection = newValue }
    }

    var onCancel: (() -> Void)? {
        get { selectionView?.onCancel }
        set { selectionView?.onCancel = newValue }
    }

    var onSelectionStart: (() -> Void)? {
        get { selectionView?.onSelectionStart }
        set { selectionView?.onSelectionStart = newValue }
    }

    private var selectionView: RegionSelectionView? {
        contentView as? RegionSelectionView
    }

    func resetSelection() {
        selectionView?.resetSelection()
    }

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = RegionSelectionView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            backingScaleFactor: screen.backingScaleFactor
        )
        view.autoresizingMask = [.width, .height]
        contentView = view
    }

    override var canBecomeKey: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard selectionView?.handleKeyDown(event) == true else {
            super.keyDown(with: event)
            return
        }
    }

    override func keyUp(with event: NSEvent) {
        guard selectionView?.handleKeyUp(event) == true else {
            super.keyUp(with: event)
            return
        }
    }

    override func flagsChanged(with event: NSEvent) {
        selectionView?.handleFlagsChanged(event)
    }
}

enum RegionActionBarLayout {
    static let margin: CGFloat = 12

    /// Places the floating action bar centered below the selection, flipping
    /// above when too close to the bottom edge, or tucking inside when neither
    /// fits. Clamps horizontally within `bounds`.
    static func frame(for selectionRect: CGRect, barSize: CGSize, in bounds: CGRect) -> CGRect {
        let minX = bounds.minX + margin
        let maxX = max(minX, bounds.maxX - barSize.width - margin)
        let x = min(max(minX, selectionRect.midX - barSize.width / 2), maxX)

        let belowY = selectionRect.minY - margin - barSize.height
        let aboveY = selectionRect.maxY + margin
        let y: CGFloat
        if belowY >= bounds.minY + margin {
            y = belowY
        } else if aboveY + barSize.height <= bounds.maxY - margin {
            y = aboveY
        } else {
            y = min(
                max(bounds.minY + margin, selectionRect.minY + margin),
                max(bounds.minY + margin, bounds.maxY - barSize.height - margin)
            )
        }

        return CGRect(origin: CGPoint(x: x, y: y), size: barSize)
    }
}

enum RegionHintLayout {
    static let topOffset: CGFloat = 80
    static let bottomOffset: CGFloat = 32
    static let collisionPadding: CGFloat = 12

    /// Places the hint banner near the top of the screen, moving it to the
    /// bottom whenever `selectionRect` would overlap it.
    static func frame(hintSize: CGSize, selectionRect: CGRect?, in bounds: CGRect) -> CGRect {
        let x = (bounds.width - hintSize.width) / 2
        let topFrame = CGRect(
            x: x,
            y: max(bounds.minY + bottomOffset, bounds.maxY - topOffset),
            width: hintSize.width,
            height: hintSize.height
        )
        guard let selectionRect else { return topFrame }

        let paddedTop = topFrame.insetBy(dx: -collisionPadding, dy: -collisionPadding)
        if !paddedTop.intersects(selectionRect) {
            return topFrame
        }

        let bottomFrame = CGRect(
            x: x,
            y: bounds.minY + bottomOffset,
            width: hintSize.width,
            height: hintSize.height
        )
        let paddedBottom = bottomFrame.insetBy(dx: -collisionPadding, dy: -collisionPadding)
        if !paddedBottom.intersects(selectionRect) {
            return bottomFrame
        }

        let topOverlap = paddedTop.intersection(selectionRect)
        let bottomOverlap = paddedBottom.intersection(selectionRect)
        let topArea = topOverlap.isNull ? 0 : topOverlap.width * topOverlap.height
        let bottomArea = bottomOverlap.isNull ? 0 : bottomOverlap.width * bottomOverlap.height
        return bottomArea < topArea ? bottomFrame : topFrame
    }
}

private enum RegionKeyCode {
    static let numpadEnter: UInt16 = 76
    static let leftArrow: UInt16 = 123
    static let rightArrow: UInt16 = 124
    static let downArrow: UInt16 = 125
    static let upArrow: UInt16 = 126
}

final class RegionSelectionView: NSView {
    var onSelection: ((CGRect) -> Void)?
    var onCancel: (() -> Void)?
    var onSelectionStart: (() -> Void)?

    private enum Phase {
        case idle
        /// Dragging out a new selection.
        case drawing
        /// Selection drawn; the user can nudge it before committing.
        case adjusting
    }

    private var phase: Phase = .idle
    private var startPoint: NSPoint?
    private(set) var currentRect: CGRect?
    private var activeHandle: RegionAdjustment.Handle?
    private var handleDragOrigin: CGPoint?
    private var rectAtHandleDragStart: CGRect?
    private var pendingRedrawOrigin: CGPoint?
    private var lastDragPoint: CGPoint?
    private var isRatioLocked = false
    private var isSpacePressed = false
    private var selectedPreset: RegionAspectPreset = .free
    private let backingScaleFactor: CGFloat
    private let hintLabel: NSTextField
    private let actionBar: NSVisualEffectView
    private let presetControl: NSSegmentedControl
    private var hoverTrackingArea: NSTrackingArea?

    private enum Hint {
        static let draw = "Drag to select the area to record — hold ⇧ for 16:9, Space to pan, Esc to cancel"
        static let adjust = "Drag handles or use Arrow keys to nudge — Space to pan, Return to record, Esc to cancel"
    }

    init(frame frameRect: NSRect, backingScaleFactor: CGFloat) {
        self.backingScaleFactor = backingScaleFactor
        hintLabel = NSTextField(labelWithString: Hint.draw)
        actionBar = NSVisualEffectView(frame: .zero)
        presetControl = NSSegmentedControl(
            labels: RegionAspectPreset.allCases.map(\.title),
            trackingMode: .selectOne,
            target: nil,
            action: nil
        )
        super.init(frame: frameRect)

        hintLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        hintLabel.textColor = .white
        hintLabel.backgroundColor = NSColor.black.withAlphaComponent(0.6)
        hintLabel.drawsBackground = true
        hintLabel.alignment = .center
        hintLabel.wantsLayer = true
        hintLabel.layer?.cornerRadius = 6
        hintLabel.layer?.masksToBounds = true
        addSubview(hintLabel)

        setupActionBar()
        layoutHint()
    }

    required init?(coder: NSCoder) {
        backingScaleFactor = 1
        hintLabel = NSTextField(labelWithString: "")
        actionBar = NSVisualEffectView(frame: .zero)
        presetControl = NSSegmentedControl()
        super.init(coder: coder)
    }

    private func setupActionBar() {
        actionBar.material = .hudWindow
        actionBar.blendingMode = .withinWindow
        actionBar.state = .active
        actionBar.appearance = NSAppearance(named: .darkAqua)
        actionBar.wantsLayer = true
        actionBar.layer?.cornerRadius = 10
        actionBar.layer?.masksToBounds = true
        actionBar.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        actionBar.isHidden = true

        let cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancelButtonClicked))
        cancelButton.bezelStyle = .rounded
        cancelButton.controlSize = .regular

        presetControl.selectedSegment = 0
        presetControl.target = self
        presetControl.action = #selector(presetChanged(_:))
        presetControl.segmentStyle = .rounded

        let recordButton = NSButton(title: "Record", target: self, action: #selector(recordButtonClicked))
        recordButton.bezelStyle = .rounded
        recordButton.bezelColor = .systemRed
        recordButton.contentTintColor = .white
        recordButton.controlSize = .regular

        let stack = NSStackView(views: [cancelButton, presetControl, recordButton])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.alignment = .centerY
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false

        actionBar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: actionBar.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: actionBar.trailingAnchor),
            stack.topAnchor.constraint(equalTo: actionBar.topAnchor),
            stack.bottomAnchor.constraint(equalTo: actionBar.bottomAnchor),
        ])
        addSubview(actionBar)
    }

    @objc private func cancelButtonClicked() {
        onCancel?()
    }

    @objc private func recordButtonClicked() {
        commit()
    }

    @objc private func presetChanged(_ sender: NSSegmentedControl) {
        let presets = RegionAspectPreset.allCases
        guard presets.indices.contains(sender.selectedSegment) else { return }
        selectedPreset = presets[sender.selectedSegment]
        if let ratio = selectedPreset.ratio, let rect = currentRect {
            currentRect = RegionAspectConstraint.applied(
                ratio: ratio,
                to: rect,
                in: bounds,
                minimumSize: RegionMath.minimumSelectionSize
            )
            isRatioLocked = true
            layoutChrome()
            needsDisplay = true
        } else {
            isRatioLocked = false
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    private func layoutHint() {
        hintLabel.sizeToFit()
        let hintSize = CGSize(
            width: hintLabel.frame.width + 24,
            height: hintLabel.frame.height + 12
        )
        hintLabel.frame = RegionHintLayout.frame(
            hintSize: hintSize,
            selectionRect: currentRect,
            in: bounds
        )
    }

    private func layoutActionBar() {
        guard phase == .adjusting, let rect = currentRect else {
            actionBar.isHidden = true
            return
        }
        actionBar.layoutSubtreeIfNeeded()
        let barSize = actionBar.fittingSize
        actionBar.frame = RegionActionBarLayout.frame(
            for: rect,
            barSize: barSize,
            in: bounds
        )
        actionBar.isHidden = false
    }

    private func layoutChrome() {
        layoutActionBar()
        if !hintLabel.isHidden {
            layoutHint()
        }
    }

    private func showHint(_ text: String) {
        hintLabel.stringValue = text
        hintLabel.isHidden = false
        layoutHint()
    }

    func resetSelection() {
        phase = .idle
        startPoint = nil
        currentRect = nil
        activeHandle = nil
        handleDragOrigin = nil
        rectAtHandleDragStart = nil
        pendingRedrawOrigin = nil
        lastDragPoint = nil
        isRatioLocked = false
        isSpacePressed = false
        selectedPreset = .free
        presetControl.selectedSegment = 0
        actionBar.isHidden = true
        showHint(Hint.draw)
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        updateCursor(at: point)
    }

    private func updateCursor(at point: CGPoint) {
        if !actionBar.isHidden, actionBar.frame.contains(point) {
            NSCursor.arrow.set()
            return
        }
        if isSpacePressed {
            NSCursor.openHand.set()
            return
        }
        guard phase == .adjusting, let rect = currentRect else {
            NSCursor.crosshair.set()
            return
        }
        switch RegionAdjustment.handle(at: point, in: rect) {
        case .topLeft:
            NSCursor.frameResize(position: .topLeft, directions: .all).set()
        case .topRight:
            NSCursor.frameResize(position: .topRight, directions: .all).set()
        case .bottomLeft:
            NSCursor.frameResize(position: .bottomLeft, directions: .all).set()
        case .bottomRight:
            NSCursor.frameResize(position: .bottomRight, directions: .all).set()
        case .left, .right:
            NSCursor.resizeLeftRight.set()
        case .top, .bottom:
            NSCursor.resizeUpDown.set()
        case .move:
            NSCursor.openHand.set()
        case .none:
            NSCursor.crosshair.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        isRatioLocked = selectedPreset.ratio != nil
        pendingRedrawOrigin = nil

        // A double-click inside a drawn selection is the fast path to record.
        if phase == .adjusting, event.clickCount >= 2, let rect = currentRect, rect.contains(point) {
            commit()
            return
        }

        // Holding Space pans an existing selection from anywhere.
        if phase == .adjusting, isSpacePressed, let rect = currentRect {
            activeHandle = .move
            handleDragOrigin = point
            rectAtHandleDragStart = rect
            lastDragPoint = point
            NSCursor.closedHand.set()
            return
        }

        // Grabbing the selection or one of its 8 handles adjusts it.
        if phase == .adjusting,
            let rect = currentRect,
            let handle = RegionAdjustment.handle(at: point, in: rect)
        {
            activeHandle = handle
            handleDragOrigin = point
            rectAtHandleDragStart = rect
            lastDragPoint = point
            if handle == .move {
                NSCursor.closedHand.set()
            }
            return
        }

        // When a selection already exists, require a real drag past the
        // threshold before wiping it so a 1px handle miss never clears work.
        if phase == .adjusting, currentRect != nil {
            pendingRedrawOrigin = point
            lastDragPoint = point
            return
        }

        beginFreshDraw(at: point)
    }

    private func beginFreshDraw(at point: CGPoint) {
        onSelectionStart?()
        phase = .drawing
        startPoint = point
        lastDragPoint = point
        currentRect = nil
        activeHandle = nil
        actionBar.isHidden = true
        hintLabel.isHidden = true
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        if let pendingOrigin = pendingRedrawOrigin {
            let distance = hypot(point.x - pendingOrigin.x, point.y - pendingOrigin.y)
            guard distance >= RegionAdjustment.redrawDragThreshold else {
                lastDragPoint = point
                return
            }
            pendingRedrawOrigin = nil
            beginFreshDraw(at: pendingOrigin)
        }

        // Space-drag while drawing pans the anchor and rect together.
        if phase == .drawing, isSpacePressed, let previous = lastDragPoint, let start = startPoint {
            let dx = point.x - previous.x
            let dy = point.y - previous.y
            let shiftedStart = CGPoint(x: start.x + dx, y: start.y + dy)
            if let rect = currentRect {
                let shiftedRect = RegionAdjustment.nudged(rect: rect, dx: dx, dy: dy, bounds: bounds)
                let appliedDx = shiftedRect.minX - rect.minX
                let appliedDy = shiftedRect.minY - rect.minY
                startPoint = CGPoint(x: start.x + appliedDx, y: start.y + appliedDy)
                currentRect = shiftedRect
            } else {
                startPoint = shiftedStart
            }
            lastDragPoint = point
            needsDisplay = true
            return
        }

        lastDragPoint = point
        applyDrag(to: point, shiftPressed: event.modifierFlags.contains(.shift))
    }

    override func flagsChanged(with event: NSEvent) {
        handleFlagsChanged(event)
    }

    func handleFlagsChanged(_ event: NSEvent) {
        guard let point = lastDragPoint else { return }
        if activeHandle != nil || (startPoint != nil && currentRect != nil) {
            applyDrag(to: point, shiftPressed: event.modifierFlags.contains(.shift))
        }
    }

    private func applyDrag(to point: CGPoint, shiftPressed: Bool) {
        let lockedRatio = selectedPreset.ratio ?? (shiftPressed ? RegionAspectConstraint.ratio : nil)
        isRatioLocked = lockedRatio != nil && activeHandle != .move

        if let handle = activeHandle,
            let origin = handleDragOrigin,
            let rect = rectAtHandleDragStart
        {
            currentRect = RegionAdjustment.adjusted(
                rect: rect,
                handle: handle,
                delta: CGPoint(x: point.x - origin.x, y: point.y - origin.y),
                bounds: bounds,
                minimumSize: RegionMath.minimumSelectionSize,
                lockedRatio: lockedRatio
            )
            layoutChrome()
            needsDisplay = true
            return
        }

        guard let startPoint else { return }
        if let lockedRatio {
            currentRect = RegionAspectConstraint.rect(
                anchor: startPoint,
                current: point,
                in: bounds,
                ratio: lockedRatio
            )
        } else {
            currentRect = CGRect(
                x: min(startPoint.x, point.x),
                y: min(startPoint.y, point.y),
                width: abs(point.x - startPoint.x),
                height: abs(point.y - startPoint.y)
            ).intersection(bounds)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        isRatioLocked = selectedPreset.ratio != nil
        lastDragPoint = nil

        if pendingRedrawOrigin != nil {
            pendingRedrawOrigin = nil
            updateCursor(at: point)
            return
        }

        if activeHandle != nil {
            activeHandle = nil
            handleDragOrigin = nil
            rectAtHandleDragStart = nil
            layoutChrome()
            updateCursor(at: point)
            needsDisplay = true
            return
        }

        startPoint = nil

        guard let rect = currentRect,
            rect.width >= RegionMath.minimumSelectionSize,
            rect.height >= RegionMath.minimumSelectionSize
        else {
            // Stray click or tiny drag: keep waiting for a real selection.
            currentRect = nil
            phase = .idle
            actionBar.isHidden = true
            showHint(Hint.draw)
            updateCursor(at: point)
            needsDisplay = true
            return
        }

        // Drawing no longer commits: the selection stays put so it can be
        // nudged into place before recording starts.
        phase = .adjusting
        showHint(Hint.adjust)
        layoutActionBar()
        updateCursor(at: point)
        needsDisplay = true
    }

    /// Called by the window, which owns key handling.
    func handleKeyDown(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case KeyCode.escape:
            onCancel?()
            return true
        case KeyCode.return, RegionKeyCode.numpadEnter:
            guard phase == .adjusting else { return true }
            commit()
            return true
        case KeyCode.space:
            isSpacePressed = true
            NSCursor.openHand.set()
            return true
        case RegionKeyCode.leftArrow,
            RegionKeyCode.rightArrow,
            RegionKeyCode.upArrow,
            RegionKeyCode.downArrow:
            guard phase == .adjusting, let rect = currentRect else { return false }
            let step =
                event.modifierFlags.contains(.shift)
                ? RegionAdjustment.coarseNudgeStep
                : RegionAdjustment.nudgeStep
            let dx: CGFloat
            let dy: CGFloat
            switch event.keyCode {
            case RegionKeyCode.leftArrow: (dx, dy) = (-step, 0)
            case RegionKeyCode.rightArrow: (dx, dy) = (step, 0)
            case RegionKeyCode.upArrow: (dx, dy) = (0, step)
            case RegionKeyCode.downArrow: (dx, dy) = (0, -step)
            default: (dx, dy) = (0, 0)
            }
            currentRect = RegionAdjustment.nudged(rect: rect, dx: dx, dy: dy, bounds: bounds)
            layoutChrome()
            needsDisplay = true
            return true
        default:
            return false
        }
    }

    func handleKeyUp(_ event: NSEvent) -> Bool {
        guard event.keyCode == KeyCode.space else { return false }
        isSpacePressed = false
        if let window {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            updateCursor(at: point)
        }
        return true
    }

    private func commit() {
        guard let rect = currentRect,
            rect.width >= RegionMath.minimumSelectionSize,
            rect.height >= RegionMath.minimumSelectionSize
        else {
            return
        }
        onSelection?(rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.25).setFill()
        bounds.fill()

        guard let rect = currentRect else { return }

        // Punch the selection out of the dimmed layer, then outline it.
        NSColor.clear.setFill()
        rect.fill(using: .copy)

        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
        path.lineWidth = 2
        path.stroke()

        if phase == .adjusting {
            drawHandles(for: rect)
        }
        drawSizeReadout(for: rect)
    }

    /// 4 corner dots + 4 mid-edge dots so it is obvious any corner or edge can be resized.
    private func drawHandles(for rect: CGRect) {
        let size: CGFloat = 8
        let handlePoints = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.midY),
            CGPoint(x: rect.maxX, y: rect.midY),
            CGPoint(x: rect.midX, y: rect.minY),
            CGPoint(x: rect.midX, y: rect.maxY),
        ]

        for point in handlePoints {
            let dot = CGRect(
                x: point.x - size / 2,
                y: point.y - size / 2,
                width: size,
                height: size
            )
            NSColor.white.setFill()
            NSBezierPath(ovalIn: dot).fill()
            NSColor.controlAccentColor.setStroke()
            let outline = NSBezierPath(ovalIn: dot)
            outline.lineWidth = 1.5
            outline.stroke()
        }
    }

    /// Demo recordings are usually uploaded somewhere with a target size, so
    /// the exact dimensions matter while the area is being drawn.
    private func drawSizeReadout(for rect: CGRect) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let settings = AppSettings.shared
        let dimensions = RegionSelectionLabel.text(
            for: rect,
            backingScaleFactor: backingScaleFactor,
            maxHeight: settings.videoResolution.maxHeight,
            codec: settings.videoCodec
        )
        let ratioTag = selectedPreset.ratio != nil ? selectedPreset.title : RegionAspectConstraint.label
        let text = (isRatioLocked ? "\(dimensions)  \(ratioTag)" : dimensions) as NSString
        let textSize = text.size(withAttributes: attributes)
        let labelSize = CGSize(
            width: textSize.width + RegionSelectionLabel.padding.width * 2,
            height: textSize.height + RegionSelectionLabel.padding.height * 2
        )
        let origin = RegionSelectionLabel.origin(for: rect, labelSize: labelSize, in: bounds)
        let labelRect = CGRect(origin: origin, size: labelSize)

        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: labelRect, xRadius: 4, yRadius: 4).fill()

        text.draw(
            at: CGPoint(
                x: labelRect.minX + RegionSelectionLabel.padding.width,
                y: labelRect.minY + RegionSelectionLabel.padding.height
            ),
            withAttributes: attributes
        )
    }
}

/// Non-interactive border drawn around whatever is being captured — an area
/// or a window — while recording. Excluded from capture via sharingType, so it
/// never appears in the file.
@MainActor
final class CaptureBoundsIndicator {
    private var window: NSWindow?
    private var isPaused = false

    func show(globalQuartzFrame: CGRect) {
        guard let cocoaFrame = cocoaRect(fromQuartz: globalQuartzFrame) else {
            logger.error("Cannot show capture bounds: no screens for coordinate conversion")
            return
        }

        let window = NSWindow(
            contentRect: cocoaFrame,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.sharingType = .none
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let boundsView = CaptureBoundsView(frame: NSRect(origin: .zero, size: cocoaFrame.size))
        boundsView.isPaused = isPaused
        window.contentView = boundsView
        window.orderFrontRegardless()

        self.window = window
    }

    /// Switches between active recording (solid red) and paused (dashed orange).
    func setPaused(_ paused: Bool) {
        isPaused = paused
        (window?.contentView as? CaptureBoundsView)?.isPaused = paused
    }

    /// Follows the recorded window as it is moved or resized.
    func update(globalQuartzFrame: CGRect) {
        guard let window,
            let cocoaFrame = cocoaRect(fromQuartz: globalQuartzFrame),
            window.frame != cocoaFrame
        else {
            return
        }
        window.setFrame(cocoaFrame, display: true)
    }

    func hide() {
        isPaused = false
        window?.orderOut(nil)
        window = nil
    }
}

final class CaptureBoundsView: NSView {
    var isPaused = false {
        didSet {
            guard isPaused != oldValue else { return }
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        if isPaused {
            NSColor.systemOrange.withAlphaComponent(0.95).setStroke()
            path.lineWidth = 2.5
            let pattern: [CGFloat] = [8, 6]
            path.setLineDash(pattern, count: pattern.count, phase: 0)
        } else {
            NSColor.systemRed.withAlphaComponent(0.8).setStroke()
            path.lineWidth = 2
        }
        path.stroke()
    }
}
