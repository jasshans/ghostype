import Combine
import Foundation
import Logging

/// File overview:
/// Publishes runtime bootstrap state and user-facing diagnostics for the menu bar and startup UI.
/// The manager does not talk to native llama.cpp APIs directly anymore; it delegates that work to
/// `LlamaRuntimeCore`, which keeps pointer ownership and generation serialization in a separate file.
///
/// `@MainActor` keeps the published state SwiftUI-friendly while the heavy inference work runs
/// inside `LlamaRuntimeCore`, a thread-safe class backed by Ghostype's C++ inference engine.
@MainActor
final class LlamaRuntimeManager: ObservableObject {
    @Published private(set) var state: RuntimeBootstrapState = .idle
    @Published private(set) var diagnostics = LlamaRuntimeDiagnostics()
    @Published private(set) var availableModels: [RuntimeModelOption] = []

    private let configuration: LlamaRuntimeConfiguration
    private let runtimeLocator: BundledRuntimeLocator
    private let core: LlamaRuntimeCore
    private var startupTask: Task<PreparedLlamaRuntime, Error>?
    private var startupModelFilename: String?
    private var cachedRuntime: PreparedLlamaRuntime?
    private var selectedModelFilename: String?
    /// Memoized filesystem resolution. `resolveSelectedRuntime()` walks the model directories,
    /// but its result depends only on `selectedModelFilename` and the discovered model set, both
    /// of which change solely via `refreshAvailableModels` / `configureSelectedModel` /
    /// `selectModel`. Caching it keeps a main-actor filesystem walk off the per-keystroke path;
    /// failures are never cached, so a failed resolve still retries the walk next time.
    private var resolvedRuntimeCache: (filename: String?, resolved: ResolvedLlamaRuntime)?
    /// The model whose load last failed. Its error is rethrown instead of loading the same file again
    /// on every prediction. A new model list or selection, an explicit `prepare`, or a minute (the
    /// cause can be passing, such as low memory) allows another try.
    private var failedLoad: FailedLoad?
    private struct FailedLoad {
        let modelFileURL: URL
        let error: LlamaRuntimeError
        let date = Date()
    }
    /// The most recent generate/prefill and its prompt, until it returns; see `beginOperation`.
    private var runningOperation: (id: UUID, prompt: String)?

    /// Read-only view of the model currently selected for autocomplete generation. Used by
    /// downstream observers (the performance metrics recorder) that want to label a recorded
    /// request with the actual GGUF filename, e.g. `Qwen3-0.6B-Q8_0.gguf`. Returns nil when no
    /// model has been configured yet.
    var currentModelFilename: String? {
        selectedModelFilename
    }

    convenience init() {
        var configuration = LlamaRuntimeConfiguration.default
        configuration.modelLoadingMode = LlamaModelLoadingMode.preferred(from: .standard)
        configuration.quantizedKVCacheEnabled = SpeedSettings.isQuantizedKVCacheEnabled(.standard)
        self.init(
            configuration: configuration,
            runtimeLocator: BundledRuntimeLocator()
        )
    }

    init(
        configuration: LlamaRuntimeConfiguration,
        runtimeLocator: BundledRuntimeLocator
    ) {
        self.configuration = configuration
        self.runtimeLocator = runtimeLocator
        core = LlamaRuntimeCore()
        refreshAvailableModels()
    }

    /// Re-scans local runtime directories for GGUF files and republishes discovered options.
    /// This is called after model downloads so selection UI updates without app restart.
    func refreshAvailableModels() {
        availableModels = runtimeLocator.availableModels(configuration: configuration)
        selectedModelFilename = normalizedModelFilename(selectedModelFilename)
        resolvedRuntimeCache = nil
        failedLoad = nil
        GhostypeLogger.runtime.info("Discovered \(self.availableModels.count) model(s)")
    }

    /// Records which discovered model should be loaded when preparation starts.
    /// This keeps persisted UI state separate from the runtime loading lifecycle.
    func configureSelectedModel(filename: String?) {
        selectedModelFilename = normalizedModelFilename(filename)
        resolvedRuntimeCache = nil
        failedLoad = nil
        GhostypeLogger.runtime.info("Configured selected model: \(self.selectedModelFilename ?? "none")")
    }

    /// Ensures the selected local model is resolved and prepared before any generation requests run.
    func prepare() async throws {
        failedLoad = nil
        _ = try await preparedRuntime()
    }

