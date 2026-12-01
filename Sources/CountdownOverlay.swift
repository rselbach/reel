import AppKit
import Carbon
import SwiftUI
import os.log

private let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel", category: "CountdownOverlay")

private let countdownEscapeSignature: OSType = 0x5245_4344  // "RECD"
private let countdownEscapeHotKeyID: UInt32 = 1

private let countdownEscapeEventHandler: EventHandlerUPP = { _, event, userData in
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
        hotKeyID.signature == countdownEscapeSignature,
        hotKeyID.id == countdownEscapeHotKeyID
    else {
        return OSStatus(eventNotHandledErr)
    }

    let monitor = Unmanaged<CountdownEscapeMonitor>.fromOpaque(userData).takeUnretainedValue()
    return MainActor.assumeIsolated {
        monitor.trigger()
        return noErr
    }
}

/// Temporary Esc listener active only while the countdown HUD is visible.
/// Uses a Carbon hot key so Esc works even while the target app keeps focus,
/// plus a local keyDown monitor as fallback. Always call `stop()` in `defer`.
@MainActor
final class CountdownEscapeMonitor {
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private var localMonitor: Any?
    private let onEscape: () -> Void
    private(set) var isActive = false

    init(onEscape: @escaping () -> Void) {
        self.onEscape = onEscape
    }

    isolated deinit {
        stop()
    }

    func start() {
        guard !isActive else { return }
        isActive = true

        var eventTypes = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
        ]
        var handlerRef: EventHandlerRef?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetEventDispatcherTarget(),
            countdownEscapeEventHandler,
            eventTypes.count,
            &eventTypes,
            selfPtr,
            &handlerRef
        )
        if installStatus == noErr {
            eventHandlerRef = handlerRef
            let hotKeyID = EventHotKeyID(
                signature: countdownEscapeSignature,
                id: countdownEscapeHotKeyID
            )
            var ref: EventHotKeyRef?
            let registerStatus = RegisterEventHotKey(
                UInt32(KeyCode.escape),
                0,
                hotKeyID,
                GetEventDispatcherTarget(),
                0,
                &ref
            )
            if registerStatus == noErr {
                hotKeyRef = ref
            } else {
                logger.warning("Could not register temporary Esc hotkey (status \(registerStatus))")
            }
        }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == KeyCode.escape {
                self?.trigger()
                return nil
            }
            return event
        }
    }

    func trigger() {
        guard isActive else { return }
        onEscape()
    }

    func stop() {
        isActive = false
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }
}

enum CountdownLayout {
    static let hudSize: CGFloat = 184

    static func sequence(duration: Int) -> [Int] {
        guard duration > 0 else { return [] }
        return Array((1...duration).reversed())
    }

    /// Small HUD centered over the area about to be recorded, clamped inside
    /// `screenFrame` when provided so windows near or past a display edge do
    /// not clip the HUD off-screen.
    static func hudFrame(referenceFrame: CGRect, screenFrame: CGRect? = nil) -> CGRect {
        var x = referenceFrame.midX - hudSize / 2
        var y = referenceFrame.midY - hudSize / 2
        if let screenFrame {
            let maxX = max(screenFrame.minX, screenFrame.maxX - hudSize)
            let maxY = max(screenFrame.minY, screenFrame.maxY - hudSize)
            x = min(max(x, screenFrame.minX), maxX)
            y = min(max(y, screenFrame.minY), maxY)
        }
        return CGRect(
            x: x,
            y: y,
            width: hudSize,
            height: hudSize
        )
    }

    /// Picks the screen frame containing `referenceFrame`'s center, falling
    /// back to the screen with the largest overlap and then the primary screen.
    static func containingScreenFrame(for referenceFrame: CGRect, screens: [CGRect]) -> CGRect? {
        let center = CGPoint(x: referenceFrame.midX, y: referenceFrame.midY)
        if let containing = screens.first(where: { $0.contains(center) }) {
            return containing
        }
        let bestOverlap =
            screens
            .map { screen -> (CGRect, CGFloat) in
                let overlap = screen.intersection(referenceFrame)
                let area = overlap.isNull ? 0 : overlap.width * overlap.height
                return (screen, area)
            }
            .max { $0.1 < $1.1 }
        if let bestOverlap, bestOverlap.1 > 0 {
            return bestOverlap.0
        }
        return screens.first
    }

    /// Legacy cancel hint kept for backwards compatibility with existing callers/tests.
    static func cancelHint(shortcut: String?) -> String {
        shortcut.map { "Click or press \($0) to cancel" } ?? "Click to cancel"
    }

    /// Keyboard hint shown beneath the explicit Cancel / Start Now buttons.
    static func actionHint(shortcut: String?) -> String {
        shortcut.map { "Esc or \($0) to cancel" } ?? "Esc to cancel"
    }

