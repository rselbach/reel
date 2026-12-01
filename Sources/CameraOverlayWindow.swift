import AVFoundation
import SwiftUI

enum CameraOverlayResizeLogic {
    /// Session-only size limits as a fraction of the recording width; the
    /// persisted Small/Medium/Large presets (0.15–0.25) sit inside this range.
    static let minFraction: CGFloat = 0.08
    static let maxFraction: CGFloat = 0.5
    /// Size of the square corner regions that start a resize instead of a move.
    static let cornerHitSize: CGFloat = 18

    enum Corner: CaseIterable {
        case bottomLeft
        case bottomRight
        case topLeft
        case topRight
    }

    /// Size presets cycled by the hover quick-action button.
    static let sizeSteps: [CGFloat] = [0.15, 0.20, 0.25]

    static func nextSizeFraction(after current: CGFloat) -> CGFloat {
        for step in sizeSteps where step > current + 0.01 {
            return step
        }
        return sizeSteps.first ?? 0.15
    }

    /// Center of a resize handle in view coordinates (origin bottom-left).
    /// For circles, handles sit on the perimeter at 45° diagonals (`r * cos(π/4)`)
    /// so they never float in empty space outside the bubble.
    static func handleCenter(
        for corner: Corner,
        in bounds: CGRect,
        shape: AppSettings.CameraOverlayShape
    ) -> CGPoint {
        switch shape {
        case .circle:
            let radius = min(bounds.width, bounds.height) / 2
            let offset = radius * cos(.pi / 4)
            switch corner {
            case .bottomLeft:
                return CGPoint(x: bounds.midX - offset, y: bounds.midY - offset)
            case .bottomRight:
                return CGPoint(x: bounds.midX + offset, y: bounds.midY - offset)
            case .topLeft:
                return CGPoint(x: bounds.midX - offset, y: bounds.midY + offset)
            case .topRight:
                return CGPoint(x: bounds.midX + offset, y: bounds.midY + offset)
            }
        case .roundedSquare:
            let inset = min(7.5, bounds.width / 4, bounds.height / 4)
            switch corner {
            case .bottomLeft:
                return CGPoint(x: bounds.minX + inset, y: bounds.minY + inset)
            case .bottomRight:
                return CGPoint(x: bounds.maxX - inset, y: bounds.minY + inset)
            case .topLeft:
                return CGPoint(x: bounds.minX + inset, y: bounds.maxY - inset)
            case .topRight:
                return CGPoint(x: bounds.maxX - inset, y: bounds.maxY - inset)
            }
        }
    }

    /// Which resize corner (if any) a point in view coordinates (origin
    /// bottom-left) falls in. Returns nil in the middle and along edges, and
    /// when the bounds are so small the corner regions would overlap.
    static func corner(
        at point: CGPoint,
        in bounds: CGRect,
        shape: AppSettings.CameraOverlayShape = .roundedSquare,
        hitSize: CGFloat = cornerHitSize
    ) -> Corner? {
        switch shape {
        case .circle:
            let radius = min(bounds.width, bounds.height) / 2
            let diagonalOffset = radius * cos(.pi / 4)
            // When the circle is too small, adjacent diagonal hit boxes overlap.
            guard diagonalOffset * 2 > hitSize else { return nil }
            let halfHit = hitSize / 2
            for candidate in Corner.allCases {
                let center = handleCenter(for: candidate, in: bounds, shape: .circle)
                if abs(point.x - center.x) <= halfHit, abs(point.y - center.y) <= halfHit {
                    return candidate
                }
            }
            return nil
        case .roundedSquare:
            let nearLeft = point.x <= bounds.minX + hitSize
            let nearRight = point.x >= bounds.maxX - hitSize
            let nearBottom = point.y <= bounds.minY + hitSize
            let nearTop = point.y >= bounds.maxY - hitSize

            switch (nearLeft, nearRight, nearBottom, nearTop) {
            case (true, false, true, false): return .bottomLeft
            case (false, true, true, false): return .bottomRight
            case (true, false, false, true): return .topLeft
            case (false, true, false, true): return .topRight
            default: return nil
            }
        }
    }

