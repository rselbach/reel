import AppKit
import Carbon
import Combine
import os.log

private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rselbach.reel", category: "HotkeyManager")

enum CarbonModifierTranslation {
    /// Converts the NSEvent/CGEvent device-independent modifier mask stored in
    /// HotkeyCombo into the Carbon modifier mask RegisterEventHotKey expects.
    static func carbonModifiers(fromEventModifiers modifiers: UInt32) -> UInt32 {
        var carbon: UInt32 = 0
        if modifiers & 0x40000 != 0 { carbon |= UInt32(controlKey) }
        if modifiers & 0x80000 != 0 { carbon |= UInt32(optionKey) }
        if modifiers & 0x20000 != 0 { carbon |= UInt32(shiftKey) }
        if modifiers & 0x100000 != 0 { carbon |= UInt32(cmdKey) }
        return carbon
    }
}

/// A globally registered shortcut. Carbon identifies hot keys by a numeric id
/// within a signature, so the raw values double as those ids and must stay
/// stable and distinct.
enum HotkeyAction: UInt32, CaseIterable {
    case toggleRecording = 1
    case discardRecording = 2
    case pauseRecording = 3
    case openRecordingPicker = 4

    var displayName: String {
        switch self {
        case .toggleRecording: return "Toggle recording"
        case .discardRecording: return "Discard recording"
        case .pauseRecording: return "Pause and resume"
        case .openRecordingPicker: return "Open recording picker"
        }
    }

    var defaultCombo: AppSettings.HotkeyCombo? {
        switch self {
        case .toggleRecording: return .default
        case .discardRecording: return .discardDefault
        case .pauseRecording: return .pauseDefault
        case .openRecordingPicker: return nil
        }
    }
}

/// Carbon event handler; must be a C function, so it trampolines back into
/// the manager. Hot key events arrive on the main thread via the event
/// dispatcher target, matching the manager's MainActor isolation.
private let hotkeyEventHandler: EventHandlerUPP = { _, event, userData in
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
    guard status == noErr else { return OSStatus(eventNotHandledErr) }

    let kind = GetEventKind(event)
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
    return MainActor.assumeIsolated {
        manager.handleHotKeyEvent(kind: kind, hotKeyID: hotKeyID)
    }
}

/// Registers global shortcuts with Carbon's RegisterEventHotKey, which —
/// unlike a CGEvent tap — needs no Accessibility permission and consumes the
/// key combination system-wide by design.
@MainActor
class HotkeyManager: ObservableObject {
    @MainActor
    struct RegistrationBackend {
        var installEventHandler: (HotkeyManager) -> (status: OSStatus, remove: (() -> Void)?)
        var registerHotKey: (HotkeyAction, AppSettings.HotkeyCombo) -> (status: OSStatus, unregister: (() -> Void)?)

        static let live = RegistrationBackend(
            installEventHandler: { manager in
                var eventTypes = [
                    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
                ]
                var ref: EventHandlerRef?
                let selfPtr = Unmanaged.passUnretained(manager).toOpaque()
                let status = InstallEventHandler(
                    GetEventDispatcherTarget(),
                    hotkeyEventHandler,
                    eventTypes.count,
                    &eventTypes,
                    selfPtr,
                    &ref
                )
                return (status, ref.map { handler in { RemoveEventHandler(handler) } })
            },
            registerHotKey: { action, combo in
                let hotKeyID = EventHotKeyID(signature: HotkeyManager.signature, id: action.rawValue)
                var ref: EventHotKeyRef?
                let status = RegisterEventHotKey(
                    UInt32(combo.keyCode),
                    CarbonModifierTranslation.carbonModifiers(fromEventModifiers: combo.modifiers),
                    hotKeyID,
                    GetEventDispatcherTarget(),
                    0,
                    &ref
                )
                return (status, ref.map { hotKeyRef in { UnregisterEventHotKey(hotKeyRef) } })
            }
        )
    }

    static let shared = HotkeyManager()
    static let signature: OSType = 0x5245_454C  // "REEL"

    /// Fired once per press of a registered shortcut.
    var onTrigger: ((HotkeyAction) -> Void)?
    var onHotkeyDisabled: ((String) -> Void)?
    /// Fired whenever per-action registration status changes so menus and UI
    /// can reflect active vs. conflicted shortcuts.
    var onRegistrationStateChanged: (() -> Void)?

