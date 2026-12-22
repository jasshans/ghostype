import AppKit
import Combine
import LaunchAtLogin
import Logging

/// File overview:
/// Starts the long-lived services that power permissions, focus tracking, suggestion generation,
/// overlay rendering, acceptance, and app updates. Dependency construction now lives in
/// `GhostypeAppEnvironment`, while `AppDelegate` focuses on lifecycle wiring and cross-subsystem
/// subscriptions.
///
/// In React terms, this is the top-level container that owns the long-lived stores/services.
/// SwiftUI renders views from these objects, but the view layer does not create or own them.
///
/// App lifecycle callbacks happen on the main thread; marking this type clarifies actor expectations.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let permissionManager: PermissionManager
    let runtimeModel: RuntimeBootstrapModel
    let modelDownloadManager: ModelDownloadManager
    let focusModel: FocusTrackingModel
    let inputMonitor: InputMonitor
    let appUpdateManager: AppUpdateManager
    let permissionGuidanceController: PermissionGuidanceController
    let suggestionSettings: SuggestionSettingsModel
    let foundationModelAvailabilityService: FoundationModelAvailabilityService
    let powerSourceMonitor: PowerSourceMonitor
    let suggestionCoordinator: SuggestionCoordinator
    let dailyCompletionStats: DailyCompletionStats
    let inlineCommandCoordinator: InlineCommandCoordinator
    let welcomeCoordinator: WelcomeCoordinator
    let settingsCoordinator: SettingsCoordinator

    private let activationIndicatorController: ActivationIndicatorController
    private let focusDebugOverlayController: FocusDebugOverlayController?
    /// Retained for the app's lifetime because the environment owns its own `cancellables` (the only
    /// subscriptions wiring the focus-poll-interval setting and the global-toggle hotkey rebind to the
    /// runtime). If the environment deallocated when `init` returned, those subscriptions would be
    /// cancelled and both settings would silently stop working until the next relaunch.
    private let environment: GhostypeAppEnvironment
    private var cancellables = Set<AnyCancellable>()
    private var didStartServices = false

    override init() {
        LegacyPreferenceMigration.migrateIfNeeded()
        GhostypeLogger.bootstrap()

        // Build the dependency graph once up front so every scene/view observes the same
        // long-lived objects for the entire app session.
        let environment = GhostypeAppEnvironment()
        self.environment = environment
        permissionManager = environment.permissionManager
        runtimeModel = environment.runtimeModel
        modelDownloadManager = environment.modelDownloadManager
        focusModel = environment.focusModel
        inputMonitor = environment.inputMonitor
        appUpdateManager = environment.appUpdateManager
        permissionGuidanceController = environment.permissionGuidanceController
        suggestionSettings = environment.suggestionSettings
        foundationModelAvailabilityService = environment.foundationModelAvailabilityService
        powerSourceMonitor = environment.powerSourceMonitor
        suggestionCoordinator = environment.suggestionCoordinator
        dailyCompletionStats = environment.dailyCompletionStats
        inlineCommandCoordinator = environment.inlineCommandCoordinator
        welcomeCoordinator = environment.welcomeCoordinator
        settingsCoordinator = environment.settingsCoordinator
        activationIndicatorController = environment.activationIndicatorController
        focusDebugOverlayController = environment.focusDebugOverlayController
        super.init()

        // These closures bridge events across subsystems without forcing those subsystems
        // to know about each other directly.
        runtimeModel.onWillReloadModel = { [weak suggestionCoordinator] in
            suggestionCoordinator?.prepareForRuntimeModelSwitch()
        }

        modelDownloadManager.onModelDirectoryChanged = { [weak self] in
            self?.handleModelDirectoryChange()
        }

        // Combine subscriptions keep the app's long-lived services in sync as permission and
        // focus state changes over time.
        permissionManager.$inputMonitoringGranted
            // `@Published` emits in willSet; deliver after the store so the handler reads the new value.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.inputMonitor.refresh()
            }
            .store(in: &cancellables)

        // The engine and the two fallback switches decide whether the local model stays loaded.
        // The publisher carries the decision computed from the emitted values: `@Published` emits
        // before the property changes, so reading `suggestionSettings` here would act on the old
        // settings. `dropFirst` skips the replayed current value; launch applies it explicitly.
        suggestionSettings.localRuntimeResidencyPublisher
            .dropFirst()
            .sink { [weak self] keepsModelLoaded in
                self?.applyRuntimeResidency(keepsModelLoaded: keepsModelLoaded)
            }
            .store(in: &cancellables)

        focusModel.$snapshot
            .sink { [weak self] snapshot in
                self?.updateActivationIndicator(for: snapshot)
                self?.focusDebugOverlayController?.update(for: snapshot)
            }
            .store(in: &cancellables)

        // Focus may stay on the same field while a menu action pauses or resumes Ghostype. React to
        // settings snapshots too so the field-edge indicator cannot remain visible during a pause.
        suggestionSettings.snapshotPublisher
            .dropFirst()
            .sink { [weak self] settings in
                guard let self else { return }
                self.updateActivationIndicator(for: self.focusModel.snapshot, settings: settings)
            }
            .store(in: &cancellables)

        if let focusDebugOverlayController {
            // @Published emits its new value before the property itself changes. Use `enabled`
            // directly so the panels respond immediately, including the initial stored value.
            suggestionSettings.$showDevelopmentDebugOverlays
                .removeDuplicates()
                .sink { [weak self, weak focusDebugOverlayController] enabled in
                    guard let self, let focusDebugOverlayController else { return }
                    focusDebugOverlayController.setEnabled(enabled)
                    self.focusModel.setPollingDiagnosticsEnabled(focusDebugOverlayController.isEnabled)
                    if focusDebugOverlayController.isEnabled {
                        focusDebugOverlayController.update(for: self.focusModel.snapshot)
                        focusDebugOverlayController.updateVisualContext(
                            status: self.suggestionCoordinator.visualContextStatus,
                            excerpt: self.suggestionCoordinator.latestVisualContextText
                        )
                    }
                }
                .store(in: &cancellables)

            focusModel.$latestPollEvent
                .compactMap { $0 }
                .sink { [weak focusDebugOverlayController] pollEvent in
                    focusDebugOverlayController?.updateFocusPolling(event: pollEvent)
                }
                .store(in: &cancellables)
        }

        suggestionCoordinator.$visualContextStatus
            .combineLatest(suggestionCoordinator.$latestVisualContextText)
            .sink { [weak self] status, excerpt in
                self?.focusDebugOverlayController?.updateVisualContext(
                    status: status,
                    excerpt: excerpt
                )
            }
            .store(in: &cancellables)

    }

    /// Starts runtime and polling services once AppKit reports that app launch finished.
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningUnderXCTest else {
            GhostypeLogger.app.info("Unit test host detected; skipping production service startup")
            return
        }

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        GhostypeLogger.app.info(
            "Ghostype \(version) (build \(build)) launching on macOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
        )
        applyLaunchAtLoginDefaultIfNeeded()
        // The web fonts under `Resources/Fonts` (Inter, Lato, Roboto, ...) are what Slack, Notion,
        // Gmail and most web apps name for their text. Registered for this process only, a page
        // naming one resolves to the real face (`GhostFontResolver.font(family:)`) instead of the
        // scaled system stand-in it takes for a face this Mac lacks. A face already installed is
        // left alone (see `registerTextFaces`). Off the main actor: a dozen files, parsed once.
        if let resources = Bundle.main.resourceURL {
            Task.detached(priority: .userInitiated) {
                _ = HostBundledFontRegistry.registerTextFaces(under: resources)
            }
        }
        startRuntimeIfPreferredEngineRequiresIt()
        focusModel.start()
        inputMonitor.start()
        appUpdateManager.start()
        suggestionCoordinator.start()
        inlineCommandCoordinator.start()
        welcomeCoordinator.presentIfNeeded()
        // The first permission read happens off the main thread; await it so the reminder
        // decision sees true grant state instead of the conservative pre-refresh defaults
        // (which would spuriously prompt an established, fully-granted user).
        Task { [weak self] in
            await self?.permissionManager.initialRefresh.value
            self?.welcomeCoordinator.presentPermissionReminderIfNeeded()
        }
        didStartServices = true
        GhostypeLogger.app.info("All services started")

        // A manual cold launch must remain recoverable after the user hides the only status item.
        // Login-item launches stay silent so hiding the icon does not make Settings appear after
        // every sign-in. The development argument deliberately overrides both policies.
        let wasSettingsExplicitlyRequested =
            ProcessInfo.processInfo.arguments.contains("-ghostype-open-settings")
        let shouldShowSettings = MenuBarRecoveryPolicy.shouldShowSettingsOnColdLaunch(
            isMenuBarIconVisible: suggestionSettings.isMenuBarIconVisible,
            wasLaunchedAtLogin: LaunchAtLogin.wasLaunchedAtLogin,
            wasSettingsExplicitlyRequested: wasSettingsExplicitlyRequested
        )
        if shouldShowSettings {
            if !suggestionSettings.isMenuBarIconVisible && !wasSettingsExplicitlyRequested {
                GhostypeLogger.app.info(
                    "Opening Settings because Ghostype launched with its menu bar icon hidden"
                )
            }
            settingsCoordinator.showSettings()
        }
    }

    /// Launch Services sends a reopen event when the user opens Ghostype while this accessory app is
    /// already running. When the status item is hidden, Settings is the app's only visible recovery
    /// surface, so reopening must reveal it instead of leaving the user with no apparent response.
    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if MenuBarRecoveryPolicy.shouldLetAppKitHandleReopen(
            isMenuBarIconVisible: suggestionSettings.isMenuBarIconVisible,
            hasVisibleWindows: flag,
            isSettingsWindowOpen: settingsCoordinator.isSettingsWindowOpen
        ) {
            // Let AppKit activate the app and bring the existing Settings window forward.
            return true
        }

        GhostypeLogger.app.info("Opening Settings because Ghostype was reopened with its menu bar icon hidden")
        settingsCoordinator.showSettings()
        return false
    }

    /// One-time default: enable Open at Login for every user (new and existing) the first time this
    /// build runs. The applied-flag persists the decision so any later opt-out the user makes is
    /// respected on subsequent launches and we only ever flip the toggle once per user.
    private func applyLaunchAtLoginDefaultIfNeeded() {
        let appliedKey = "ghostypeLaunchAtLoginDefaultApplied"
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: appliedKey) else { return }
        LaunchAtLogin.isEnabled = true
        defaults.set(true, forKey: appliedKey)
        GhostypeLogger.app.info("Applied default Open at Login = true (one-time)")
    }

    /// Synchronously releases native runtime resources before AppKit calls `exit()`.
    ///
    /// `exit()` runs C++ static destructors that tear down the Metal device. If llama contexts
    /// are still live at that point, `ggml_metal_rsets_free` aborts. We MUST release them first
    /// — but we cannot use `.terminateLater` to do it: a deferred reply leaves the app alive
    /// long enough that macOS's "Quit & Reopen" TCC handshake (after a permission grant) does
    /// not propagate the new grant to the relaunched process, leaving users stuck on the
    /// permission reminder forever.
    ///
    /// The compromise: stop new work synchronously, then call `shutdownSync` which blocks up to
    /// ~1.5s for in-flight `generate()` calls to drain before forcing `engine.unloadModel()`.
    /// In the common case (no autocomplete mid-flight) this returns in milliseconds. If a
    /// generation is genuinely stuck, we accept the small risk of the original ggml crash over
    /// the larger UX bug of a broken permission flow.
    func applicationWillTerminate(_ notification: Notification) {
        guard didStartServices else {
            return
        }

        GhostypeLogger.app.info("Ghostype terminating, releasing services")
        activationIndicatorController.hide(reason: "Activation indicator hidden because Ghostype is terminating.")
        focusDebugOverlayController?.hide()
        suggestionCoordinator.stop()
        // Write the field being typed in now; the debounced background save may not have run yet.
        environment.typingHistoryStore.flush()
        // Same for suggestion memory: the debounced batch may still be pending.
        environment.memoryRecorder.flush()
        inlineCommandCoordinator.stop()
        inputMonitor.stop()
        focusModel.stop()

        runtimeModel.shutdownSync(timeoutSeconds: 1.5)
    }

    /// Feeds one focus poll to the field icon: whether it may show (global enable, pause, per-app
    /// disable, the user's indicator toggle), whether the field is supported, and the caret's line.
    /// The icon itself rides out transient unsupported reads (see `FieldIndicatorVisibility`).
    private func updateActivationIndicator(
        for snapshot: FocusSnapshot,
        settings: SuggestionSettingsSnapshot? = nil
    ) {
        let settings = settings ?? suggestionSettings.snapshot
        let isEnabled = suggestionSettings.showIndicator
            && settings.isGloballyEnabled
            && !settings.isTemporarilyPaused
            && !settings.disabledAppBundleIdentifiers.contains(snapshot.bundleIdentifier ?? "")
        let context = snapshot.context
        var isSupported = false
        if case .supported = snapshot.capability, context != nil {
            isSupported = true
        }
        let line = context.flatMap {
            FieldIndicatorPlacement.lineAnchor(
                caretRect: $0.caretRect,
                caretIsEstimated: $0.caretQuality == .estimated,
                hostLineRect: $0.hostTextMetrics?.lineRect,
                contentLeft: $0.observedContentEdges?.leftX,
                fieldFrame: $0.elementFrameRect ?? $0.inputFrameRect
            )
        }
        activationIndicatorController.update(
            isEnabled: isEnabled,
            isSupported: isSupported,
            bundleIdentifier: snapshot.bundleIdentifier,
            line: line
        )
    }

    /// Warm the local runtime only when the user is actually on a local engine path, or chose to keep
    /// the Apple Intelligence fallback model ready. This avoids noisy startup failures and wasted
    /// work for everyone else. Safe to call outside a `@Published` sink, where settings are current.
    private func startRuntimeIfPreferredEngineRequiresIt() {
        applyRuntimeResidency(keepsModelLoaded: suggestionSettings.keepsLocalRuntimeLoaded)
    }

    /// Starts or stops the runtime for a decision from `LocalRuntimeResidencyPolicy`.
    private func applyRuntimeResidency(keepsModelLoaded: Bool) {
        if keepsModelLoaded {
            runtimeModel.startIfNeeded()
        } else {
            // Switching away must release Metal buffers and the mapped GGUF. Otherwise an Ollama
            // user still pays the duplicate memory cost the external endpoint is meant to avoid, and
            // an Apple Intelligence user keeps a model they asked not to keep loaded.
            runtimeModel.stop()
        }
    }

    /// Model availability can change after downloads or manual file drops. Re-scan first, then
    /// warm the runtime only if the current engine choice needs it.
    private func handleModelDirectoryChange() {
        runtimeModel.refreshAvailableModels()
        guard !runtimeModel.availableModels.isEmpty else {
            // The last model was deleted; its mapped file would keep the disk space and memory.
            runtimeModel.stop()
            return
        }
        startRuntimeIfPreferredEngineRequiresIt()
    }

    /// Xcode's app-hosted unit tests launch the real menu-bar app binary before loading the test
    /// bundle. Those tests instantiate focused services directly, so starting global taps, focus
    /// polling, update checks, and the llama runtime in the host process only adds side effects and can
    /// crash before a test assertion runs. The environment variable is supplied by XCTest only.
    private static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }
}