    /// Effective min/max overlay side lengths for a given drag area. Clamping
    /// `minSide` to `maxSide` prevents wide, short bounds from inverting the
    /// range and locking corner resizing.
    static func sideBounds(for dragBounds: CGRect) -> (minSide: CGFloat, maxSide: CGFloat) {
        let maxSide = CameraOverlayLayout.overlaySize(
            sizeFraction: maxFraction,
            bounds: dragBounds
        )
        let minSide = min(dragBounds.width * minFraction, maxSide)
        return (minSide: minSide, maxSide: maxSide)
    }

    /// New square frame for a corner drag: the dominant axis of the drag
    /// drives the size, and the corner opposite the dragged one stays fixed.
    static func resizedFrame(
        corner: Corner,
        initialFrame: CGRect,
        deltaX: CGFloat,
        deltaY: CGFloat,
        minSide: CGFloat,
        maxSide: CGFloat
    ) -> CGRect {
        let outwardDx: CGFloat
        let outwardDy: CGFloat
        switch corner {
        case .topRight:
            outwardDx = deltaX
            outwardDy = deltaY
        case .topLeft:
            outwardDx = -deltaX
            outwardDy = deltaY
        case .bottomRight:
            outwardDx = deltaX
            outwardDy = -deltaY
        case .bottomLeft:
            outwardDx = -deltaX
            outwardDy = -deltaY
        }

        let effectiveMin = min(minSide, maxSide)
        let initialSide = initialFrame.width
        let candidate =
            abs(outwardDx) >= abs(outwardDy)
            ? initialSide + outwardDx
            : initialSide + outwardDy
        let side = min(max(candidate, effectiveMin), maxSide)

        switch corner {
        case .topRight:
            return CGRect(x: initialFrame.minX, y: initialFrame.minY, width: side, height: side)
        case .topLeft:
            return CGRect(x: initialFrame.maxX - side, y: initialFrame.minY, width: side, height: side)
        case .bottomRight:
            return CGRect(x: initialFrame.minX, y: initialFrame.maxY - side, width: side, height: side)
        case .bottomLeft:
            return CGRect(x: initialFrame.maxX - side, y: initialFrame.maxY - side, width: side, height: side)
        }
    }
}

enum CameraOverlayLayout {
    /// Corner radius of the rounded square, as a fraction of its side, so
    /// the preview and the recording round it the same at any size.
    static let cornerRadiusFraction: CGFloat = 0.16

    static func cornerRadius(side: CGFloat, shape: AppSettings.CameraOverlayShape) -> CGFloat {
        switch shape {
        case .circle:
            return side / 2
        case .roundedSquare:
            return (side * cornerRadiusFraction).rounded()
        }
    }

    static func overlaySize(sizeFraction: CGFloat, bounds: CGRect) -> CGFloat {
        guard bounds.width > 0, bounds.height > 0 else { return 0 }
        return min(bounds.width * sizeFraction, bounds.width, bounds.height)
    }

    static func originFromNormalized(
        x: CGFloat,
        y: CGFloat,
        overlaySize: CGFloat,
        bounds: CGRect
    ) -> CGPoint {
        let availableWidth = bounds.width - overlaySize
        let availableHeight = bounds.height - overlaySize

        return CGPoint(
            x: bounds.minX + (x * availableWidth),
            y: bounds.minY + (y * availableHeight)
        )
    }

    static func normalizedPosition(
        origin: CGPoint,
        overlaySize: CGFloat,
        bounds: CGRect
    ) -> (x: CGFloat, y: CGFloat)? {
        let availableWidth = bounds.width - overlaySize
        let availableHeight = bounds.height - overlaySize

        guard availableWidth > 0, availableHeight > 0 else { return nil }

        return (
            x: (origin.x - bounds.minX) / availableWidth,
            y: (origin.y - bounds.minY) / availableHeight
        )
    }

