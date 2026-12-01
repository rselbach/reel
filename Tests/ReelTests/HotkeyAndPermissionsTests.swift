import AppKit
import Carbon
import XCTest

@testable import Reel

final class HotkeyAndPermissionsTests: XCTestCase {
    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.rselbach.reel.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    @MainActor
    func testCameraSizeFractionSanitizationHandlesNonFiniteValues() {
        XCTAssertEqual(AppSettings.sanitizedCameraSizeFraction(.nan), AppSettings.CameraOverlaySize.medium.fraction)
        XCTAssertEqual(
            AppSettings.sanitizedCameraSizeFraction(.infinity), AppSettings.CameraOverlaySize.medium.fraction)
        XCTAssertEqual(
            AppSettings.sanitizedCameraSizeFraction(-.infinity), AppSettings.CameraOverlaySize.medium.fraction)
    }

    @MainActor
    func testAssigningAndLoadingNonFiniteCameraSizeFractionFallsBackWithoutRecursing() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(Double.nan, forKey: "cameraSizeFraction")
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.cameraSizeFraction, AppSettings.CameraOverlaySize.medium.fraction)

        settings.cameraSizeFraction = .nan
        XCTAssertEqual(settings.cameraSizeFraction, AppSettings.CameraOverlaySize.medium.fraction)

        settings.cameraSizeFraction = .infinity
        XCTAssertEqual(settings.cameraSizeFraction, AppSettings.CameraOverlaySize.medium.fraction)

        settings.cameraSizeFraction = -.infinity
        XCTAssertEqual(settings.cameraSizeFraction, AppSettings.CameraOverlaySize.medium.fraction)
    }

    @MainActor
    func testUnwritableOutputDirectoryFallsBackInMemoryWithoutOverwritingDefaults() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let unpluggedDrivePath = "/Volumes/GreendaleExternal-\(UUID().uuidString)/Recordings"
        defaults.set(unpluggedDrivePath, forKey: "outputDirectory")

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.outputDirectory, AppSettings.defaultOutputDirectory())
        XCTAssertEqual(defaults.string(forKey: "outputDirectory"), unpluggedDrivePath)
    }

    @MainActor
    func testDuplicateHotkeysAreDeduplicatedOnLoad() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let encoder = JSONEncoder()
        defaults.set(try encoder.encode(AppSettings.HotkeyCombo.default), forKey: "recordingHotkey")
        defaults.set(try encoder.encode(AppSettings.HotkeyCombo.default), forKey: "discardHotkey")
        defaults.set(try encoder.encode(AppSettings.HotkeyCombo.pauseDefault), forKey: "pauseHotkey")

        let fallbackSettings = AppSettings(defaults: defaults)
        XCTAssertEqual(fallbackSettings.recordingHotkey, .default)
        XCTAssertEqual(fallbackSettings.discardHotkey, .discardDefault)
        XCTAssertEqual(fallbackSettings.pauseHotkey, .pauseDefault)

        // When both the stored combo and the colliding action's default are
        // already claimed, the later action is turned off instead of colliding.
        defaults.set(try encoder.encode(AppSettings.HotkeyCombo.discardDefault), forKey: "recordingHotkey")
        defaults.set(try encoder.encode(AppSettings.HotkeyCombo.discardDefault), forKey: "discardHotkey")
        defaults.set(try encoder.encode(AppSettings.HotkeyCombo?.none), forKey: "pauseHotkey")

        let turnedOffSettings = AppSettings(defaults: defaults)
        XCTAssertEqual(turnedOffSettings.recordingHotkey, .discardDefault)
        XCTAssertNil(turnedOffSettings.discardHotkey)
        XCTAssertNil(turnedOffSettings.pauseHotkey)
    }

    @MainActor
    func testRecentRecordingPathsDeduplicateAfterLegacyDecodingAndCapOnLoad() throws {
        let (defaults, suiteName) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(
            [
                "/Users/troy/Movies/Reel/Reel 1.mp4",
                "/Users/troy/Movies/Reel/Reel%201.mp4",
                "/Users/troy/Movies/Reel/Reel 2.mp4",
                "/Users/troy/Movies/Reel/Reel 3.mp4",
                "/Users/troy/Movies/Reel/Reel 2.mp4",
                "/Users/troy/Movies/Reel/Reel 4.mp4",
                "/Users/troy/Movies/Reel/Reel 5.mp4",
                "/Users/troy/Movies/Reel/Reel 6.mp4",
            ],
            forKey: "recentRecordings"
        )

        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(
            settings.recentRecordingPaths,
            [
                "/Users/troy/Movies/Reel/Reel 1.mp4",
                "/Users/troy/Movies/Reel/Reel 2.mp4",
                "/Users/troy/Movies/Reel/Reel 3.mp4",
                "/Users/troy/Movies/Reel/Reel 4.mp4",
                "/Users/troy/Movies/Reel/Reel 5.mp4",
            ]
        )
        XCTAssertEqual(settings.recentRecordingPaths.count, AppSettings.maxRecentRecordings)
    }

    @MainActor
    private func makeTestHotkeyManager(
        initialCombos: [HotkeyAction: AppSettings.HotkeyCombo?] = [
            .toggleRecording: .default,
            .discardRecording: .discardDefault,
            .pauseRecording: .pauseDefault,
        ],
        workspaceNotificationCenter: NotificationCenter = NotificationCenter(),
        shouldFailRegistration: @escaping (HotkeyAction, AppSettings.HotkeyCombo) -> Bool = { _, _ in false }
    ) -> (
        manager: HotkeyManager,
        activeRegistrations: () -> [HotkeyAction: AppSettings.HotkeyCombo],
        registerCallCount: () -> Int,
        unregisterCallCount: () -> Int
    ) {
        var active: [HotkeyAction: AppSettings.HotkeyCombo] = [:]
        var registerCalls = 0
        var unregisterCalls = 0

        let backend = HotkeyManager.RegistrationBackend(
            installEventHandler: { _ in (noErr, {}) },
            registerHotKey: { action, combo in
                registerCalls += 1
                if shouldFailRegistration(action, combo) {
                    return (OSStatus(eventHotKeyExistsErr), nil)
                }
                active[action] = combo
                return (
                    noErr,
                    {
                        unregisterCalls += 1
                        active.removeValue(forKey: action)
                    }
                )
            }
        )

        let manager = HotkeyManager(
            backend: backend,
            workspaceNotificationCenter: workspaceNotificationCenter,
            comboProvider: { initialCombos[$0] ?? nil }
        )
        return (
            manager,
            { active },
            { registerCalls },
            { unregisterCalls }
        )
    }

    @MainActor
    func testHotkeyManagerSuspendAndResumeNestAndSurfaceFailureAlertsOnResume() {
        var failDiscard = false
        let harness = makeTestHotkeyManager(shouldFailRegistration: { action, _ in
            action == .discardRecording && failDiscard
        })
        let manager = harness.manager
        defer { manager.stop() }

        var disabledMessages: [String] = []
        manager.onHotkeyDisabled = { disabledMessages.append($0) }

        manager.start()
        XCTAssertEqual(
            harness.activeRegistrations().count,
            HotkeyAction.allCases.compactMap(\.defaultCombo).count
        )
        XCTAssertTrue(manager.failedActions.isEmpty)
        XCTAssertTrue(manager.isRegistered(.discardRecording))
        let registrationsAfterStart = harness.registerCallCount()

        manager.suspend()
        XCTAssertTrue(harness.activeRegistrations().isEmpty)
        let unregistrationsAfterFirstSuspend = harness.unregisterCallCount()

        manager.suspend()
        XCTAssertEqual(harness.unregisterCallCount(), unregistrationsAfterFirstSuspend)

        manager.resume()
        XCTAssertTrue(harness.activeRegistrations().isEmpty)
        XCTAssertEqual(harness.registerCallCount(), registrationsAfterStart)

        failDiscard = true
        manager.resume()
        XCTAssertEqual(harness.activeRegistrations()[.toggleRecording], .default)
        XCTAssertNil(harness.activeRegistrations()[.discardRecording])
        XCTAssertEqual(harness.activeRegistrations()[.pauseRecording], .pauseDefault)
        XCTAssertEqual(manager.failedActions, [.discardRecording])
        XCTAssertFalse(manager.isRegistered(.discardRecording))
        XCTAssertTrue(manager.isRegistered(.toggleRecording))
        XCTAssertEqual(disabledMessages.count, 1)
        XCTAssertTrue(disabledMessages[0].contains(HotkeyAction.discardRecording.displayName))

        // Extra unmatched resume is a safe no-op.
        let callsAfterResume = harness.registerCallCount()
        manager.resume()
        XCTAssertEqual(harness.registerCallCount(), callsAfterResume)
    }

    @MainActor
    func testHotkeyManagerTracksPerActionFailuresAndClearsWhenDisabled() {
        let harness = makeTestHotkeyManager(shouldFailRegistration: { action, _ in
            action == .toggleRecording
        })
        let manager = harness.manager
        defer { manager.stop() }

        var stateChanges = 0
        var disabledMessages: [String] = []
        manager.onRegistrationStateChanged = { stateChanges += 1 }
        manager.onHotkeyDisabled = { disabledMessages.append($0) }

        manager.start()
        XCTAssertEqual(manager.failedActions, [.toggleRecording])
        XCTAssertFalse(manager.isRegistered(.toggleRecording))
        XCTAssertTrue(manager.isRegistered(.pauseRecording))
        XCTAssertEqual(stateChanges, 1)
        XCTAssertEqual(disabledMessages.count, 1)
        XCTAssertTrue(disabledMessages[0].contains(HotkeyAction.toggleRecording.displayName))

        XCTAssertTrue(manager.updateHotkey(nil, for: .toggleRecording))
        XCTAssertTrue(manager.failedActions.isEmpty)
        XCTAssertEqual(stateChanges, 2)
    }

    @MainActor
    func testHotkeyManagerDefersRegistrationWhenUpdatingHotkeysWhileSuspended() {
        let harness = makeTestHotkeyManager()
        let manager = harness.manager
        defer { manager.stop() }

        manager.start()
        manager.suspend()
        let callsWhileSuspended = harness.registerCallCount()

        let customToggle = AppSettings.HotkeyCombo(keyCode: KeyCode.f6, modifiers: 0x100000)
        let unusable = AppSettings.HotkeyCombo(keyCode: KeyCode.r, modifiers: 0x20000)

        XCTAssertFalse(manager.updateHotkey(unusable, for: .toggleRecording))
        XCTAssertFalse(manager.updateHotkey(.discardDefault, for: .toggleRecording))
        XCTAssertTrue(manager.updateHotkey(customToggle, for: .toggleRecording))
        XCTAssertTrue(manager.updateHotkey(nil, for: .pauseRecording))
        XCTAssertEqual(harness.registerCallCount(), callsWhileSuspended)
        XCTAssertTrue(harness.activeRegistrations().isEmpty)

        manager.resume()
        XCTAssertEqual(harness.activeRegistrations()[.toggleRecording], customToggle)
        XCTAssertEqual(harness.activeRegistrations()[.discardRecording], .discardDefault)
        XCTAssertNil(harness.activeRegistrations()[.pauseRecording])

        // Bulk update while suspended also validates and defers until resume.
        manager.suspend()
        let callsBeforeBulk = harness.registerCallCount()

        let swapped: [HotkeyAction: AppSettings.HotkeyCombo] = [
            .toggleRecording: .pauseDefault,
            .discardRecording: .default,
            .pauseRecording: .discardDefault,
        ]
        XCTAssertFalse(
            manager.updateHotkeys([
                .toggleRecording: .default,
                .discardRecording: .default,
                .pauseRecording: .pauseDefault,
            ])
        )
        XCTAssertTrue(manager.updateHotkeys(swapped))
        XCTAssertEqual(harness.registerCallCount(), callsBeforeBulk)
        XCTAssertTrue(harness.activeRegistrations().isEmpty)

        manager.resume()
        XCTAssertEqual(harness.activeRegistrations(), swapped)
    }

    @MainActor
    func testHotkeyManagerHandleEventDeduplicatesRepeatsAndClearsHeldActions() {
        let center = NotificationCenter()
        let harness = makeTestHotkeyManager(workspaceNotificationCenter: center)
        let manager = harness.manager
        defer { manager.stop() }

        var triggered: [HotkeyAction] = []
        manager.onTrigger = { triggered.append($0) }
        manager.start()

        let toggleID = EventHotKeyID(signature: HotkeyManager.signature, id: HotkeyAction.toggleRecording.rawValue)
        let bogusID = EventHotKeyID(signature: 0x1111_1111, id: HotkeyAction.toggleRecording.rawValue)

        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyPressed), hotKeyID: bogusID),
            OSStatus(eventNotHandledErr)
        )
        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyPressed), hotKeyID: toggleID),
            noErr
        )
        // Auto-repeat while held must not fire a second time.
        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyPressed), hotKeyID: toggleID),
            noErr
        )
        XCTAssertEqual(triggered, [.toggleRecording])

        // Releasing unblocks the next press.
        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyReleased), hotKeyID: toggleID),
            noErr
        )
        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyPressed), hotKeyID: toggleID),
            noErr
        )
        XCTAssertEqual(triggered, [.toggleRecording, .toggleRecording])

        // clearHeldActions recovers from a dropped release event.
        manager.clearHeldActions()
        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyPressed), hotKeyID: toggleID),
            noErr
        )
        XCTAssertEqual(triggered.count, 3)

        // Session resign and display sleep notifications also clear heldActions.
        center.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyPressed), hotKeyID: toggleID),
            noErr
        )
        XCTAssertEqual(triggered.count, 4)

        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertEqual(
            manager.handleHotKeyEvent(kind: UInt32(kEventHotKeyPressed), hotKeyID: toggleID),
            noErr
        )
        XCTAssertEqual(triggered.count, 5)
    }

    @MainActor
    func testHotkeyRecorderViewCancelsAndResumesWhenRemovedFromWindow() {
        let harness = makeTestHotkeyManager()
        let manager = harness.manager
        defer { manager.stop() }
        manager.start()

        let view = HotkeyRecorderView(hotkeyManager: manager)
        var cancelCount = 0
        view.onCancel = { cancelCount += 1 }

        // Removing while not recording should not fire onCancel or touch registrations.
        let defaultCount = HotkeyAction.allCases.compactMap(\.defaultCombo).count
        view.viewWillMove(toWindow: nil)
        XCTAssertEqual(cancelCount, 0)
        XCTAssertEqual(harness.activeRegistrations().count, defaultCount)

        view.startRecording()
        XCTAssertTrue(harness.activeRegistrations().isEmpty)

        view.viewWillMove(toWindow: nil)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertEqual(harness.activeRegistrations().count, defaultCount)
    }

    @MainActor
    func testPermissionCenterNotifiesOnChangeWhenRecorderPermissionFlipsOnFirstLaunch() async {
        var recorderHasPermission = false
        var requestCount = 0
        var changeCount = 0

        let center = PermissionCenter(
            hasScreenRecordingPermission: { recorderHasPermission },
            requestScreenRecordingPermission: {
                requestCount += 1
                recorderHasPermission = true
            },
            preflightScreenRecording: { true },
            probeScreenRecording: { false },
            authorizationStatus: { _ in .authorized },
            requestMediaAccess: { _ in true },
            beginGuide: { _, _ in },
            endGuideHandler: {}
        )
        center.onChange = { changeCount += 1 }

        // Preflight already reports granted before the recorder has fetched
        // shareable content, yet flipping recorderHasPermission must still
        // trigger onChange so the menu updates.
        XCTAssertEqual(center.state(of: .screenRecording), .granted)

        await center.refresh()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(center.state(of: .screenRecording), .granted)
        XCTAssertEqual(changeCount, 1)

        // A second steady-state refresh must not spuriously fire onChange.
        await center.refresh()
        XCTAssertEqual(changeCount, 1)
    }

    @MainActor
    func testPermissionCenterClearsGuidingWhenSystemSettingsUnavailable() async {
        let center = PermissionCenter(
            hasScreenRecordingPermission: { false },
            requestScreenRecordingPermission: {},
            preflightScreenRecording: { false },
            probeScreenRecording: { false },
            authorizationStatus: { _ in .denied },
            requestMediaAccess: { _ in false },
            beginGuide: { permission, _ in
                throw PermissionError.systemSettingsUnavailable(permission)
            },
            endGuideHandler: {}
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        do {
            try await center.grant(.screenRecording, beside: window)
            XCTFail("expected systemSettingsUnavailable error")
        } catch let error as PermissionError {
            if case .systemSettingsUnavailable(let permission) = error {
                XCTAssertEqual(permission, .screenRecording)
            } else {
                XCTFail("unexpected PermissionError case: \(error)")
            }
        } catch {
            XCTFail("unexpected error type: \(error)")
        }

        XCTAssertNil(center.guiding)
    }

    @MainActor
    func testPermissionCenterPreventsOverlappingRefreshesAndRevertsNeedsRelaunch() async {
        var probeAllowed = false
        var probeCalls = 0
        var requestCalls = 0
        var changeCount = 0
        var pendingProbe: CheckedContinuation<Bool, Never>?

        let center = PermissionCenter(
            hasScreenRecordingPermission: { false },
            requestScreenRecordingPermission: { requestCalls += 1 },
            preflightScreenRecording: { false },
            probeScreenRecording: {
                probeCalls += 1
                return await withCheckedContinuation { continuation in
                    pendingProbe = continuation
                }
            },
            authorizationStatus: { _ in .denied },
            requestMediaAccess: { _ in false },
            beginGuide: { _, _ in },
            endGuideHandler: {}
        )
        center.onChange = { changeCount += 1 }

        // Start a first refresh that suspends inside the probe, then launch a
        // second overlapping refresh; the second must return without spawning
        // another probe.
        let firstRefresh = Task { @MainActor in
            await center.refresh()
        }
        await Task.yield()
        XCTAssertEqual(probeCalls, 1)

        await center.refresh()
        XCTAssertEqual(probeCalls, 1)

        probeAllowed = true
        pendingProbe?.resume(returning: probeAllowed)
        pendingProbe = nil
        await firstRefresh.value

        XCTAssertEqual(center.state(of: .screenRecording), .needsRelaunch)
        XCTAssertEqual(requestCalls, 1)
        XCTAssertEqual(changeCount, 1)

        // Staying allowed in System Settings keeps .needsRelaunch without
        // spamming requestPermission on every poll.
        let secondRefresh = Task { @MainActor in
            await center.refresh()
        }
        await Task.yield()
        pendingProbe?.resume(returning: true)
        pendingProbe = nil
        await secondRefresh.value
        XCTAssertEqual(center.state(of: .screenRecording), .needsRelaunch)
        XCTAssertEqual(requestCalls, 1)
        XCTAssertEqual(changeCount, 1)

        // Unchecking Reel in System Settings reverts .needsRelaunch to .missing.
        let thirdRefresh = Task { @MainActor in
            await center.refresh()
        }
        await Task.yield()
        pendingProbe?.resume(returning: false)
        pendingProbe = nil
        await thirdRefresh.value
        XCTAssertEqual(center.state(of: .screenRecording), .missing)
        XCTAssertEqual(changeCount, 2)
    }

    @MainActor
    func testSystemSettingsGuideEndAbortsPendingMoveAndPhantomAnimation() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 140, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let initialFrame = window.frame
        let icon = AppIconDragSourceView(frame: NSRect(x: 20, y: 20, width: 64, height: 64))
        window.contentView?.addSubview(icon)

        var sleepContinuation: CheckedContinuation<Void, Error>?
        var animateCalls = 0

        let guide = SystemSettingsGuide(
            openURL: { _ in true },
            settingsWindowFrameProvider: { NSRect(x: 200, y: 200, width: 700, height: 600) },
            sleep: { _ in
                try await withCheckedThrowingContinuation { continuation in
                    sleepContinuation = continuation
                }
            },
            shouldReduceMotion: { false },
            animateStep: { _, _, changes in
                animateCalls += 1
                changes()
            }
        )

        let beginTask = Task { @MainActor in
            try await guide.begin(.screenRecording, beside: window)
        }
        await Task.yield()
        XCTAssertEqual(window.level, .floating)

        // Closing Welcome calls end() while settledSettingsWindowFrame is sleeping.
        guide.end()
        XCTAssertEqual(window.level, .normal)
        sleepContinuation?.resume()
        sleepContinuation = nil

        try await beginTask.value
        XCTAssertEqual(window.frame, initialFrame)
        XCTAssertEqual(animateCalls, 0)
    }

    @MainActor
    func testSystemSettingsGuideStopsPhantomMidAnimationWhenEnded() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 140, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let icon = AppIconDragSourceView(frame: NSRect(x: 20, y: 20, width: 64, height: 64))
        window.contentView?.addSubview(icon)

        var animateCalls = 0
        var guideRef: SystemSettingsGuide?
        let guide = SystemSettingsGuide(
            openURL: { _ in true },
            settingsWindowFrameProvider: { NSRect(x: 200, y: 200, width: 700, height: 600) },
            sleep: { _ in },
            shouldReduceMotion: { false },
            animateStep: { _, _, changes in
                animateCalls += 1
                changes()
                if animateCalls == 1 {
                    guideRef?.end()
                }
            }
        )
        guideRef = guide

        try await guide.begin(.screenRecording, beside: window)
        XCTAssertEqual(animateCalls, 1)
        XCTAssertEqual(window.level, .normal)
    }

    @MainActor
    func testSystemSettingsGuideTaskCancellationExitsSettlementLoopPromptly() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 140, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let initialFrame = window.frame

        var pollCount = 0
        let guide = SystemSettingsGuide(
            openURL: { _ in true },
            settingsWindowFrameProvider: {
                pollCount += 1
                return nil
            },
            sleep: { duration in
                try await Task.sleep(for: duration)
            },
            shouldReduceMotion: { true }
        )

        let task = Task { @MainActor in
            try await guide.begin(.microphone, beside: window)
        }
        await Task.yield()
        task.cancel()
        try await task.value

        XCTAssertLessThan(pollCount, 5)
        XCTAssertEqual(window.frame, initialFrame)
    }

    @MainActor
    func testSystemSettingsGuideResetsWindowLevelWhenUserAbandonsSystemSettings() async throws {
        let workspaceCenter = NotificationCenter()
        let window = NSWindow(
            contentRect: NSRect(x: 120, y: 140, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )

        var endCount = 0
        let guide = SystemSettingsGuide(
            openURL: { _ in true },
            settingsWindowFrameProvider: { NSRect(x: 200, y: 200, width: 700, height: 600) },
            sleep: { _ in },
            shouldReduceMotion: { true },
            workspaceNotificationCenter: workspaceCenter,
            ownBundleID: "com.rselbach.reel"
        )
        guide.onEnd = { endCount += 1 }

        try await guide.begin(.screenRecording, beside: window)
        XCTAssertEqual(window.level, .floating)

        // Activating System Settings or Reel keeps the window floating.
        workspaceCenter.post(
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: SystemSettingsGuide.settingsBundleID]
        )
        XCTAssertEqual(window.level, .floating)

        workspaceCenter.post(
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: "com.rselbach.reel"]
        )
        XCTAssertEqual(window.level, .floating)

        // Switching to another app resets window level back to normal.
        workspaceCenter.post(
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: "com.greendale.studyroom"]
        )
        XCTAssertEqual(window.level, .normal)
        XCTAssertEqual(endCount, 1)

        // Terminating System Settings also resets window level back to normal.
        try await guide.begin(.screenRecording, beside: window)
        XCTAssertEqual(window.level, .floating)
        workspaceCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            userInfo: [NSWorkspace.applicationUserInfoKey: SystemSettingsGuide.settingsBundleID]
        )
        XCTAssertEqual(window.level, .normal)
        XCTAssertEqual(endCount, 2)
    }

    @MainActor
    func testAppIconDragSourceViewConfiguresAccessibility() {
        let view = AppIconDragSourceView(frame: NSRect(x: 0, y: 0, width: 96, height: 96))
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .image)
        XCTAssertEqual(view.accessibilityLabel(), "Reel app icon")
        XCTAssertFalse(view.accessibilityHelp()?.isEmpty ?? true)
    }
}