    /// How much of the ring is left this second: full when a number
    /// appears, empty as the next one is due.
    static func ringRemaining(secondsIntoTick: TimeInterval) -> Double {
        min(1, max(0, 1 - secondsIntoTick))
    }
}

/// What the countdown HUD shows. Updated by the countdown loop.
@MainActor
final class CountdownModel: ObservableObject {
    @Published var count: Int
    @Published var isCancelled = false
    @Published var tickStart = Date()
    let hint: String
    var onCancel: (() -> Void)?
    var onStartNow: (() -> Void)?

    init(
        count: Int,
        hint: String,
        onCancel: (() -> Void)? = nil,
        onStartNow: (() -> Void)? = nil
    ) {
        self.count = count
        self.hint = hint
        self.onCancel = onCancel
        self.onStartNow = onStartNow
    }
}

/// A system-style HUD: the number rolls down while a ring empties over each
/// second, with explicit Cancel and Start Now buttons so stray clicks never
/// accidentally abort a take.
struct CountdownHUDView: View {
    @ObservedObject var model: CountdownModel
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion

    private let ringWidth: CGFloat = 5

    private var shouldReduceMotion: Bool {
        accessibilityReduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.18), lineWidth: ringWidth)
                if shouldReduceMotion {
                    Circle()
                        .trim(from: 0, to: model.isCancelled ? 0 : 1)
                        .stroke(.white.opacity(0.85), style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                } else {
                    TimelineView(.animation(paused: model.isCancelled)) { context in
                        Circle()
                            .trim(
                                from: 0,
                                to: model.isCancelled
                                    ? 0
                                    : CountdownLayout.ringRemaining(
                                        secondsIntoTick: context.date.timeIntervalSince(model.tickStart)
                                    )
                            )
                            .stroke(.white, style: StrokeStyle(lineWidth: ringWidth, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }
                if model.isCancelled {
                    Image(systemName: "xmark")
                        .font(.system(size: 36, weight: .semibold))
                        .accessibilityLabel("Countdown cancelled")
                } else if shouldReduceMotion {
                    Text("\(model.count)")
                        .font(.system(size: 46, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                } else {
                    Text("\(model.count)")
                        .font(.system(size: 46, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                }
            }
            .frame(width: 84, height: 84)

            if !model.isCancelled {
                HStack(spacing: 6) {
                    Button("Cancel") {
                        model.onCancel?()
                    }
                    .buttonStyle(CountdownHUDButtonStyle(isProminent: false))

                    Button("Start Now") {
                        model.onStartNow?()
                    }
                    .buttonStyle(CountdownHUDButtonStyle(isProminent: true))
                }
            }

            Text(model.hint)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.68))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: CountdownLayout.hudSize, height: CountdownLayout.hudSize)
    }
}

private struct CountdownHUDButtonStyle: ButtonStyle {
    let isProminent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isProminent ? Color.black : Color.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(
                        isProminent
                            ? Color.white.opacity(configuration.isPressed ? 0.78 : 0.94)
                            : Color.white.opacity(configuration.isPressed ? 0.28 : 0.18)
                    )
            )
    }
}

@MainActor
class CountdownOverlay {
    private var window: CountdownWindow?
    private var cancelled = false
    private var startedNow = false
    private var isShowing = false
    private var sleepTask: Task<Void, Never>?
    private let tickDuration: Duration
    private let cancelDisplayDuration: Duration
    private let makeEscapeMonitor: (@escaping () -> Void) -> (() -> Void)

    init(
        tickDuration: Duration = .seconds(1),
        cancelDisplayDuration: Duration = .milliseconds(500),
        escapeMonitorInstaller: ((@escaping () -> Void) -> (() -> Void))? = nil
    ) {
        self.tickDuration = tickDuration
        self.cancelDisplayDuration = cancelDisplayDuration
        self.makeEscapeMonitor =
            escapeMonitorInstaller ?? { onEscape in
                let monitor = CountdownEscapeMonitor(onEscape: onEscape)
                monitor.start()
                return { monitor.stop() }
            }
    }

    /// Cancels a countdown in progress (e.g. Esc, Cancel button, or toggle hotkey).
    func cancel() {
        cancelled = true
        sleepTask?.cancel()
    }

    /// Ends the countdown early and starts recording immediately.
    func startNow() {
        guard !cancelled else { return }
        startedNow = true
        sleepTask?.cancel()
    }