    /// Computes a stable overlay origin when the recorded bounds move or resize.
    /// Preserves the normalized anchor (e.g. bottom-right stays bottom-right
    /// when a recorded window widens), falling back to a simple origin shift
    /// when the old bounds left no movement room.
    static func repositionedOrigin(
        currentOrigin: CGPoint,
        overlaySize: CGFloat,
        oldBounds: CGRect,
        newBounds: CGRect,
        newOverlaySize: CGFloat
    ) -> CGPoint {
        if let normalized = normalizedPosition(
            origin: currentOrigin,
            overlaySize: overlaySize,
            bounds: oldBounds
        ) {
            let clampedX = min(max(normalized.x, 0), 1)
            let clampedY = min(max(normalized.y, 0), 1)
            let projected = originFromNormalized(
                x: clampedX,
                y: clampedY,
                overlaySize: newOverlaySize,
                bounds: newBounds
            )
            return CGPoint(
                x: max(newBounds.minX, min(projected.x, newBounds.maxX - newOverlaySize)),
                y: max(newBounds.minY, min(projected.y, newBounds.maxY - newOverlaySize))
            )
        }

        let deltaX = newBounds.minX - oldBounds.minX
        let deltaY = newBounds.minY - oldBounds.minY
        return CGPoint(
            x: max(newBounds.minX, min(currentOrigin.x + deltaX, newBounds.maxX - newOverlaySize)),
            y: max(newBounds.minY, min(currentOrigin.y + deltaY, newBounds.maxY - newOverlaySize))
        )
    }
}

/// Floating window sized exactly to the camera preview.
/// The window itself is dragged rather than using SwiftUI gestures.
final class CameraOverlayWindow: NSWindow {
    private var initialMouseLocation: NSPoint = .zero
    private var initialWindowOrigin: NSPoint = .zero
    private var initialWindowFrame: NSRect = .zero
    private var resizingCorner: CameraOverlayResizeLogic.Corner?
    private var didResizeDrag = false
    private var didMoveDrag = false
    var dragBounds: CGRect = .zero
    var overlaySize: CGFloat = 0
    var shape: AppSettings.CameraOverlayShape = .roundedSquare
    var onPositionChanged: ((CGFloat, CGFloat) -> Void)?
    /// Fired once when a move drag ends, with normalized (0...1, 0...1) coordinates
    /// for persisting the user's dragged position.
    var onPositionChangeEnded: ((CGPoint) -> Void)?
    var onSizeChanged: ((CGFloat) -> Void)?
    /// Fired once when a corner-drag resize ends, for persisting the size.
    var onSizeChangeEnded: ((CGFloat) -> Void)?

