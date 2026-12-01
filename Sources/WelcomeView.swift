import AppKit
import SwiftUI

enum WelcomeText {
    static let windowTitle = "Welcome to Reel"
    static let title = "Welcome to Reel"
    static let menuBarExplainer =
        "Reel lives in your menu bar — look for the record icon near your clock. Click it to choose what to record; while recording, click to stop or right-click to pause or discard."
    static let hotkeyPrefix = "Or toggle recording from anywhere with"
    static let shortcutConflictSuffix = "conflicts with another app"
    static let fixShortcut = "Fix in Settings..."
    static let dragIconHint = "Drag icon into System Settings"
    static let openRecordingPicker = "Open Recording Picker"
    static let skipForNow = "Skip for Now"
}

/// The window shown on first launch and whenever screen recording is not in
/// effect. Menu bar apps otherwise appear to do nothing when opened, and
/// macOS's permission prompts give no context; this explains both and lists
/// each permission with a way to grant it.
struct WelcomeView: View {
    @ObservedObject var permissions: PermissionCenter
    @ObservedObject var settings = AppSettings.shared
    @ObservedObject var hotkeys = HotkeyManager.shared
    let onGrant: (PrivacyPermission) -> Void
    let onDismiss: () -> Void
    var onOpenShortcutsSettings: (() -> Void)?

    var body: some View {
        VStack(spacing: 16) {
            // System Settings takes Reel into its screen recording list from
            // a drag of this icon.
            VStack(spacing: 6) {
                DraggableAppIcon()
                    .frame(width: 96, height: 96)

                if permissions.state(of: .screenRecording) == .missing {
                    Text(WelcomeText.dragIconHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text(WelcomeText.title)
                .font(.title)
                .fontWeight(.bold)

            Text(WelcomeText.menuBarExplainer)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let hotkey = settings.recordingHotkey {
                if hotkeys.failedActions.contains(.toggleRecording) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text("\(hotkey.displayString) \(WelcomeText.shortcutConflictSuffix)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if let onOpenShortcutsSettings {
                            Button(WelcomeText.fixShortcut, action: onOpenShortcutsSettings)
                                .buttonStyle(.link)
                                .font(.callout)
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(WelcomeText.hotkeyPrefix)
                            .foregroundStyle(.secondary)
                        Text(hotkey.displayString)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                            )
                    }
                }
            }

            permissionList

            getStartedButton
                .padding(.top, 8)
        }
        .padding(32)
        .frame(width: 480)
    }

    private var permissionList: some View {
        VStack(spacing: 0) {
            ForEach(PrivacyPermission.allCases) { permission in
                if permission != PrivacyPermission.allCases.first {
                    Divider()
                        .padding(.leading, 52)
                }
                PermissionRow(
                    permission: permission,
                    state: permissions.state(of: permission),
                    isGuiding: permissions.guiding == permission,
                    onGrant: { onGrant(permission) }
                )
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color(nsColor: .separatorColor))
        )
    }

    /// Skipping setup stays possible, but continuing to the picker is the
    /// default only once recording can actually work.
    @ViewBuilder
    private var getStartedButton: some View {
        if permissions.state(of: .screenRecording) == .granted {
            Button(WelcomeText.openRecordingPicker, action: onDismiss)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        } else {
            Button(WelcomeText.skipForNow, action: onDismiss)
        }
    }
}

private struct PermissionRow: View {
    let permission: PrivacyPermission
    let state: PermissionState
    let isGuiding: Bool
    let onGrant: () -> Void

    private var message: String {
        if state == .needsRelaunch {
            return PermissionText.relaunchHint
        }
        guard isGuiding else { return permission.detail }
        return permission.acceptsDroppedApp ? PermissionText.dragHint : PermissionText.toggleHint
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: permission.systemImage)
                .font(.system(size: 16))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.5))
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title)
                    .fontWeight(.semibold)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(isGuiding ? Color.accentColor : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            trailing
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var trailing: some View {
        switch state {
        case .granted:
            Label(PermissionText.granted, systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.green.opacity(0.12)))
        case .notRequested, .missing:
            Button(PermissionText.grant, action: onGrant)
        case .needsRelaunch:
            if AppRelauncher.isAvailable {
                Button(PermissionText.relaunchShort, action: onGrant)
                    .buttonStyle(.borderedProminent)
            }
        }
    }
}
