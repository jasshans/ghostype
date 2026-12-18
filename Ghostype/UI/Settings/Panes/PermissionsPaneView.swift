import AppKit
import SwiftUI

/// File overview:
/// "Permissions" detail pane of the redesigned Settings window. Renders status rows for the three
/// permissions Ghostype requires (Accessibility, Input Monitoring, Screen Recording) and offers a
/// shortcut into the relevant System Settings pane when one of them is missing.
struct PermissionsPaneView: View {
    @ObservedObject var permissionManager: PermissionManager
    let permissionGuidanceController: PermissionGuidanceController
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingPermissionResetConfirmation = false
    @State private var permissionResetError: String?

    var body: some View {
        SettingsPaneScaffold(callout: callout) {
            Section("Permissions") {
                Text(introText)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // A grant made before macOS renamed the list stays in effect, so an established
                // user who goes looking for "Accessibility" after updating needs reassurance, not
                // a re-grant flow. Shown only when the grant is actually in place.
                if permissionManager.accessibilityGranted, let existingGrantNote {
                    Text(existingGrantNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                SettingsPermissionRow(
                    permission: .accessibility,
                    description: accessibilityDescription,
                    granted: permissionManager.accessibilityGranted,
                    permissionGuidanceController: permissionGuidanceController
                )
                .settingsItem(.accessibility)

                SettingsPermissionRow(
                    permission: .inputMonitoring,
                    description: "Lets Ghostype see your keystrokes so it can detect when to suggest " +
                        "and which key you used to accept.",
                    granted: permissionManager.inputMonitoringGranted,
                    permissionGuidanceController: permissionGuidanceController
                )
                .settingsItem(.inputMonitoring)

                SettingsPermissionRow(
                    permission: .screenRecording,
                    description: "Optional. Lets Ghostype screenshot the focused window for extra " +
                        "context. Without it, suggestions still work, but screen context is unavailable.",
                    granted: permissionManager.screenRecordingGranted,
                    permissionGuidanceController: permissionGuidanceController
                )
                .settingsItem(.screenRecording)

                HStack {
                    Text("If permission access seems stuck, reset Ghostype’s macOS grants.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Button("Reset Permissions", systemImage: "arrow.counterclockwise") {
                        permissionResetError = nil
                        showingPermissionResetConfirmation = true
                    }
                    .controlSize(.small)
                }

                if let permissionResetError {
                    Label(permissionResetError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear { permissionManager.refresh() }
        // Re-check on scene activation: .onAppear does not fire when returning from
        // System Settings, so permission status would otherwise stay stale.
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                permissionManager.refresh()
            }
        }
        .alert("Reset Ghostype’s permissions?", isPresented: $showingPermissionResetConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Reset Permissions", role: .destructive, action: resetPermissions)
        } message: {
            Text("This clears Ghostype’s Accessibility, Input Monitoring, and Screen Recording grants only. " +
                "Ghostype will quit after the reset. Reopen it and grant access again in System Settings.")
        }
    }

    /// The Privacy & Security list holding Ghostype's field-reading grant on this Mac. macOS
    /// renamed it in 27.0 and again in 27.3, so pane copy names the list the user will actually
    /// find instead of always saying "Accessibility" (see `AccessibilityPermissionListEra`).
    private var accessibilityListName: String {
        GhostypePermissionKind.accessibility.systemSettingsListName(macOSVersion: .current)
    }

    private var introText: String {
        if accessibilityListName == GhostypePermissionKind.accessibility.title {
            return "Ghostype needs Accessibility and Input Monitoring for autocomplete. " +
                "Screen Recording is optional and adds on-screen visual context."
        }
        return "Ghostype needs Input Monitoring and access to read text fields for autocomplete. " +
            "On this version of macOS that access is granted in Privacy & Security, under " +
            "\(accessibilityListName). Screen Recording is optional and adds on-screen visual context."
    }

    private var accessibilityDescription: String {
        let base = "Lets Ghostype see which text field has focus and read its contents " +
            "so it knows what to continue."
        guard accessibilityListName != GhostypePermissionKind.accessibility.title else {
            return base
        }
        return base + " Granted in Privacy & Security under \(accessibilityListName) " +
            "on this version of macOS."
    }

    private var existingGrantNote: String? {
        GhostypePermissionKind.accessibility.grantGuide(
            macOSVersion: .current,
            appName: permissionGuidanceController.hostAppDisplayName
        ).existingGrantNote
    }

    /// Top-of-pane callout when any required permission is still missing. The full picture stays
    /// in the rows below; this just surfaces the broken state without making the user read each row
    /// in turn.
    private var callout: SettingsPaneCallout? {
        guard !permissionManager.requiredPermissionsGranted else {
            return nil
        }
        return SettingsPaneCallout(
            tone: .warning,
            message: "Ghostype needs more access to run. Grant the permissions below to enable autocomplete."
        )
    }

    private func resetPermissions() {
        do {
            try permissionManager.resetPermissions()
            NSApplication.shared.terminate(nil)
        } catch {
            permissionResetError = error.localizedDescription
        }
    }

}

/// One permission row in the Settings pane. Tracks its own button frame so the shared
/// `PermissionGuidanceController` can anchor its drag-helper overlay near the Enable button
/// (mirroring the onboarding flow) instead of dumping the user into System Settings cold.
private struct SettingsPermissionRow: View {
    let permission: GhostypePermissionKind
    let description: String
    let granted: Bool
    let permissionGuidanceController: PermissionGuidanceController

    @State private var actionButtonFrame: CGRect = .zero

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                // The glyph comes from the permission model (the same source onboarding and the
                // permission reminder render), so the permission looks like one object everywhere.
                SettingsRowLabel(
                    title: permission.compactRowTitle,
                    description: description,
                    systemImage: permission.systemImageName
                )
                Spacer(minLength: 0)
                // Optional permissions reuse the required rows' styling and read as real permissions; the
                // "(Optional)" suffix in `compactRowTitle` is what marks them optional, not a separate
                // neutral "Off" state or "Enable" verb. The pane-level warning callout still fires for
                // required permissions only, so nothing here claims autocomplete is broken when just
                // Screen Recording is missing.
                HStack(spacing: 4) {
                    Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .accessibilityHidden(true)
                    Text(granted ? "Granted" : "Needs Access")
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(granted ? .green : .orange)

                if !granted {
                    Button("Grant Access") {
                        permissionGuidanceController.requestAccess(
                            for: permission,
                            sourceFrameInScreen: actionButtonFrame
                        )
                    }
                    .controlSize(.small)
                    .background(ScreenFrameReader(frameInScreen: $actionButtonFrame))
                }
            }

            // Version-aware steps, only while missing: a granted row stays a single line, and a
            // user re-granting after an update on macOS 27.3 sees the override flow (including
            // the full-access choice) instead of hunting for an Accessibility list that can no
            // longer grant this.
            if !granted {
                PermissionGrantStepsView(
                    guide: permission.grantGuide(
                        macOSVersion: .current,
                        appName: permissionGuidanceController.hostAppDisplayName
                    )
                )
            }
        }
    }
}