    init(
        contentRect: NSRect,
        dragBounds: CGRect,
        overlaySize: CGFloat,
        shape: AppSettings.CameraOverlayShape = .roundedSquare
    ) {
        self.dragBounds = dragBounds
        self.overlaySize = overlaySize
        self.shape = shape

        super.init(
            contentRect: contentRect,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )

        level = .floating
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = false
        sharingType = .none  // Critical: excludes from screen capture
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hasShadow = true
        isReleasedWhenClosed = false
        // Dragging is handled by mouseDown/mouseDragged below, which clamp to
        // dragBounds. Enabling isMovableByWindowBackground would let AppKit
        // also move the window without clamping, fighting the manual override.
        isMovableByWindowBackground = false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func mouseDown(with event: NSEvent) {
        initialMouseLocation = NSEvent.mouseLocation
        initialWindowOrigin = frame.origin
        initialWindowFrame = frame
        didResizeDrag = false
        didMoveDrag = false
        // A press near a handle starts a resize; anywhere else moves.
        resizingCorner = CameraOverlayResizeLogic.corner(
            at: event.locationInWindow,
            in: CGRect(origin: .zero, size: frame.size),
            shape: shape
        )
    }

    override func mouseUp(with event: NSEvent) {
        if resizingCorner != nil, didResizeDrag, dragBounds.width > 0 {
            onSizeChangeEnded?(overlaySize / dragBounds.width)
        } else if resizingCorner == nil, didMoveDrag {
            notifyPositionChangeEnded()
        }
        resizingCorner = nil
        didResizeDrag = false
        didMoveDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        let currentMouse = NSEvent.mouseLocation
        let deltaX = currentMouse.x - initialMouseLocation.x
        let deltaY = currentMouse.y - initialMouseLocation.y

        if let corner = resizingCorner {
            resizeDrag(corner: corner, deltaX: deltaX, deltaY: deltaY)
            return
        }

        if deltaX != 0 || deltaY != 0 {
            didMoveDrag = true
        }

        var newOrigin = NSPoint(
            x: initialWindowOrigin.x + deltaX,
            y: initialWindowOrigin.y + deltaY
        )

        // Clamp to drag bounds
        newOrigin.x = max(dragBounds.minX, min(newOrigin.x, dragBounds.maxX - overlaySize))
        newOrigin.y = max(dragBounds.minY, min(newOrigin.y, dragBounds.maxY - overlaySize))

        setFrameOrigin(newOrigin)
        notifyPositionChanged()
    }

    /// Updates the overlay to a target size fraction (e.g. from the hover quick-action)
    /// while preserving its normalized anchor within `dragBounds`.
    func applySizeFraction(_ fraction: CGFloat) {
        let limits = CameraOverlayResizeLogic.sideBounds(for: dragBounds)
        let targetSide = CameraOverlayLayout.overlaySize(sizeFraction: fraction, bounds: dragBounds)
        let newSide = min(max(targetSide, limits.minSide), limits.maxSide)
        guard newSide > 0 else { return }

        let newOrigin = CameraOverlayLayout.repositionedOrigin(
            currentOrigin: frame.origin,
            overlaySize: overlaySize,
            oldBounds: dragBounds,
            newBounds: dragBounds,
            newOverlaySize: newSide
        )
        overlaySize = newSide
        setFrame(
            CGRect(origin: newOrigin, size: CGSize(width: newSide, height: newSide)),
            display: true
        )
        notifySizeChanged()
        if dragBounds.width > 0 {
            onSizeChangeEnded?(overlaySize / dragBounds.width)
        }
        notifyPositionChanged()
    }

    private func resizeDrag(corner: CameraOverlayResizeLogic.Corner, deltaX: CGFloat, deltaY: CGFloat) {
        if deltaX != 0 || deltaY != 0 {
            didResizeDrag = true
        }
        let limits = CameraOverlayResizeLogic.sideBounds(for: dragBounds)

        var newFrame = CameraOverlayResizeLogic.resizedFrame(
            corner: corner,
            initialFrame: initialWindowFrame,
            deltaX: deltaX,
            deltaY: deltaY,
            minSide: limits.minSide,
            maxSide: limits.maxSide
        )
        newFrame.origin.x = max(dragBounds.minX, min(newFrame.origin.x, dragBounds.maxX - newFrame.width))
        newFrame.origin.y = max(dragBounds.minY, min(newFrame.origin.y, dragBounds.maxY - newFrame.height))

        overlaySize = newFrame.width
        setFrame(newFrame, display: true)
        notifySizeChanged()
        notifyPositionChanged()
    }

    func notifyPositionChanged() {
        guard
            let position = CameraOverlayLayout.normalizedPosition(
                origin: frame.origin,
                overlaySize: overlaySize,
                bounds: dragBounds
            )
        else { return }

        onPositionChanged?(position.x, position.y)
    }

    func notifyPositionChangeEnded() {
        guard
            let position = CameraOverlayLayout.normalizedPosition(
                origin: frame.origin,
                overlaySize: overlaySize,
                bounds: dragBounds
            )
        else { return }

        onPositionChangeEnded?(CGPoint(x: position.x, y: position.y))
    }

    func notifySizeChanged() {
        guard dragBounds.width > 0 else { return }
        onSizeChanged?(overlaySize / dragBounds.width)
    }

    func clampToDragBounds() {
        var newOrigin = frame.origin
        newOrigin.x = max(dragBounds.minX, min(newOrigin.x, dragBounds.maxX - overlaySize))
        newOrigin.y = max(dragBounds.minY, min(newOrigin.y, dragBounds.maxY - overlaySize))
        if newOrigin != frame.origin {
            setFrameOrigin(newOrigin)
        }
    }

    func fitSizeToDragBounds() {
        let maxSide = CameraOverlayLayout.overlaySize(
            sizeFraction: CameraOverlayResizeLogic.maxFraction,
            bounds: dragBounds
        )
        guard maxSide > 0, overlaySize > maxSide else { return }

        overlaySize = maxSide
        setFrame(
            CGRect(origin: frame.origin, size: CGSize(width: maxSide, height: maxSide)),
            display: true
        )
    }
}

/// Manages pushed diagonal resize cursors so leaving the overlay or closing it
/// restores the prior cursor without clobbering other apps' cursors.
@MainActor
final class ResizeCursorManager {
    private var activePosition: NSCursor.FrameResizePosition?