    /// Shows the countdown and returns true when recording should start.
    /// A duration of 0 means the countdown is disabled and recording starts
    /// immediately. Cancellable via the Cancel button, Esc, or calling cancel().
    func show(
        targetFrame: CGRect? = nil,
        duration: Int,
        onStartNow: (() -> Void)? = nil
    ) async -> Bool {
        guard duration > 0 else { return true }
        guard !isShowing else {
            logger.warning("Countdown is already showing; ignoring overlapping call")
            return false
        }
        isShowing = true
        defer { isShowing = false }
        cancelled = false
        startedNow = false

        let referenceFrame: NSRect
        let screenFrame: NSRect?
        if let targetFrame {
            guard let converted = cocoaRect(fromQuartz: targetFrame) else {
                logger.error("Cannot show countdown: no screens available for coordinate conversion")
                return false
            }
            referenceFrame = converted
            screenFrame = CountdownLayout.containingScreenFrame(
                for: converted,
                screens: NSScreen.screens.map(\.frame)
            )
        } else if let screen = NSScreen.main {
            referenceFrame = screen.frame
            screenFrame = screen.frame
        } else {
            logger.error("Cannot show countdown: no target frame and no main screen available")
            return false
        }

        let hudFrame = CountdownLayout.hudFrame(
            referenceFrame: referenceFrame,
            screenFrame: screenFrame
        )

        let window = CountdownWindow(
            contentRect: hudFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        // Reel is an accessory app and is rarely the active one; without this
        // the panel would vanish the moment focus returns to the demo target.
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let model = CountdownModel(
            count: duration,
            hint: CountdownLayout.actionHint(shortcut: AppSettings.shared.recordingHotkey?.displayString),
            onCancel: { [weak self] in
                self?.cancel()
            },
            onStartNow: { [weak self] in
                onStartNow?()
                self?.startNow()
            }
        )
        let content = CountdownContentView(frame: NSRect(origin: .zero, size: hudFrame.size))

        // The blur system HUDs use, rather than a flat black box, darkened
        // so white text stays legible over a white document.
        let background = NSVisualEffectView(frame: content.bounds)
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.appearance = NSAppearance(named: .darkAqua)
        background.wantsLayer = true
        background.layer?.cornerRadius = 36
        background.layer?.masksToBounds = true
        background.autoresizingMask = [.width, .height]
        content.addSubview(background)

        let tint = NSView(frame: content.bounds)
        tint.wantsLayer = true
        tint.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        tint.layer?.cornerRadius = 36
        tint.autoresizingMask = [.width, .height]
        content.addSubview(tint)

        let hud = NSHostingView(rootView: CountdownHUDView(model: model))
        hud.frame = content.bounds
        hud.autoresizingMask = [.width, .height]
        content.addSubview(hud)
        window.contentView = content

        // Deliberately not makeKeyAndOrderFront/activate: the whole point of
        // the countdown is to give the user time to leave the app they are
        // about to demo in front. Taking key or activating Reel here means
        // recording starts with the wrong window focused.
        window.orderFrontRegardless()

        self.window = window

        let removeEscapeMonitor = makeEscapeMonitor { [weak self] in
            self?.cancel()
        }

        defer {
            removeEscapeMonitor()
            window.orderOut(nil)
            window.close()
            self.window = nil
        }

        let clock = ContinuousClock()
        var nextDeadline = clock.now
        var interrupted = false

        for count in CountdownLayout.sequence(duration: duration) {
            if cancelled || startedNow || Task.isCancelled {
                interrupted = !cancelled && !startedNow
                break
            }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                model.count = count
            } else {
                withAnimation(.snappy) {
                    model.count = count
                }
            }
            model.tickStart = Date()
            nextDeadline = nextDeadline.advanced(by: tickDuration)

            let completedTick = await waitUntil(deadline: nextDeadline, clock: clock)
            if !completedTick {
                interrupted = !cancelled && !startedNow
                break
            }
        }

        if cancelled {
            model.isCancelled = true
            let displayDuration = cancelDisplayDuration
            await Task<Void, Never> {
                _ = try? await clock.sleep(for: displayDuration)
            }.value
        }

        return (startedNow || (!cancelled && !interrupted)) && !cancelled
    }

    private func waitUntil(
        deadline: ContinuousClock.Instant,
        clock: ContinuousClock
    ) async -> Bool {
        guard !cancelled, !startedNow, !Task.isCancelled else { return false }

        let task = Task<Void, Never> { @MainActor in
            _ = try? await clock.sleep(until: deadline)
        }
        sleepTask = task
        defer {
            if sleepTask == task {
                sleepTask = nil
            }
            task.cancel()
        }

        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        return !cancelled && !startedNow && !Task.isCancelled
    }
}

/// Non-activating panel: it floats above everything without making Reel the
/// active app, so the window the user is about to record keeps its focus.
class CountdownWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Accepts the first mouse click so the explicit Cancel and Start Now buttons
/// inside the non-activating panel respond immediately, without cancelling on
/// stray clicks elsewhere in the HUD.
final class CountdownContentView: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
