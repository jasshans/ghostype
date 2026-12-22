import Combine
import Foundation
import Logging

/// File overview:
/// Owns app-facing runtime lifecycle state and republishes diagnostics from the in-process
/// llama runtime. SwiftUI views depend on this type instead of performing bootstrap directly.
///
/// Keeps process lifecycle separate from SwiftUI view lifecycle.
@MainActor
final class RuntimeBootstrapModel: ObservableObject {
    /// `@Published` automatically notifies SwiftUI views when these values change.
    @Published private(set) var state: RuntimeBootstrapState
    @Published private(set) var diagnostics: LlamaRuntimeDiagnostics
    @Published private(set) var availableModels: [RuntimeModelOption]
    @Published private(set) var selectedModelFilename: String?

    private let runtimeManager: LlamaRuntimeManager
    private let userDefaults: UserDefaults
    private var cancellables = Set<AnyCancellable>()
    private var runtimeTask: Task<Void, Never>?
    private var runtimeTaskID = 0
    /// The model to select once a re-scan finds it; see `selectModelWhenInstalled`.
    private var pendingModelFilename: String?

    /// Called immediately before the runtime begins switching models so suggestion state can reset.
    var onWillReloadModel: (() -> Void)?

    private static let selectedModelDefaultsKey = "ghostypeSelectedModelFilename"

    init(
        runtimeManager: LlamaRuntimeManager,
        userDefaults: UserDefaults = .standard
    ) {
        self.runtimeManager = runtimeManager
        self.userDefaults = userDefaults
        state = runtimeManager.state
        diagnostics = runtimeManager.diagnostics
        availableModels = runtimeManager.availableModels
        let persistedFilename = userDefaults.string(forKey: Self.selectedModelDefaultsKey)
        let initialSelection = RuntimeBootstrapModel.initialSelectedModelFilename(
            persistedFilename,
            availableModels: runtimeManager.availableModels
        )
        selectedModelFilename = initialSelection
        persistSelectedModelFilename(initialSelection)
        runtimeManager.configureSelectedModel(filename: initialSelection)

        // `sink` subscribes to publisher updates; storing cancellables keeps subscriptions alive.
        runtimeManager.$state
            .sink { [weak self] state in
                self?.state = state
            }
            .store(in: &cancellables)

        runtimeManager.$diagnostics
            .sink { [weak self] diagnostics in
                self?.diagnostics = diagnostics
            }
            .store(in: &cancellables)

        runtimeManager.$availableModels
            .sink { [weak self] availableModels in
                self?.applyAvailableModels(availableModels)
            }
            .store(in: &cancellables)
    }

    /// Triggers a fresh scan of local model files after downloads complete.
    func refreshAvailableModels() {
        runtimeManager.refreshAvailableModels()
        // After the re-scan, not in the `$availableModels` sink: that one runs before the manager
        // stores the new list, and the manager would reject a filename it does not know yet.
        if let pendingModelFilename, availableModels.contains(where: { $0.filename == pendingModelFilename }) {
            selectModelWithoutLoading(pendingModelFilename)
        }
    }

    /// Selects a model now if it is installed, otherwise as soon as its download lands, which can be
    /// long after the window that started it closed. Any other pick in between replaces it, and nil
    /// drops it.
    func selectModelWhenInstalled(_ filename: String?) {
        pendingModelFilename = filename
        guard let filename, availableModels.contains(where: { $0.filename == filename }) else { return }
        Task { await selectModel(filename) }
    }

    /// Starts runtime preparation exactly once and keeps duplicate launch attempts idempotent.
    /// Idempotent bootstrap ensures only one launch flow is active.
    func startIfNeeded() {
        guard runtimeTask == nil, !availableModels.isEmpty else {
            return
        }

        runRuntimeTask { [runtimeManager] in
            do {
                try await runtimeManager.prepare()
            } catch {
                GhostypeLogger.runtime.error("Runtime startup failed: \(error.localizedDescription)")
            }
        }
    }

    /// Runs runtime work as the current task, replacing any earlier one. A replaced task that ends
    /// late must not clear its successor.
    @discardableResult
    private func runRuntimeTask(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        runtimeTaskID &+= 1
        let id = runtimeTaskID
        runtimeTask?.cancel()
        let task = Task { [weak self] in
            await work()
            if self?.runtimeTaskID == id { self?.runtimeTask = nil }
        }
        runtimeTask = task
        return task
    }