    func update(position: NSCursor.FrameResizePosition?) {
        guard position != activePosition else { return }
        if activePosition != nil {
            NSCursor.pop()
        }
        if let position {
            NSCursor.frameResize(position: position, directions: .all).push()
        }
        activePosition = position
    }

    func reset() {
        update(position: nil)
    }
}

/// Observable state driving the camera overlay's live shape and pause badge.
@MainActor
final class CameraOverlayState: ObservableObject {
    @Published var shape: AppSettings.CameraOverlayShape
    @Published var isPaused: Bool

    init(shape: AppSettings.CameraOverlayShape, isPaused: Bool = false) {
        self.shape = shape
        self.isPaused = isPaused
    }
}

/// Camera preview content (moving and resizing are handled by the window).
/// Fills the window, so it tracks live resizes. The hover chrome never
/// appears in recordings: the whole window is excluded from capture.
struct CameraOverlayContent: View {
    let sessionHolder: SessionHolder
    @ObservedObject var state: CameraOverlayState
    let cursorManager: ResizeCursorManager
    var onToggleShape: (() -> Void)? = nil
    var onStepSize: (() -> Void)? = nil
    var onHide: (() -> Void)? = nil
    @State private var isHovering = false

    init(
        sessionHolder: SessionHolder,
        shape: AppSettings.CameraOverlayShape,
        cursorManager: ResizeCursorManager = ResizeCursorManager()
    ) {
        self.sessionHolder = sessionHolder
        self.state = CameraOverlayState(shape: shape)
        self.cursorManager = cursorManager
    }