    /// Reloads the runtime in place with a newly selected local model.
    /// The manager instance stays alive; only the loaded model changes.
    func selectModel(filename: String) async throws {
        GhostypeLogger.runtime.info("Selecting model: \(filename)")
        guard let normalizedFilename = normalizedModelFilename(filename) else {
            let error = LlamaRuntimeError.unavailable(
                "The selected model \(filename) is unavailable.")
            diagnostics.lastError = error.localizedDescription
            throw error
        }

        selectedModelFilename = normalizedFilename
        resolvedRuntimeCache = nil
        failedLoad = nil

        if cachedRuntime?.resolvedRuntime.modelFileURL.lastPathComponent == normalizedFilename {
            return
        }

        startupTask?.cancel()
        startupTask = nil
        startupModelFilename = nil
        cachedRuntime = nil

        _ = try await preparedRuntime()
    }

    /// Forwards one generation request to the runtime core after ensuring preparation.
    /// `cachedPrefixBytes` marks where the caret text starts in the rendered prompt. It is used
    /// only for safe overflow trimming; actual KV reuse still validates the token prefix.
    func generate(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions
    ) async throws -> LlamaGenerationOutput {
        try await generate(
            prompt: prompt,
            cachedPrefixBytes: cachedPrefixBytes,
            options: options,
            onPartialRawText: nil
        )
    }

    /// Streaming variant: `onPartialRawText` is invoked from the decode thread with the cumulative
    /// raw completion after each sampled token; see `LlamaRuntimeGenerating`.
    func generate(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions,
        onPartialRawText: (@Sendable (String) -> Void)?
    ) async throws -> LlamaGenerationOutput {
        _ = try await preparedRuntime()

        let core = self.core
        let operationID = UUID()
        beginOperation(operationID, prompt: prompt)
        defer { endOperation(operationID) }
        do {
            // `Task.detached` does not inherit the caller's cancellation, so an outer cancel
            // would otherwise leave `core.generate` running to its full prediction budget while
            // holding `autocompleteLock`. The handler forwards the cancel signal, and the loop
            // inside `core.generate` polls `Task.isCancelled` between sampleNext calls.
            let task = Task.detached {
                try core.generate(
                    prompt: prompt,
                    cachedPrefixBytes: cachedPrefixBytes,
                    options: options,
                    operationID: operationID,
                    onPartialRawText: onPartialRawText
                )
            }
            return try await withTaskCancellationHandler {
                // `core.generate` cooperates with cancellation by returning the partial buffer it
                // accumulated instead of throwing, which is the right behavior for the inference
                // layer (the abort target must clear and the lock must release on the way out;
                // cache restoration waits until the next request's prefix is known).
                // The manager surfaces the cancellation as a thrown `CancellationError` so the
                // `catch` below stays reachable and so callers see the same vocabulary as a
                // throwing path. The outer task is the one that was cancelled (that is why
                // `onCancel` ran), so `Task.checkCancellation()` throws here.
                let partial = try await task.value
                try Task.checkCancellation()
                return partial
            } onCancel: {
                // Stops sampling at the next token, and nothing else. A keystroke supersedes this
                // request, but its prompt shares all but the last few tokens with the next one, so
                // the prompt decode is left to finish and is reused (~50ms) by the next request.
                // Aborting it natively destroyed the KV sequence: on hybrid models (Bonsai, Qwen3.5)
                // a cold prompt could then only ever be rebuilt during a typing pause, which is why
                // suggestions appeared mostly when the user stopped. Field changes still abort
                // everything through `resetPromptCache`.
                task.cancel()
            }
        } catch is CancellationError {
            GhostypeLogger.runtime.debug("Generation cancelled")
            throw LlamaRuntimeError.cancelled
        } catch let error as LlamaRuntimeError {
            GhostypeLogger.runtime.error("Generation runtime error: \(error.localizedDescription)")
            diagnostics.lastError = error.localizedDescription
            throw error
        } catch {
            GhostypeLogger.runtime.error("Generation failed: \(error.localizedDescription)")
            let runtimeError = LlamaRuntimeError.generationFailed(error.localizedDescription)
            diagnostics.lastError = runtimeError.localizedDescription
            throw runtimeError
        }
    }

    /// Records the request whose prompt is about to be decoded. A superseded request's decode is
    /// normally left to finish because the next request reuses it; when this prompt diverges from
    /// it early, that decode is aborted at its next batch instead of making this request wait for
    /// work it cannot reuse (see `StalePromptDecodePolicy`).
    private func beginOperation(_ operationID: UUID, prompt: String) {
        if let running = runningOperation,
           StalePromptDecodePolicy.shouldAbort(running: running.prompt, next: prompt) {
            core.abortInFlightGeneration(operationID: running.id)
        }
        runningOperation = (operationID, prompt)
    }

    private func endOperation(_ operationID: UUID) {
        if runningOperation?.id == operationID { runningOperation = nil }
    }

    /// Clears the native prompt KV cache without unloading the model.
    func resetPromptCache() async {
        // The editing context changed, so in-flight work is never reused: stop it first, or the
        // reset (which needs the cache lock) would wait out a whole stale prompt decode.
        core.abortActiveOperation()
        // The abort lands between prompt batches, so the lock can still be held for one batch
        // (100-300 ms cold): wait for it off the main actor. Callers await this as their barrier.
        let core = self.core
        await Task.detached(priority: .userInitiated) { core.resetPromptCache() }.value
    }