    /// Actions whose configured shortcut failed to register with Carbon.
    @Published private(set) var failedActions: Set<HotkeyAction> = []

    /// Whether `action` is currently registered with Carbon and active.
    func isRegistered(_ action: HotkeyAction) -> Bool {
        unregisterHandlers[action] != nil && !failedActions.contains(action)
    }

    private let backend: RegistrationBackend
    private let workspaceNotificationCenter: NotificationCenter
    private let comboProvider: (HotkeyAction) -> AppSettings.HotkeyCombo?
    private var unregisterHandlers: [HotkeyAction: () -> Void] = [:]
    private var combos: [HotkeyAction: AppSettings.HotkeyCombo] = [:]
    private var removeEventHandler: (() -> Void)?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isStarted = false
    private var suspensionCount = 0
    // Carbon delivers repeated kEventHotKeyPressed events while a key is held
    // (auto-repeat); only the first press before a release should fire.
    private var heldActions: Set<HotkeyAction> = []

    init(
        backend: RegistrationBackend = .live,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        comboProvider: @escaping (HotkeyAction) -> AppSettings.HotkeyCombo? = { AppSettings.shared.hotkey(for: $0) }
    ) {
        self.backend = backend
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.comboProvider = comboProvider
    }

    isolated deinit {
        stop()
    }

    func start() {
        guard !isStarted else { return }
        for action in HotkeyAction.allCases {
            combos[action] = comboProvider(action)
        }
        guard installEventHandlerIfNeeded() else {
            let configured = Set(HotkeyAction.allCases.filter { combos[$0] != nil })
            if failedActions != configured {
                failedActions = configured
                onRegistrationStateChanged?()
            }
            return
        }
        isStarted = true
        installWorkspaceObserversIfNeeded()

        for action in HotkeyAction.allCases where suspensionCount == 0 {
            _ = register(action)
        }
    }

    func stop() {
        for action in HotkeyAction.allCases {
            unregister(action)
        }
        removeWorkspaceObservers()
        if let removeEventHandler {
            removeEventHandler()
            self.removeEventHandler = nil
        }
        heldActions.removeAll()
        if !failedActions.isEmpty {
            failedActions.removeAll()
            onRegistrationStateChanged?()
        }
        isStarted = false
    }

    /// Unregisters every shortcut while Settings records a new combination.
    /// Carbon consumes a registered combination before any window sees it,
    /// so pressing one of Reel's own shortcuts would run its action instead
    /// of being recorded. Calls nest; each must be balanced by resume().
    func suspend() {
        suspensionCount += 1
        guard suspensionCount == 1 else { return }
        for action in HotkeyAction.allCases {
            unregister(action)
        }
    }

    func resume() {
        guard suspensionCount > 0 else { return }
        suspensionCount -= 1
        guard suspensionCount == 0, isStarted else { return }
        for action in HotkeyAction.allCases {
            _ = register(action, notifyOnFailure: true)
        }
    }

    /// Drops latched press state when macOS may have dropped the matching key
    /// release (for example, fast user switching or display sleep).
    func clearHeldActions() {
        heldActions.removeAll()
    }

    /// Re-registers one shortcut after the user records a new combination,
    /// restoring the previous registration if Carbon rejects the replacement.
    func updateHotkey(_ combo: AppSettings.HotkeyCombo?, for action: HotkeyAction) -> Bool {
        guard let combo else {
            unregister(action)
            combos[action] = nil
            setFailed(false, for: action)
            return true
        }
        guard combo.isUsableGlobalShortcut else { return false }
        guard !combos.contains(where: { $0.key != action && $0.value == combo }) else {
            return false
        }

        let previousCombo = combos[action]
        combos[action] = combo
        guard isStarted, suspensionCount == 0 else { return true }
        guard register(action, notifyOnFailure: false) else {
            combos[action] = previousCombo
            if previousCombo != nil {
                _ = register(action, notifyOnFailure: false)
            }
            return false
        }
        return true
    }