    init(
        sessionHolder: SessionHolder,
        state: CameraOverlayState,
        cursorManager: ResizeCursorManager = ResizeCursorManager(),
        onToggleShape: (() -> Void)? = nil,
        onStepSize: (() -> Void)? = nil,
        onHide: (() -> Void)? = nil
    ) {
        self.sessionHolder = sessionHolder
        self.state = state
        self.cursorManager = cursorManager
        self.onToggleShape = onToggleShape
        self.onStepSize = onStepSize
        self.onHide = onHide
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                CameraPreviewView(sessionHolder: sessionHolder, shape: state.shape)

                if state.isPaused {
                    pausedBadge
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .padding(.top, max(8, geometry.size.height * 0.08))
                        .allowsHitTesting(false)
                }

                if isHovering {
                    ResizeChrome(shape: state.shape)

                    if geometry.size.width >= 100 {
                        quickActionBar
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .padding(.bottom, max(8, geometry.size.height * 0.08))
                    }
                }
            }
            .onHover { hovering in
                isHovering = hovering
            }
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let point):
                    updateCursor(at: point, size: geometry.size)
                case .ended:
                    cursorManager.reset()
                }
            }
            .onDisappear {
                cursorManager.reset()
            }
        }
        // No SwiftUI shadow: it filled the window's corners around the
        // bubble, and the window's own shadow already follows the shape.
    }

    private var pausedBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "pause.fill")
                .font(.system(size: 9, weight: .bold))
            Text("PAUSED")
                .font(.system(size: 9, weight: .bold, design: .rounded))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.orange.opacity(0.92)))
        .shadow(color: .black.opacity(0.35), radius: 2)
        .accessibilityLabel("Recording paused")
    }

    private var quickActionBar: some View {
        HStack(spacing: 4) {
            if let onToggleShape {
                quickActionButton(
                    systemName: state.shape == .circle ? "square" : "circle",
                    help: state.shape == .circle ? "Switch to rounded square" : "Switch to circle",
                    action: onToggleShape
                )
            }
            if let onStepSize {
                quickActionButton(
                    systemName: "arrow.up.left.and.arrow.down.right",
                    help: "Cycle camera size",
                    action: onStepSize
                )
            }
            if let onHide {
                quickActionButton(
                    systemName: "eye.slash",
                    help: "Hide camera overlay",
                    action: onHide
                )
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.black.opacity(0.65)))
        .shadow(color: .black.opacity(0.3), radius: 2)
    }

    private func quickActionButton(
        systemName: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    /// Shows a diagonal resize cursor over the handle hit regions.
    /// SwiftUI local coordinates have a top-left origin, unlike the window's
    /// bottom-left hit test, so the Y coordinate is flipped before hit testing.
    private func updateCursor(at point: CGPoint, size: CGSize) {
        let flippedPoint = CGPoint(x: point.x, y: size.height - point.y)
        let corner = CameraOverlayResizeLogic.corner(
            at: flippedPoint,
            in: CGRect(origin: .zero, size: size),
            shape: state.shape
        )

        let position: NSCursor.FrameResizePosition?
        switch corner {
        case .topLeft: position = .topLeft
        case .topRight: position = .topRight
        case .bottomLeft: position = .bottomLeft
        case .bottomRight: position = .bottomRight
        case .none: position = nil
        }

        cursorManager.update(position: position)
    }
}

/// Hover-only outline and resize dots advertising that the overlay can be
/// moved and corner-resized. In circle mode, dots sit on the circle perimeter
/// at 45° diagonals so they never float in empty space outside the bubble.
private struct ResizeChrome: View {
    let shape: AppSettings.CameraOverlayShape

    var body: some View {
        GeometryReader { geometry in
            let bounds = CGRect(origin: .zero, size: geometry.size)
            ZStack {
                outline
                ForEach(CameraOverlayResizeLogic.Corner.allCases, id: \.self) { corner in
                    let cocoaCenter = CameraOverlayResizeLogic.handleCenter(
                        for: corner,
                        in: bounds,
                        shape: shape
                    )
                    cornerDot
                        .position(x: cocoaCenter.x, y: geometry.size.height - cocoaCenter.y)
                }
            }
        }
        .allowsHitTesting(false)
    }

    private var outline: some View {
        CameraOverlayClipShape(shape: shape)
            .stroke(Color.white.opacity(0.65), lineWidth: 1.5)
    }

    private var cornerDot: some View {
        Circle()
            .fill(Color.white)
            .frame(width: 8, height: 8)
            .overlay(Circle().stroke(Color.black.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.4), radius: 1)
    }
}

/// Controller that manages the camera overlay window lifecycle.
@MainActor
final class CameraOverlayController {
    private var window: CameraOverlayWindow?
    private var sessionHolder: SessionHolder?
    private var state: CameraOverlayState?
    private let cursorManager = ResizeCursorManager()