    /// Decodes `prompt` into the native prompt cache without sampling (the llama half of
    /// prewarm-on-focus). Best-effort by contract: cancellation is silent and failures only log,
    /// because a missed warmup just means the next generate pays the cold prefill it would have
    /// paid anyway. Errors are deliberately kept out of `diagnostics.lastError`.
    func prefill(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions
    ) async throws {
        _ = try await preparedRuntime()

        let core = self.core
        let operationID = UUID()
        beginOperation(operationID, prompt: prompt)
        defer { endOperation(operationID) }
        let task = Task.detached {
            try core.prefill(
                prompt: prompt,
                cachedPrefixBytes: cachedPrefixBytes,
                options: options,
                operationID: operationID
            )
        }
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: {
            // As in `generate`: the warmup's prompt decode is exactly what the superseding request
            // reuses, so it finishes instead of being aborted.
            task.cancel()
        }
    }

    /// Cancels any retained prepared runtime and releases backend resources.
    /// Shutdown runs on a detached thread so it does not block the main actor.
    func stop() {
        GhostypeLogger.runtime.info("Runtime stop requested")
        prepareForStop()
        Task.detached { [core] in
            core.shutdown()
        }
    }

    /// Synchronously releases the llama runtime on the current thread, bounded by `timeoutSeconds`.
    /// This is the termination-time path: C++ static destructors during `exit()` tear down the Metal
    /// device, so llama contexts must be released first to avoid `ggml_metal_rsets_free`. Returning
    /// quickly also keeps macOS's "Quit & Reopen" TCC handshake working after a permission grant —
    /// the previous `.terminateLater` approach delayed exit long enough that the relaunched process
    /// never picked up the new permission.
    func shutdownSync(timeoutSeconds: TimeInterval) {
        prepareForStop()
        core.shutdown(timeoutSeconds: timeoutSeconds)
    }

    private func prepareForStop() {
        startupTask?.cancel()
        startupTask = nil
        startupModelFilename = nil
        cachedRuntime = nil
        failedLoad = nil

        diagnostics.lastLoadStatus = "Stopped"
        state = .idle
    }

    /// Returns cached runtime metadata when available or performs one full preparation flow otherwise.
    private func preparedRuntime() async throws -> PreparedLlamaRuntime {
        let resolvedRuntime = try cachedResolution()
        let requestedModelFilename = resolvedRuntime.modelFileURL.lastPathComponent

        if let cachedRuntime,
            cachedRuntime.resolvedRuntime.modelFileURL == resolvedRuntime.modelFileURL {
            GhostypeLogger.runtime.trace("Using cached runtime for \(requestedModelFilename)")
            return cachedRuntime
        }
        if let failedLoad, failedLoad.modelFileURL == resolvedRuntime.modelFileURL,
           Date().timeIntervalSince(failedLoad.date) < 60 {
            throw failedLoad.error
        }

        // Deduplicate concurrent prepare calls for the same selected model, but cancel and
        // replace the task if the requested model changed while startup was already in flight.
        if let startupTask {
            if startupModelFilename == requestedModelFilename {
                GhostypeLogger.runtime.debug("Reusing in-flight startup for \(requestedModelFilename)")
                return try await awaitPreparedRuntime(startupTask, modelFileURL: resolvedRuntime.modelFileURL)
            }

            GhostypeLogger.runtime.info("Model changed to \(requestedModelFilename), cancelling previous startup")
            startupTask.cancel()
            self.startupTask = nil
            startupModelFilename = nil
        }

        cachedRuntime = nil

        state = .starting("Initializing the in-process llama runtime.")
        diagnostics.lastError = nil
        diagnostics.lastLoadStatus = "Starting"
        diagnostics.modelFilePath = resolvedRuntime.modelFileURL.path
        let startupTask = Task.detached { [core, configuration] in
            try core.prepare(
                resolvedRuntime: resolvedRuntime,
                configuration: configuration
            )
        }
        self.startupTask = startupTask
        startupModelFilename = requestedModelFilename
        GhostypeLogger.runtime.info("Loading \(resolvedRuntime.modelDisplayName) into memory")
        state = .loading("Loading \(resolvedRuntime.modelDisplayName) into memory.")

        return try await awaitPreparedRuntime(startupTask, modelFileURL: resolvedRuntime.modelFileURL)
    }