    /// Replaces every shortcut as one transaction so swaps and default resets
    /// cannot leave only some actions registered. Actions omitted from
    /// `replacements` are turned off.
    func updateHotkeys(_ replacements: [HotkeyAction: AppSettings.HotkeyCombo]) -> Bool {
        guard
            replacements.values.allSatisfy(\.isUsableGlobalShortcut)
        else {
            return false
        }

        let replacementCombos = HotkeyAction.allCases.compactMap { replacements[$0] }
        guard Set(replacementCombos).count == replacementCombos.count else {
            return false
        }

        let previousCombos = combos
        for action in HotkeyAction.allCases {
            combos[action] = replacements[action]
        }
        guard isStarted, suspensionCount == 0 else { return true }

        for action in HotkeyAction.allCases {
            unregister(action)
        }
        for action in HotkeyAction.allCases where combos[action] != nil {
            guard register(action, notifyOnFailure: false) else {
                for registeredAction in HotkeyAction.allCases {
                    unregister(registeredAction)
                }
                combos = previousCombos
                for previousAction in HotkeyAction.allCases where previousCombos[previousAction] != nil {
                    _ = register(previousAction, notifyOnFailure: false)
                }
                return false
            }
        }
        return true
    }

    func handleHotKeyEvent(kind: UInt32, hotKeyID: EventHotKeyID) -> OSStatus {
        guard hotKeyID.signature == Self.signature,
            let action = HotkeyAction(rawValue: hotKeyID.id)
        else {
            return OSStatus(eventNotHandledErr)
        }

        switch kind {
        case UInt32(kEventHotKeyPressed):
            guard !heldActions.contains(action) else { return noErr }
            heldActions.insert(action)
            onTrigger?(action)
            return noErr
        case UInt32(kEventHotKeyReleased):
            heldActions.remove(action)
            return noErr
        default:
            return OSStatus(eventNotHandledErr)
        }
    }

    private func installEventHandlerIfNeeded() -> Bool {
        guard removeEventHandler == nil else { return true }

        let result = backend.installEventHandler(self)
        guard result.status == noErr, let remove = result.remove else {
            logger.error("InstallEventHandler failed (status: \(result.status))")
            onHotkeyDisabled?("Failed to enable global hotkeys (error \(result.status)).")
            return false
        }
        removeEventHandler = remove
        return true
    }

    private func installWorkspaceObserversIfNeeded() {
        guard workspaceObservers.isEmpty else { return }
        let names: [Notification.Name] = [
            NSWorkspace.sessionDidResignActiveNotification,
            NSWorkspace.screensDidSleepNotification,
        ]
        workspaceObservers = names.map { name in
            workspaceNotificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.clearHeldActions()
                }
            }
        }
    }

    private func removeWorkspaceObservers() {
        for observer in workspaceObservers {
            workspaceNotificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
    }

    private func register(_ action: HotkeyAction, notifyOnFailure: Bool = true) -> Bool {
        guard let combo = combos[action] else {
            setFailed(false, for: action)
            return false
        }
        guard combo.isUsableGlobalShortcut else {
            logger.warning("Refusing to register unusable global shortcut for \(action.rawValue)")
            setFailed(true, for: action)
            return false
        }

        unregister(action)
        let result = backend.registerHotKey(action, combo)

        guard result.status == noErr, let unregister = result.unregister else {
            logger.error("RegisterEventHotKey failed for \(action.rawValue) (status: \(result.status))")
            setFailed(true, for: action)
            if notifyOnFailure {
                onHotkeyDisabled?(
                    "Failed to register the global shortcut \(combo.displayString) for \(action.displayName). It may already be in use by another app."
                )
            }
            return false
        }

        unregisterHandlers[action] = unregister
        heldActions.remove(action)
        setFailed(false, for: action)
        return true
    }

    private func setFailed(_ failed: Bool, for action: HotkeyAction) {
        let changed: Bool
        if failed {
            changed = failedActions.insert(action).inserted
        } else {
            changed = failedActions.remove(action) != nil
        }
        if changed {
            onRegistrationStateChanged?()
        }
    }

    private func unregister(_ action: HotkeyAction) {
        guard let unregister = unregisterHandlers.removeValue(forKey: action) else { return }
        unregister()
        heldActions.remove(action)
    }
}