    /// Shows the camera overlay window.
    func show(
        session: AVCaptureSession,
        bounds: CGRect,
        initialPosition: AppSettings.CameraOverlayPosition,
        sizeFraction: CGFloat,
        shape: AppSettings.CameraOverlayShape,
        onPositionChanged: @escaping (CGFloat, CGFloat) -> Void,
        onSizeChanged: @escaping (CGFloat) -> Void,
        onSizeChangeEnded: @escaping (CGFloat) -> Void,
        initialNormalizedPosition: CGPoint? = nil,
        onPositionChangeEnded: ((CGPoint) -> Void)? = nil,
        onShapeChanged: ((AppSettings.CameraOverlayShape) -> Void)? = nil,
        onHideRequested: (() -> Void)? = nil
    ) {
        if window != nil || sessionHolder != nil {
            hide()
        }

        let overlaySize = CameraOverlayLayout.overlaySize(
            sizeFraction: sizeFraction,
            bounds: bounds
        )

        // Convert normalized position to screen coordinates
        let coords: (x: CGFloat, y: CGFloat)
        if let initialNormalizedPosition {
            coords = (
                x: min(max(initialNormalizedPosition.x, 0), 1),
                y: min(max(initialNormalizedPosition.y, 0), 1)
            )
        } else {
            coords = initialPosition.normalizedCoordinates
        }
        let windowOrigin = CameraOverlayLayout.originFromNormalized(
            x: coords.x,
            y: coords.y,
            overlaySize: overlaySize,
            bounds: bounds
        )

        let windowFrame = CGRect(origin: windowOrigin, size: CGSize(width: overlaySize, height: overlaySize))
        let window = CameraOverlayWindow(
            contentRect: windowFrame,
            dragBounds: bounds,
            overlaySize: overlaySize,
            shape: shape
        )
        window.onPositionChanged = onPositionChanged
        window.onPositionChangeEnded = onPositionChangeEnded
        window.onSizeChanged = onSizeChanged
        window.onSizeChangeEnded = onSizeChangeEnded

        let holder = SessionHolder(session: session)
        self.sessionHolder = holder

        let overlayState = CameraOverlayState(shape: shape)
        self.state = overlayState

        let content = CameraOverlayContent(
            sessionHolder: holder,
            state: overlayState,
            cursorManager: cursorManager,
            onToggleShape: { [weak self] in
                guard let self, let currentState = self.state else { return }
                let next: AppSettings.CameraOverlayShape =
                    currentState.shape == .circle ? .roundedSquare : .circle
                self.updateShape(next)
                onShapeChanged?(next)
            },
            onStepSize: { [weak self] in
                guard let self, let window = self.window, window.dragBounds.width > 0 else { return }
                let currentFraction = window.overlaySize / window.dragBounds.width
                let nextFraction = CameraOverlayResizeLogic.nextSizeFraction(after: currentFraction)
                window.applySizeFraction(nextFraction)
            },
            onHide: { [weak self] in
                if let onHideRequested {
                    onHideRequested()
                } else {
                    self?.hide()
                }
            }
        )
        window.contentView = NSHostingView(rootView: content)
        window.orderFrontRegardless()

        self.window = window
    }

    func setPaused(_ paused: Bool) {
        state?.isPaused = paused
    }

    func updateShape(_ shape: AppSettings.CameraOverlayShape) {
        state?.shape = shape
        window?.shape = shape
    }

    func hide() {
        cursorManager.reset()
        sessionHolder?.invalidate()
        sessionHolder = nil
        state = nil

        window?.contentView = nil
        window?.close()
        window = nil
    }

    /// Updates the drag bounds after the recorded window moved or resized,
    /// preserving the overlay's normalized corner/position relative to the
    /// recorded content, then republishing normalized position and size.
    func updateBounds(_ newBounds: CGRect) {
        guard let window, window.dragBounds != newBounds else { return }

        let oldBounds = window.dragBounds
        let oldOrigin = window.frame.origin
        let oldOverlaySize = window.overlaySize

        window.dragBounds = newBounds
        window.fitSizeToDragBounds()

        let newOrigin = CameraOverlayLayout.repositionedOrigin(
            currentOrigin: oldOrigin,
            overlaySize: oldOverlaySize,
            oldBounds: oldBounds,
            newBounds: newBounds,
            newOverlaySize: window.overlaySize
        )
        window.setFrameOrigin(newOrigin)
        window.clampToDragBounds()
        window.notifyPositionChanged()
        // A recorded-window resize changes the bounds size, which changes the
        // overlay's fraction of the recording; keep the compositor in sync.
        window.notifySizeChanged()
    }
}
