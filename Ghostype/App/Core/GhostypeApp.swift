import SwiftUI

/// File overview:
/// Declares the SwiftUI app entry point and hosts the optional menu-bar scene that renders
/// Ghostype's compact status UI. Shared services are injected through `AppDelegate`.
///
/// `@main` marks the single process entry point for a Swift app.
@main
struct GhostypeApp: App {
    /// Bridges old-style AppKit lifecycle callbacks into a SwiftUI app.
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// Scene declarations cannot directly observe the delegate's nested settings object. This
    /// projection watches the same durable key so SwiftUI re-evaluates status-item insertion as
    /// soon as Settings changes it; the settings model remains the app-facing preference API.
    @AppStorage(SuggestionSettingsStore.menuBarIconVisibleDefaultsKey)
    private var isMenuBarIconVisible = true

    /// Defines the menu bar extra that surfaces Ghostype's runtime, focus, and suggestion state.
    var body: some Scene {
        MenuBarExtra(isInserted: menuBarIconVisibilityBinding) {
            MenuBarView(
                permissionManager: appDelegate.permissionManager,
                runtimeModel: appDelegate.runtimeModel,
                modelDownloadManager: appDelegate.modelDownloadManager,
                focusModel: appDelegate.focusModel,
                permissionGuidanceController: appDelegate.permissionGuidanceController,
                suggestionSettings: appDelegate.suggestionSettings,
                foundationModelAvailabilityService: appDelegate.foundationModelAvailabilityService,
                powerSourceMonitor: appDelegate.powerSourceMonitor,
                appUpdateManager: appDelegate.appUpdateManager,
                onOpenSettings: {
                    appDelegate.settingsCoordinator.showSettings()
                },
                onReportFeedback: {
                    // Reports belong with the project's own repository and releases.
                    guard let baseURL = ProjectLinks.issues else {
                        return
                    }
                    // Attach host details so the landing form can pre-fill the Environment block
                    // (Ghostype + macOS + hardware) and the user only has to write the actual report.
                    let url = DeviceInfo.snapshot().appending(to: baseURL)
                    NSWorkspace.shared.open(url)
                }
            )
        } label: {
            MenuBarStatusLabelView(
                dailyCompletionStats: appDelegate.dailyCompletionStats,
                suggestionSettings: appDelegate.suggestionSettings
            )
        }
        .menuBarExtraStyle(.window)
    }

    /// SwiftUI owns insertion/removal of the status item, while the settings model remains the
    /// single durable source of truth. The setter writes only through the model; `@AppStorage`
    /// observes the same `UserDefaults` key, so the getter and the scene re-evaluate off that one
    /// write instead of persisting the value twice (which could drift if model-side validation is
    /// ever added).
    private var menuBarIconVisibilityBinding: Binding<Bool> {
        Binding(
            get: { isMenuBarIconVisible },
            set: { appDelegate.suggestionSettings.setMenuBarIconVisible($0) }
        )
    }
}