    /// Resolves either the explicitly selected model or the default preferred model order.
    private func resolveSelectedRuntime() throws -> ResolvedLlamaRuntime {
        do {
            return try runtimeLocator.resolve(
                configuration: configuration,
                selectedModelFilename: selectedModelFilename
            )
        } catch {
            let runtimeError = LlamaRuntimeError.unavailable(error.localizedDescription)
            diagnostics.lastError = runtimeError.localizedDescription
            diagnostics.lastLoadStatus = "Failed"
            state = .failed(runtimeError.localizedDescription)
            throw runtimeError
        }
    }

    /// Filesystem resolution with memoization (see `resolvedRuntimeCache`).
    private func cachedResolution() throws -> ResolvedLlamaRuntime {
        if let cache = resolvedRuntimeCache, cache.filename == selectedModelFilename {
            return cache.resolved
        }
        let resolved = try resolveSelectedRuntime()
        resolvedRuntimeCache = (selectedModelFilename, resolved)
        return resolved
    }

    /// Validates the chosen filename against discovered local models and falls back to the first
    /// available option when the caller passes `nil` or a missing filename.
    private func normalizedModelFilename(_ filename: String?) -> String? {
        guard !availableModels.isEmpty else {
            return nil
        }

        guard let filename else {
            return availableModels.first?.filename
        }

        if availableModels.contains(where: { $0.filename == filename }) {
            return filename
        }

        return availableModels.first?.filename
    }

    /// Awaits the prepared runtime task and applies the published diagnostics on success.
    private func awaitPreparedRuntime(
        _ startupTask: Task<PreparedLlamaRuntime, Error>,
        modelFileURL: URL
    ) async throws -> PreparedLlamaRuntime {
        let outcome = await startupTask.result
        // A stop or a newer startup replaced this one while the (uncancellable, synchronous) load
        // ran: its result must not publish `.ready` or clear the newer task. The core serializes
        // load and unload, so the replaced model is released by whoever superseded it.
        guard self.startupTask == startupTask else {
            // Two requests can wait for one load. The first to resume publishes it and clears the
            // task; the load succeeded for the second one too.
            if let prepared = try? outcome.get(), let cachedRuntime,
               cachedRuntime.resolvedRuntime.modelFileURL == prepared.resolvedRuntime.modelFileURL {
                return cachedRuntime
            }
            throw LlamaRuntimeError.cancelled
        }
        do {
            // `get()` rethrows if startup failed; the manager converts those failures into
            // user-facing bootstrap state below.
            let preparedRuntime = try outcome.get()
            cachedRuntime = preparedRuntime
            apply(preparedRuntime)
            self.startupTask = nil
            startupModelFilename = nil
            return preparedRuntime
        } catch is CancellationError {
            self.startupTask = nil
            startupModelFilename = nil
            throw LlamaRuntimeError.cancelled
        } catch let error as LlamaRuntimeError {
            self.startupTask = nil
            startupModelFilename = nil
            failedLoad = FailedLoad(modelFileURL: modelFileURL, error: error)
            diagnostics.lastError = error.localizedDescription
            diagnostics.lastLoadStatus = "Failed"
            state = .failed(error.localizedDescription)
            throw error
        } catch {
            self.startupTask = nil
            startupModelFilename = nil
            let runtimeError = LlamaRuntimeError.unavailable(error.localizedDescription)
            failedLoad = FailedLoad(modelFileURL: modelFileURL, error: runtimeError)
            diagnostics.lastError = runtimeError.localizedDescription
            diagnostics.lastLoadStatus = "Failed"
            state = .failed(runtimeError.localizedDescription)
            throw runtimeError
        }
    }

    /// Copies prepared runtime metadata into published diagnostics for the menu and startup UI.
    private func apply(_ preparedRuntime: PreparedLlamaRuntime) {
        let model = preparedRuntime.resolvedRuntime.modelDisplayName
        let ctx = preparedRuntime.contextWindowTokens
        GhostypeLogger.runtime.info(
            "Runtime ready: model=\(model) ctx=\(ctx) threads=\(preparedRuntime.threadCount) gpu=\(preparedRuntime.gpuLayerCount)"
        )
        diagnostics.runtimeDirectoryPath = preparedRuntime.resolvedRuntime.runtimeDirectoryURL.path
        diagnostics.modelFilePath = preparedRuntime.resolvedRuntime.modelFileURL.path
        diagnostics.backendName = preparedRuntime.backendName
        diagnostics.contextWindowTokens = preparedRuntime.contextWindowTokens
        diagnostics.batchSize = preparedRuntime.batchSize
        diagnostics.threadCount = preparedRuntime.threadCount
        diagnostics.gpuLayerCount = preparedRuntime.gpuLayerCount
        diagnostics.lastLoadStatus = "Loaded"
        diagnostics.lastError = nil

        state = .ready("Loaded \(preparedRuntime.resolvedRuntime.modelDisplayName) in-process.")
    }
}

extension LlamaRuntimeManager: LlamaRuntimeGenerating {}