    /// Persists the user's chosen model and reloads the existing runtime manager in place.
    /// Keeping one runtime owner avoids rebuilding the app dependency graph on every switch.
    func selectModel(_ filename: String) async {
        guard availableModels.contains(where: { $0.filename == filename }) else {
            return
        }
        pendingModelFilename = nil

        // `modelFilePath` names the model that is loaded or loading, which `selectModelWithoutLoading`
        // can leave behind the selection.
        let isLoadedOrLoading = diagnostics.modelFilePath.map { ($0 as NSString).lastPathComponent } == filename
            && (state.isReady || runtimeTask != nil)
        if selectedModelFilename == filename, isLoadedOrLoading {
            return
        }

        selectedModelFilename = filename
        persistSelectedModelFilename(filename)
        onWillReloadModel?()

        await runRuntimeTask { [runtimeManager] in
            do {
                try await runtimeManager.selectModel(filename: filename)
            } catch {
                GhostypeLogger.runtime.error("Runtime model switch failed: \(error.localizedDescription)")
            }
        }.value
    }

    /// Persists the user's chosen model without loading it. `selectModel` would load the GGUF right
    /// away, which is wrong while the runtime is meant to stay unloaded, as with the Apple
    /// Intelligence fallback picker when "Keep Fallback Model Loaded" is off. The runtime manager
    /// resolves the selection on every prepare, so the next on-demand fallback or engine switch
    /// loads this model, replacing any model a previous fallback left loaded.
    func selectModelWithoutLoading(_ filename: String) {
        guard availableModels.contains(where: { $0.filename == filename }) else { return }
        pendingModelFilename = nil
        guard selectedModelFilename != filename else { return }

        selectedModelFilename = filename
        persistSelectedModelFilename(filename)
        // Signal the switch even though nothing loads yet: a model an earlier fallback loaded may
        // still be generating or showing a suggestion, and the next request runs on the new model.
        // Clearing that state now matches `selectModel`, so no completion from the old model is
        // left on screen to accept.
        onWillReloadModel?()
        runtimeManager.configureSelectedModel(filename: filename)
    }

    /// Cancels pending startup work and forwards shutdown to the underlying runtime manager.
    func stop() {
        runtimeTask?.cancel()
        runtimeTask = nil
        runtimeManager.stop()
    }

    /// Synchronously releases the runtime on the calling thread, bounded by `timeoutSeconds`.
    /// Used by `applicationWillTerminate` so llama Metal resources are torn down before `exit()`
    /// runs C++ static destructors. See `LlamaRuntimeManager.shutdownSync` for rationale.
    func shutdownSync(timeoutSeconds: TimeInterval) {
        runtimeTask?.cancel()
        runtimeTask = nil
        runtimeManager.shutdownSync(timeoutSeconds: timeoutSeconds)
    }

    /// Returns the selected model when present, otherwise falls back to the first discovered option.
    private static func initialSelectedModelFilename(
        _ persistedFilename: String?,
        availableModels: [RuntimeModelOption]
    ) -> String? {
        guard !availableModels.isEmpty else {
            return nil
        }

        if let persistedFilename,
           availableModels.contains(where: { $0.filename == persistedFilename }) {
            return persistedFilename
        }

        return availableModels.first?.filename
    }

    /// Stores the last chosen runtime model so the next launch reuses the same selection.
    private func persistSelectedModelFilename(_ filename: String?) {
        userDefaults.set(filename, forKey: Self.selectedModelDefaultsKey)
    }

    /// Reconciles persisted/current selection with the newest discovered model list.
    private func applyAvailableModels(_ availableModels: [RuntimeModelOption]) {
        self.availableModels = availableModels

        let persistedFilename = userDefaults.string(forKey: Self.selectedModelDefaultsKey)
        let resolvedSelection = RuntimeBootstrapModel.resolvedSelectedModelFilename(
            currentSelection: selectedModelFilename,
            persistedSelection: persistedFilename,
            availableModels: availableModels
        )

        selectedModelFilename = resolvedSelection
        persistSelectedModelFilename(resolvedSelection)
        runtimeManager.configureSelectedModel(filename: resolvedSelection)
    }

    private static func resolvedSelectedModelFilename(
        currentSelection: String?,
        persistedSelection: String?,
        availableModels: [RuntimeModelOption]
    ) -> String? {
        guard !availableModels.isEmpty else {
            return nil
        }

        if let currentSelection,
           availableModels.contains(where: { $0.filename == currentSelection }) {
            return currentSelection
        }

        if let persistedSelection,
           availableModels.contains(where: { $0.filename == persistedSelection }) {
            return persistedSelection
        }

        return availableModels.first?.filename
    }
}
