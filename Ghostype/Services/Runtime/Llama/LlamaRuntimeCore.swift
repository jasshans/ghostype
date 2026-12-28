import Foundation
import Logging
import GhostypeInference

/// File overview:
/// Owns the C++ inference engine and manages the autocomplete KV cache lifecycle. This is the
/// lowest-level runtime boundary in the app: it loads the GGUF model, owns Ghostype's single
/// autocomplete sequence, tokenizes prompts, samples continuations, and frees native resources on
/// shutdown.
///
/// The engine serializes its one mutable llama context internally. This class is `@unchecked
/// Sendable` rather than an `actor` so native work can execute away from MainActor.
/// `autocompleteLock` serializes autocomplete-specific KV-cache state, while a separate
/// `lifecycleCondition` prevents `shutdown()` from ever unloading the model during generation.

/// Immutable runtime metadata captured after a model has been successfully prepared.
struct PreparedLlamaRuntime: Sendable {
    let resolvedRuntime: ResolvedLlamaRuntime
    let contextWindowTokens: Int
    let batchSize: Int
    let threadCount: Int
    let gpuLayerCount: Int
    let backendName: String
}

nonisolated final class LlamaRuntimeCore: @unchecked Sendable {
    private var engine = GhostypeInferenceEngine()
    private var preparedRuntime: PreparedLlamaRuntime?

    private let autocompleteLock = NSLock()
    /// Serializes model load and unload: the manager cannot cancel a synchronous load, so a stop
    /// or model switch during one would otherwise unload (or load) on the same native engine at
    /// once. Recursive because `prepare` shuts the previous model down itself.
    private let modelLifecycleLock = NSRecursiveLock()
    private var autocompleteSequenceID: Int32 = -1
    /// Describes the last successfully decoded prompt, not the current end of native KV. Sampling
    /// may leave a generated tail after this prefix; obtainAutocompleteSequence must restore the
    /// validated shared prefix before decoding any new request, including a cancelled sequence.
    private var autocompletePromptBytes: [UInt8] = []
    private var autocompletePromptTokens: [Int32] = []
    private var autocompleteSamplingFingerprint: SamplingFingerprint?
    /// Prompt tokens the most recent generate/prefill kept from native KV instead of decoding
    /// (0 after a fresh build). Diagnostics and tests read it to prove reuse actually happened;
    /// equal outputs alone cannot distinguish a reused cache from a silent rebuild.
    private(set) var lastReusedPromptTokens = 0
    /// True when the most recent generate/prefill decoded no prompt token at all (unchanged prompt,
    /// seed re-sampled from remembered logits). Tests read it to prove the shortcut ran.
    private(set) var lastSkippedPromptDecode = false
    /// Memoized tokenization of the last prompt string (see `tokenize`). Guarded by
    /// `autocompleteLock`: `preparedPrompt`'s callers hold it, and `prepare()` clears it
    /// under the same lock when a new model loads.
    private var lastTokenizedPrompt: String?
    private var lastTokenizedTokens: [Int32] = []
    /// BOS-style tokens the current model's tokenizer prepends, -1 when tail retokenization is unsafe
    /// for it; nil until measured. Cleared with the tokenization memo when a new model loads.
    private var cachedLeadingSpecialTokens: Int?
    /// See `modelUsesPartialCheckpoint`; nil until read, cleared when a new model loads.
    private var cachedUsesPartialCheckpoint: Bool?
    /// Snapshots of recently left prompts ("Remember recent fields" in Speed). Guarded by
    /// `autocompleteLock`; emptied on model unload because a snapshot only fits its own model.
    private var parkedPrompts = ParkedPromptStore()
    /// Set when the user left a field whose prompt is still the live sequence. Guarded by `autocompleteLock`.
    private var parksBeforeReuse = false
    /// Injectable so tests can turn parking on without touching the user's defaults.
    var isParkingEnabled: @Sendable () -> Bool = { SpeedSettings.isRememberRecentFieldsEnabled(.standard) }

    /// The sequence the in-flight autocomplete operation is decoding into, published for
    /// `abortInFlightGeneration` to target from the canceller's thread. Guarded by its own lock
    /// because the abort fires while `autocompleteLock` is held by the very work being aborted.
    private let abortTargetLock = NSLock()
    private var abortTargetSequenceID: Int32 = -1
    private var abortTargetOperationID: UUID?
    /// Set by `abortActiveOperation` until the following reset: any decode that publishes its
    /// target meanwhile (one still tokenizing when the field changed) is cancelled at once.
    private var abortAllRequested = false
    private var currentOperationID: UUID?

    /// A restoration miss describes one checkpoint/prefix, not a model family's permanent
    /// capability. Log the first miss prominently and keep trying later compatible prompts.
    private var loggedTrimRejectionForCurrentModel = false

    /// Coordinates model lifecycle with in-flight generation. `generate()` increments the active
    /// count on entry and decrements on exit. `shutdown()` sets the
    /// shutting-down flag and blocks until all active operations finish before unloading. If its
    /// timeout ends first, it does not unload and the flag stays set.
    private let lifecycleCondition = NSCondition()
    private var activeOperationCount = 0
    private var isShuttingDown = false
    /// How often `shutdown` freed the native model. Tests read it to prove a timeout did not.
    private(set) var modelUnloadCount = 0

    // MARK: - Model lifecycle

    /// Loads the requested model once and records the runtime characteristics needed for diagnostics.
    func prepare(
        resolvedRuntime: ResolvedLlamaRuntime,
        configuration: LlamaRuntimeConfiguration
    ) throws -> PreparedLlamaRuntime {
        modelLifecycleLock.lock()
        defer { modelLifecycleLock.unlock() }
        // The lock can be held for a whole load: a model the user moved past meanwhile is not loaded.
        try Task.checkCancellation()
        if let preparedRuntime,
           preparedRuntime.resolvedRuntime.modelFileURL == resolvedRuntime.modelFileURL {
            return preparedRuntime
        }

        if preparedRuntime != nil {
            shutdown()
        }

        GhostypeLogger.runtime.info(
            "Loading model",
            metadata: [
                "model_path": .string(resolvedRuntime.modelFileURL.path),
                "context_window_tokens": .stringConvertible(configuration.contextWindowTokens),
                "batch_size": .stringConvertible(configuration.batchSize),
                "gpu_layers": .stringConvertible(configuration.gpuLayerCount),
                "memory_loading_mode": .string(configuration.modelLoadingMode.rawValue)
            ]
        )
        let status = engine.loadModel(
            resolvedRuntime.modelFileURL.path,
            configuration.gpuLayerCount,
            configuration.contextWindowTokens,
            configuration.batchSize,
            configuration.modelLoadingMode == .mmapAndMlock,
            configuration.quantizedKVCacheEnabled
        )

        guard status == .ok else {
            GhostypeLogger.runtime.error(
                "Model load failed",
                metadata: [
                    "model": .string(resolvedRuntime.modelDisplayName),
                    "model_path": .string(resolvedRuntime.modelFileURL.path)
                ]
            )
            throw LlamaRuntimeError.unavailable(
                "Unable to load \(resolvedRuntime.modelDisplayName) with GhostypeInferenceEngine."
            )
        }

        let result = PreparedLlamaRuntime(
            resolvedRuntime: resolvedRuntime,
            contextWindowTokens: Int(engine.getContextWindowTokens()),
            batchSize: Int(engine.getBatchSize()),
            threadCount: Int(engine.getThreadCount()),
            gpuLayerCount: Int(engine.getGPULayerCount()),
            backendName: "GhostypeInferenceEngine (llama.cpp in-process)"
        )
        // A new model means a new vocabulary: drop the tokenization memo (see tokenize).
        // Guarded by autocompleteLock like the rest of the autocomplete KV state.
        autocompleteLock.lock()
        lastTokenizedPrompt = nil
        lastTokenizedTokens = []
        cachedLeadingSpecialTokens = nil
        cachedUsesPartialCheckpoint = nil
        autocompleteLock.unlock()
        self.preparedRuntime = result
        loggedTrimRejectionForCurrentModel = false
        GhostypeLogger.runtime.info(
            "Model loaded",
            metadata: [
                "model": .string(resolvedRuntime.modelDisplayName),
                "context_window_tokens": .stringConvertible(result.contextWindowTokens),
                "batch_size": .stringConvertible(result.batchSize),
                "threads": .stringConvertible(result.threadCount),
                "gpu_layers": .stringConvertible(result.gpuLayerCount),
                "backend": .string(result.backendName)
            ]
        )
        return result
    }

    // MARK: - Active operations

    /// Every call that reads or decodes with the native model runs between these two, so
    /// `shutdown` knows when the model is free. Internal so tests can hold one without a model.
    func beginActiveOperation() throws {
        lifecycleCondition.lock()
        defer { lifecycleCondition.unlock() }
        guard !isShuttingDown else {
            throw LlamaRuntimeError.unavailable("The runtime is shutting down.")
        }
        activeOperationCount += 1
    }

    func endActiveOperation() {
        lifecycleCondition.lock()
        activeOperationCount -= 1
        lifecycleCondition.broadcast()
        lifecycleCondition.unlock()
    }

    // MARK: - Autocomplete generation

    /// Prepares the prompt context, reusing cached KV state when safe, then samples a short completion.
    /// Holds `autocompleteLock` for the full call to prevent concurrent KV cache mutation.
    /// `onPartialRawText` receives the cumulative raw completion after each sampled token, on the
    /// calling (detached) thread, so the UI can render ghost text before the decode finishes.
    func generate(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions,
        operationID: UUID = UUID(),
        onPartialRawText: ((String) -> Void)? = nil
    ) throws -> LlamaGenerationOutput {
        try beginActiveOperation()
        defer { endActiveOperation() }

        autocompleteLock.lock()
        defer { autocompleteLock.unlock() }
        try Task.checkCancellation()
        currentOperationID = operationID
        defer { currentOperationID = nil }
        // Tokenization reads native vocabulary; lifecycle ownership must begin before that read
        // so shutdown cannot free the model while this request waits for the cache lock.
        let preparation = try preparedPrompt(prompt: prompt, cachedPrefixBytes: cachedPrefixBytes, options: options, kind: "generate")
        // Registered before `obtainAutocompleteSequence` because that call publishes the abort
        // target ahead of its prompt decode; every exit (including a cancelled prefill throwing)
        // must clear it so a late abort can never flag a recycled sequence slot.
        defer { clearAbortTarget() }

        let sequenceID = try obtainAutocompleteSequence(
            preparation: preparation,
            options: options
        )
        // Record only after the entire prompt decoded successfully. Leave generated tokens in
        // native memory until the next request reveals the exact shared prefix to restore. Eagerly
        // restoring this whole prompt would replay its tail now and a second time during reuse.
        // The exit defer closes this operation's abort target; successful restoration in obtain
        // rearms native cancellation before publishing the next operation's target.
        autocompletePromptBytes = preparation.promptBytes
        autocompletePromptTokens = preparation.promptTokens
        autocompleteSamplingFingerprint = preparation.fingerprint
        return runEngineSampledDecode(
            sequenceID: sequenceID,
            options: options,
            healingPrefix: preparation.healingPrefix,
            onPartialRawText: onPartialRawText
        )
    }

    /// Decodes `prompt` into the autocomplete KV cache without sampling, so the next `generate`
    /// whose prompt extends this one only pays for the typed delta. This is the llama half of
    /// prewarm-on-focus: a focus change destroys the previous field's sequence, and without a
    /// prefill the first suggestion in every field pays the full cold prompt decode.
    func prefill(
        prompt: String,
        cachedPrefixBytes: Int? = nil,
        options: LlamaGenerationOptions,
        operationID: UUID = UUID()
    ) throws {
        try beginActiveOperation()
        defer { endActiveOperation() }

        autocompleteLock.lock()
        defer { autocompleteLock.unlock() }
        try Task.checkCancellation()
        currentOperationID = operationID
        defer { currentOperationID = nil }
        let preparation = try preparedPrompt(prompt: prompt, cachedPrefixBytes: cachedPrefixBytes, options: options, kind: "prefill")
        // Same exit guarantee as `generate`: see the comment there.
        defer { clearAbortTarget() }

        // A superseding generation cancels the warmup task before contending on the lock above.
        // The engine-level abort only reaches a decode that already published its target, so close
        // the window where the cancel landed while this prefill was still tokenizing or queued.
        guard !Task.isCancelled else {
            throw CancellationError()
        }

        let sequenceID = try obtainAutocompleteSequence(
            preparation: preparation,
            options: options
        )

        // The seed is sampled but not decoded; prefill already has prompt-only KV. Trimming
        // clears pending sampling and cancellation without requiring recurrent rollback.
        clearAbortTarget()
        if engine.trimKV(sequenceID, Int32(preparation.promptTokens.count)) {
            autocompletePromptBytes = preparation.promptBytes
            autocompletePromptTokens = preparation.promptTokens
            autocompleteSamplingFingerprint = preparation.fingerprint
        } else {
            discardAutocompleteSequence()
            logTrimRejectionIfNeeded(reusableTokenCount: preparation.promptTokens.count)
        }
    }

    /// Stops an operation between prompt batches or sampled tokens. The currently submitted
    /// native decode finishes; the next batch observes this flag instead of processing the rest
    /// of a stale prompt. Safe from any thread: the engine flag
    /// is atomic and its sequence lookup is mutex-guarded; a no-op when nothing is in flight.
    func abortInFlightGeneration(operationID: UUID) {
        abortTargetLock.lock()
        defer { abortTargetLock.unlock() }
        guard abortTargetOperationID == operationID, abortTargetSequenceID >= 0 else {
            return
        }
        engine.cancelSequence(abortTargetSequenceID)
    }

    /// Stops whatever decode is running, whichever request owns it. Used before a prompt-cache
    /// reset (field change), where the stale prompt will never be reused. Keystroke cancellation
    /// deliberately does not do this; see `LlamaRuntimeManager.generate`.
    func abortActiveOperation() {
        abortTargetLock.lock()
        defer { abortTargetLock.unlock() }
        abortAllRequested = true
        if abortTargetSequenceID >= 0 { engine.cancelSequence(abortTargetSequenceID) }
    }

    private func setAbortTarget(_ sequenceID: Int32) {
        abortTargetLock.lock()
        abortTargetSequenceID = sequenceID
        abortTargetOperationID = currentOperationID
        // A reset requested while this request was still tokenizing must not wait out its decode.
        // A merely superseded request (Task cancelled by a keystroke) decodes on: that work is what
        // the next request reuses.
        if abortAllRequested { engine.cancelSequence(sequenceID) }
        abortTargetLock.unlock()
    }

    private func clearAbortTarget() {
        abortTargetLock.lock()
        abortTargetSequenceID = -1
        abortTargetOperationID = nil
        abortTargetLock.unlock()
    }

    /// Shared tokenize/truncate/log front half of `generate` and `prefill`.
    private func preparedPrompt(
        prompt: String,
        cachedPrefixBytes: Int?,
        options: LlamaGenerationOptions,
        kind: String
    ) throws -> PreparedPrompt {
        guard let preparedRuntime else {
            throw LlamaRuntimeError.unavailable("The llama model is not loaded.")
        }

        let promptBytes = Array(prompt.utf8)
        let allPromptTokens = tokenize(prompt)
        guard !allPromptTokens.isEmpty else {
            GhostypeLogger.runtime.error(
                "Tokenization returned no prompt tokens",
                metadata: ["prompt_bytes": .stringConvertible(promptBytes.count)]
            )
            throw LlamaRuntimeError.generationFailed("Tokenization returned no prompt tokens.")
        }
        GhostypeLogger.runtime.debug(
            "Decode start",
            metadata: [
                "kind": .string(kind),
                "prompt_tokens": .stringConvertible(allPromptTokens.count),
                "max_tokens": .stringConvertible(options.maxPredictionTokens),
                "caret_prefix_start_bytes": .string(cachedPrefixBytes.map(String.init) ?? "none")
            ]
        )

        // Reconsider the entire bounded word fragment, not just its last vocabulary token.
        // The pure plan protects byte identity; native sampling enforces the resulting prefix.
        // A caret inside a word keeps the unhealed prompt so the whitespace mask stays in force.
        let healing = options.forceWordContinuation
            ? TokenHealingPlan.unhealed(tokens: allPromptTokens)
            : TokenHealingPlan(
                prompt: prompt, tokens: allPromptTokens, singleLine: options.singleLine,
                piece: { Array(engine.tokenPiece($0)) }
            )
        let tokens = healing.promptTokens
        let healingPrefix = healing.replayBytes
        // A byte-fallback vocabulary can replay at most one token per prefix byte. Reserve a
        // separate bounded allowance so healing cannot consume the user's output-token budget.
        // A front-truncated prompt shifts every token position, so its token prefix no longer
        // matches the cached one and reuse simply finds nothing in common; no flag is needed.
        let maxPromptTokens = max(1, preparedRuntime.contextWindowTokens
            - options.maxPredictionTokens - healingPrefix.count)
        // The byte boundary comes from the renderer's exact caret suffix. Token pieces locate a
        // safe cut without splitting a token that happens to cross the boundary.
        let caretPrefixStartIndex: Int?
        if let prefaceByteCount = cachedPrefixBytes, prefaceByteCount <= promptBytes.count {
            caretPrefixStartIndex = PromptTokenWindow.caretPrefixStartIndex(
                tokens: tokens,
                prefaceByteCount: prefaceByteCount,
                piece: { Array(engine.tokenPiece($0)) }
            )
        } else {
            caretPrefixStartIndex = nil
        }
        let boundedTokens = PromptTokenWindow.trim(
            tokens,
            maximumCount: maxPromptTokens,
            caretPrefixStartIndex: caretPrefixStartIndex
        )
        return PreparedPrompt(
            promptBytes: promptBytes,
            promptTokens: boundedTokens,
            healingPrefix: healingPrefix,
            fingerprint: SamplingFingerprint(options: options)
        )
    }

    private struct PreparedPrompt {
        let promptBytes: [UInt8]
        let promptTokens: [Int32]
        let healingPrefix: [UInt8]
        let fingerprint: SamplingFingerprint
    }

    // MARK: - Decoders

    /// The shipping decoder: delegates token selection to the engine's built-in sampler
    /// (`sampleNext`), which applies temperature / top-k / top-p / min-p and commits each token.
    /// The next request restores or discards retained cache after cancellation. `onPartialRawText` receives
    /// cumulative raw completion after each sampled token, on the calling thread.
    private func runEngineSampledDecode(
        sequenceID: Int32,
        options: LlamaGenerationOptions,
        healingPrefix: [UInt8],
        onPartialRawText: ((String) -> Void)? = nil
    ) -> LlamaGenerationOutput {
        var generatedText = ""
        var tokensGenerated = 0
        var sumLogprob = 0.0
        var stopReason = "budget_exhausted"
        var buffer = TokenHealingBuffer(replayedPrefix: healingPrefix)
        var replayTokens = 0
        var budget = BudgetTail(tokens: options.maxPredictionTokens)

        for _ in 0 ..< options.maxPredictionTokens + healingPrefix.count + DecodeStopPolicy.maximumWordCompletionTokens {
            // Cooperative cancellation: when the wrapping Task is cancelled (caller hit a new
            // keystroke, focus changed, Compose started), bail before the next sampleNext call so
            // we release `autocompleteLock` instead of running the full prediction budget and
            // making the next autocomplete wait behind us.
            if Task.isCancelled {
                stopReason = "cancelled"
                break
            }

            let result = engine.sampleNext(sequenceID)

            if result.was_cancelled {
                stopReason = "engine_cancelled"
                break
            }
            if result.is_eos {
                stopReason = "eos"
                break
            }
            // The raw distribution's most-likely token is end-of-generation: the model wants to
            // stop here even though the stochastic sampler drew something else. Finalize with the
            // text accumulated so far and discard the sampled-but-unwanted token; this is the
            // anti-rambling stop the sentence classifier cannot express (lists, fragments, code).
            // Minimum-token guard: ternary models (Bonsai) have less-calibrated argmax
            // distributions, so the EOG argmax can fire after a single word ("Japonia") even
            // when the model has more to say. Require at least 4 tokens before this stop
            // applies, so short completions aren't truncated to a single word.
            if options.stopAtArgmaxEOG, result.argmax_is_eog, tokensGenerated >= 4 {
                stopReason = "argmax_eog"
                break
            }

            let replayWasComplete = buffer.replayComplete
            let partial = buffer.append(tokenBytes: Self.extractPieceBytes(result))
            if buffer.hasReplayMismatch {
                generatedText = ""
                stopReason = "healing_prefix_mismatch"
                break
            }
            if !replayWasComplete && !buffer.hasVisibleBytes {
                replayTokens += 1
                continue
            }
            generatedText = buffer.text
            tokensGenerated += 1
            sumLogprob += Double(result.logprob)
            // Checked before the partial goes out, so a next word begun past the budget never flashes.
            if let finished = budget.stopText(for: generatedText, tokensGenerated: tokensGenerated) {
                generatedText = finished
                break
            }
            // Cumulative text, not the delta: consumers render whole partials, and cumulative
            // semantics make late or reordered deliveries harmless downstream.
            if let partial { onPartialRawText?(partial) }

            // Stop at the first natural sentence boundary, or as soon as the text contains a
            // chat-template stop marker, instead of running the full token budget. Both are
            // latency-positive (fewer tokens) and add no per-token vocabulary work: they only
            // inspect the text already accumulated. The boundary classifier ignores decimals,
            // abbreviations, and list markers, so it will not truncate "e.g." or "3.14"
            // mid-thought; the marker stop produces identical visible text because the
            // normalizer truncates at the first marker anyway.
            if let earlyStop = DecodeStopPolicy.verdict(
                accumulated: generatedText,
                tokensGenerated: tokensGenerated,
                minimumTokens: options.sentenceStopMinimumTokens,
                minimumWords: options.sentenceStopMinimumWords,
                stopsAtLineBreak: options.stopAtLineBreak
            ) {
                stopReason = earlyStop.rawValue
                break
            }
        }

        GhostypeLogger.runtime.debug(
            "Decode end",
            metadata: [
                "kind": .string("generate"),
                "tokens_generated": .stringConvertible(tokensGenerated),
                "replay_tokens": .stringConvertible(replayTokens),
                "chars_generated": .stringConvertible(generatedText.count),
                "stop_reason": .string(stopReason)
            ]
        )

        return Self.generationOutput(text: generatedText, sumLogprob: sumLogprob, tokensGenerated: tokensGenerated, options: options)
    }

    /// The output-token budget, plus the word in progress when it runs out inside one: past the
    /// budget only that word may grow (`DecodeStopPolicy.wordCompletion`). Lives for one decode.
    private struct BudgetTail {
        let tokens: Int
        private var textAtBudget: String?

        init(tokens: Int) {
            self.tokens = tokens
        }

        /// The text to finish with when decoding must stop at this token, nil to keep decoding.
        mutating func stopText(for text: String, tokensGenerated: Int) -> String? {
            guard tokensGenerated >= tokens else { return nil }
            let atBudget = textAtBudget ?? text
            textAtBudget = atBudget
            let verdict = DecodeStopPolicy.wordCompletion(
                textAtBudget: atBudget, accumulated: text, extraTokens: tokensGenerated - tokens
            )
            if case .stop(let finished) = verdict { return finished }
            return nil
        }
    }

    /// Confidence affects the returned value after decode; it must not change retained KV state.
    private static func generationOutput(
        text generatedText: String,
        sumLogprob: Double,
        tokensGenerated: Int,
        options: LlamaGenerationOptions
    ) -> LlamaGenerationOutput {
        // The average is only meaningful when the engine actually computed per-token logprobs,
        // which is keyed on the floor being enabled (see setComputeLogprob at sequence setup).
        let averageLogprob: Double? = options.confidenceFloor > -.infinity && tokensGenerated > 0
            ? sumLogprob / Double(tokensGenerated)
            : nil
        if Self.shouldSuppress(sumLogprob: sumLogprob, tokensGenerated: tokensGenerated, options: options) {
            let suppressed = LlamaGenerationOutput(
                text: "",
                averageLogprob: averageLogprob,
                suppressedByLowConfidence: true
            )
            return suppressed
        }
        let output = LlamaGenerationOutput(
            text: generatedText,
            averageLogprob: averageLogprob,
            suppressedByLowConfidence: false
        )
        return output
    }

    /// Low-confidence gate for the sampled decoder: drop completions the model itself was unsure
    /// about. Disabled by default (confidenceFloor == -infinity). Suppressed output leaves the
    /// same retained native tail as visible output; the next request must restore its own prefix.
    private static func shouldSuppress(
        sumLogprob: Double,
        tokensGenerated: Int,
        options: LlamaGenerationOptions
    ) -> Bool {
        guard tokensGenerated > 0 else { return false }
        let averageLogprob = sumLogprob / Double(tokensGenerated)
        let suppress = ConfidenceSuppressionPolicy.shouldSuppress(
            averageLogprob: averageLogprob,
            floor: options.confidenceFloor
        )
        if suppress {
            GhostypeLogger.runtime.debug(
                "Suppressed low-confidence completion",
                metadata: [
                    "tokens_generated": .stringConvertible(tokensGenerated),
                    "avg_logprob": .stringConvertible(averageLogprob)
                ]
            )
        }
        return suppress
    }

    // MARK: - Cache and lifecycle

    /// Drops the reusable autocomplete sequence while keeping the loaded model alive.
    ///
    /// With "Remember recent fields" on, the sequence is kept instead, and `obtainAutocompleteSequence`
    /// parks it before the next field's prompt takes its place. That moves the snapshot copy off this
    /// call, which the manager makes on the main actor at every field switch.
    func resetPromptCache() {
        autocompleteLock.lock()
        defer { autocompleteLock.unlock() }

        if isParkingEnabled() {
            // The field changed: rearm the sequence after `abortActiveOperation`'s cancel. A failed
            // trim means the KV is uncertain, so drop it exactly as with the setting off.
            if autocompleteSequenceID >= 0,
               !engine.trimKV(autocompleteSequenceID, Int32(autocompletePromptTokens.count)) {
                discardAutocompleteSequence()
            }
            parksBeforeReuse = true
        } else {
            parkedPrompts.removeAll()
            discardAutocompleteSequence()
        }
        abortTargetLock.lock()
        abortAllRequested = false
        abortTargetLock.unlock()
    }

    /// Called with autocompleteLock held. Clearing both native memory and its prompt description
    /// together prevents failed restoration from masquerading as a reusable prefix on the next run.
    private func discardAutocompleteSequence() {
        if autocompleteSequenceID >= 0 {
            GhostypeLogger.runtime.debug(
                "Prompt cache reset",
                metadata: ["sequence_id": .stringConvertible(autocompleteSequenceID)]
            )
            engine.destroySequence(autocompleteSequenceID)
        }
        autocompleteSequenceID = -1
        autocompletePromptBytes = []
        autocompletePromptTokens = []
        autocompleteSamplingFingerprint = nil
    }

    /// Waits for all in-flight `generate()` calls to finish, then frees all
    /// sequences and the loaded model. Blocking is intentional: callers should dispatch this off
    /// the main thread via `Task.detached` when UI responsiveness matters.
    ///
    /// `timeoutSeconds` caps the whole wait, so `applicationWillTerminate` cannot hang on a runaway
    /// generation. On timeout the model stays loaded, because freeing it under a running operation
    /// is a use-after-free. New work stays refused, and a later `shutdown` or the engine's own
    /// destructor frees the model. A nil timeout waits indefinitely.
    func shutdown(timeoutSeconds: TimeInterval? = nil) {
        let deadline = timeoutSeconds.map { Date(timeIntervalSinceNow: $0) }
        // The bounded (termination) path must not hang on a load in flight; it gives up instead.
        if let deadline {
            guard modelLifecycleLock.lock(before: deadline) else { return }
        } else {
            modelLifecycleLock.lock()
        }
        defer { modelLifecycleLock.unlock() }
        GhostypeLogger.runtime.info(
            "Runtime shutdown requested",
            metadata: [
                "timeout_seconds": .string(timeoutSeconds.map { String(format: "%.1f", $0) } ?? "unbounded")
            ]
        )
        // Keystroke cancels no longer abort prompt decodes, so stop any running one here rather
        // than wait out a whole stale prompt before unloading.
        abortActiveOperation()
        lifecycleCondition.lock()
        isShuttingDown = true

        while activeOperationCount > 0 {
            if let deadline {
                guard lifecycleCondition.wait(until: deadline) else { break }
            } else {
                lifecycleCondition.wait()
            }
        }
        let isIdle = activeOperationCount == 0
        lifecycleCondition.unlock()
        // Checked before the cache lock below: a running operation holds that lock until it ends.
        guard isIdle else {
            GhostypeLogger.runtime.warning("Runtime shutdown timed out; model left loaded for the running operation")
            return
        }

        // Not `resetPromptCache`, which may keep the sequence: nothing outlives the model.
        autocompleteLock.lock()
        discardAutocompleteSequence()
        parkedPrompts.removeAll()
        autocompleteLock.unlock()
        abortTargetLock.lock()
        abortAllRequested = false
        abortTargetLock.unlock()
        engine.unloadModel()
        modelUnloadCount += 1
        preparedRuntime = nil
        GhostypeLogger.runtime.info("Runtime shutdown complete")

        lifecycleCondition.lock()
        isShuttingDown = false
        lifecycleCondition.unlock()
    }

    // MARK: - Private: autocomplete sequence management

    /// Returns a sequence ID with KV state representing the new prompt. The existing sequence may
    /// retain generated tokens or a cancellation flag; restoration is mandatory before reuse,
    /// even when both prompt descriptions are identical. A missed checkpoint rebuilds cold.
    /// Must be called while holding `autocompleteLock`.
    ///
    /// Reuse is decided here from the token prefix alone. KV contents are a pure function of the
    /// token sequence and its positions, so a shared token prefix is always safe to keep no matter
    /// which field, frame, or request produced it; the caller's byte hint is diagnostic only.
    /// Requiring the hint used to discard the cache whenever the hint tracker had no record
    /// (every cancelled request) or saw the field's frame grow while the user typed.
    private func obtainAutocompleteSequence(
        preparation: PreparedPrompt,
        options: LlamaGenerationOptions
    ) throws -> Int32 {
        let promptTokens = preparation.promptTokens
        let promptBytes = preparation.promptBytes
        let fingerprint = preparation.fingerprint
        let healingPrefix = preparation.healingPrefix
        // A parked field that shares more of this prompt than the live sequence becomes the live
        // sequence; the ordinary reuse path below then decodes only what differs.
        resumeParkedSequenceIfBetter(preparation: preparation, options: options)
        let isFirstPromptOfField = parksBeforeReuse
        parksBeforeReuse = false
        lastSkippedPromptDecode = false
        if autocompleteSequenceID >= 0,
           adoptSamplingIfNeeded(fingerprint, options: options) {

            let confirmedCommonBytes = Self.commonPrefixCount(autocompletePromptBytes, promptBytes)

            if confirmedCommonBytes > 0 {
                let commonTokenPrefix = Self.commonPrefixCount(autocompletePromptTokens, promptTokens)
                if commonTokenPrefix == promptTokens.count,
                   let sequenceID = try reseedUnchangedPrompt(preparation: preparation, options: options) {
                    return sequenceID
                }
                let reusableTokenCount = Self.reusableTokenCount(
                    commonTokenPrefix: commonTokenPrefix,
                    newPromptTokenCount: promptTokens.count
                )

                if reusableTokenCount > 0 {
                    // Nearly every prompt starts with the same few words, so the next field's prompt
                    // "reuses" them and would cut the rest of the old one away.
                    if isFirstPromptOfField,
                       autocompletePromptTokens.count - reusableTokenCount >= ParkedPromptStore.minimumUsefulPrefixTokens {
                        parkLiveSequenceIfEnabled()
                    }
                    if engine.trimKV(autocompleteSequenceID, Int32(reusableTokenCount)) {
                        logCacheRestoration(sequenceID: autocompleteSequenceID)
                        let remaining = Array(promptTokens[reusableTokenCount...])
                        if !remaining.isEmpty {
                            // Seed for the reuse path is sampled at the end of this decodePrompt;
                            // apply the word-continuation constraint to it like the fresh path does.
                            engine.setForceWordContinuation(
                                autocompleteSequenceID,
                                healingPrefix.isEmpty && options.forceWordContinuation
                            )
                            setCompletionPrefix(healingPrefix, sequenceID: autocompleteSequenceID)
                            // Per-token log-probabilities cost two O(vocab) passes each in the
                            // engine; only compute them when the confidence gate would actually
                            // read them. Re-assert per request: the floor is not part of the
                            // sampling fingerprint, so a reused sequence must not carry a stale flag.
                            engine.setComputeLogprob(
                                autocompleteSequenceID,
                                options.confidenceFloor > -.infinity
                            )
                            setAbortTarget(autocompleteSequenceID)
                            var mutableRemaining = remaining
                            let status = engine.decodePrompt(
                                autocompleteSequenceID,
                                &mutableRemaining,
                                Int32(mutableRemaining.count),
                                Int32(reusableTokenCount)
                            )
                            if status == .cancelled {
                                // The caller's request was superseded between prompt batches. Do NOT rebuild
                                // fresh here: that would decode the full stale prompt right after
                                // its cancellation.
                                keepPartialRead(sequenceID: autocompleteSequenceID, preparation: preparation)
                                throw CancellationError()
                            }
                            if status != .ok {
                                // Reuse failed mid-decode; fall through to fresh build.
                                engine.destroySequence(autocompleteSequenceID)
                                autocompleteSequenceID = -1
                                return try buildFreshSequence(preparation: preparation, options: options)
                            }
                        }
                        lastReusedPromptTokens = reusableTokenCount
                        GhostypeLogger.runtime.debug(
                            "KV prefix reused",
                            metadata: [
                                "reused_tokens": .stringConvertible(reusableTokenCount),
                                "decoded_delta_tokens": .stringConvertible(promptTokens.count - reusableTokenCount)
                            ]
                        )
                        return autocompleteSequenceID
                    }

                    logTrimRejectionIfNeeded(reusableTokenCount: reusableTokenCount)
                }
            }
        }

        if autocompleteSequenceID >= 0 {
            // Nothing reusable for this prompt (often a field change the coordinator did not see
            // as one): keep the old prompt for a later return instead of losing it.
            parkLiveSequenceIfEnabled()
            engine.destroySequence(autocompleteSequenceID)
            autocompleteSequenceID = -1
        }
        return try buildFreshSequence(preparation: preparation, options: options)
    }

    // MARK: - Private: parked fields ("Remember recent fields")

    /// Copies the live sequence's prompt KV into `parkedPrompts`. Must be called with
    /// `autocompleteLock` held, before the sequence is destroyed. Best-effort: any failure just
    /// means that field resumes cold, exactly as with the setting off.
    private func parkLiveSequenceIfEnabled() {
        guard isParkingEnabled() else {
            parkedPrompts.removeAll()
            return
        }
        let promptTokens = autocompletePromptTokens
        guard autocompleteSequenceID >= 0,
              promptTokens.count >= ParkedPromptStore.minimumUsefulPrefixTokens,
              // Snapshots are unsupported there, so the restore-and-replay trim would be wasted.
              !modelUsesPartialCheckpoint(autocompleteSequenceID),
              // Drops the generated tail so the snapshot holds exactly the described prompt.
              engine.trimKV(autocompleteSequenceID, Int32(promptTokens.count)) else { return }
        let size = engine.sequenceSnapshotSize(autocompleteSequenceID)
        guard size > 0, size <= UInt64(parkedPrompts.byteBudget) else { return }
        let sequenceID = autocompleteSequenceID
        let state = [UInt8](unsafeUninitializedCapacity: Int(size)) { buffer, initializedCount in
            let copied = buffer.baseAddress.map { engine.copySequenceSnapshot(sequenceID, $0, size) } ?? false
            initializedCount = copied ? Int(size) : 0
        }
        guard !state.isEmpty else { return }
        parkedPrompts.park(.init(tokens: promptTokens, promptBytes: autocompletePromptBytes, state: state))
        GhostypeLogger.runtime.debug(
            "Parked prompt",
            metadata: [
                "tokens": .stringConvertible(promptTokens.count),
                "bytes": .stringConvertible(state.count),
                "parked_fields": .stringConvertible(parkedPrompts.entries.count)
            ]
        )
    }

    /// Makes the best-matching parked prompt the live sequence when it shares more of `preparation`
    /// than the live one does. Must be called with `autocompleteLock` held.
    private func resumeParkedSequenceIfBetter(preparation: PreparedPrompt, options: LlamaGenerationOptions) {
        guard !parkedPrompts.isEmpty else { return }
        guard isParkingEnabled() else {
            parkedPrompts.removeAll()
            return
        }
        let liveCommon = autocompleteSequenceID >= 0
            ? Self.commonPrefixCount(autocompletePromptTokens, preparation.promptTokens)
            : 0
        // Swapping costs two snapshot copies, so the parked prompt must win by a real margin.
        guard let match = parkedPrompts.takeBestMatch(
            for: preparation.promptTokens,
            minimumCommonTokens: liveCommon + ParkedPromptStore.minimumUsefulPrefixTokens
        ) else { return }

        if autocompleteSequenceID >= 0 {
            parkLiveSequenceIfEnabled()
            discardAutocompleteSequence()
        }
        let entry = match.entry
        let sequenceID = engine.createSequence(Self.samplingConfig(from: options))
        guard sequenceID >= 0 else { return }
        var tokens = entry.tokens
        let restored = entry.state.withUnsafeBufferPointer { state in
            engine.restoreSequenceSnapshot(
                sequenceID, state.baseAddress, UInt64(state.count), &tokens, Int32(tokens.count)
            )
        }
        guard restored else {
            engine.destroySequence(sequenceID)
            return
        }
        autocompleteSequenceID = sequenceID
        autocompletePromptTokens = entry.tokens
        autocompletePromptBytes = entry.promptBytes
        autocompleteSamplingFingerprint = preparation.fingerprint
        GhostypeLogger.runtime.debug(
            "Resumed parked prompt",
            metadata: [
                "common_tokens": .stringConvertible(match.commonTokens),
                "parked_tokens": .stringConvertible(entry.tokens.count)
            ]
        )
    }

    /// The prompt is token-for-token the one already in KV, as it usually is while typing inside a
    /// word (token healing drops the word fragment, so only the replay bytes change). Instead of
    /// trimming one token and decoding it again just to get its logits back (one full forward pass,
    /// ~17 ms on a 2B model), the engine re-samples the seed from the remembered final logits row.
    /// Returns nil when that row is unavailable; the caller then takes the ordinary reuse path.
    /// Must be called while holding `autocompleteLock`.
    private func reseedUnchangedPrompt(preparation: PreparedPrompt, options: LlamaGenerationOptions) throws -> Int32? {
        let sequenceID = autocompleteSequenceID
        let promptTokens = preparation.promptTokens
        // Hybrid/recurrent models can't reseed, and their trimKV is a checkpoint restore plus a replay:
        // trimming first would add a forward pass to every keystroke instead of saving one.
        guard promptTokens.count > 1, !modelUsesPartialCheckpoint(sequenceID),
              engine.trimKV(sequenceID, Int32(promptTokens.count)) else { return nil }
        engine.setForceWordContinuation(sequenceID, preparation.healingPrefix.isEmpty && options.forceWordContinuation)
        setCompletionPrefix(preparation.healingPrefix, sequenceID: sequenceID)
        engine.setComputeLogprob(sequenceID, options.confidenceFloor > -.infinity)
        setAbortTarget(sequenceID)
        switch engine.reseedPrompt(sequenceID) {
        case .ok:
            lastReusedPromptTokens = promptTokens.count
            lastSkippedPromptDecode = true
            GhostypeLogger.runtime.debug(
                "KV prompt reseeded without decode",
                metadata: ["reused_tokens": .stringConvertible(promptTokens.count)]
            )
            return sequenceID
        case .cancelled:
            throw CancellationError()
        default:
            return nil
        }
    }

    /// Brings the live sequence's sampler in line with this request without touching its KV.
    /// A sampling change (temperature, top-k, single-line mask) only affects how the next tokens
    /// are drawn, never the cached prompt, so the native sampler chain is rebuilt in place instead
    /// of destroying the reusable prefix. Returns false when the swap fails; the caller then
    /// rebuilds the sequence from scratch. Must be called while holding `autocompleteLock`.
    private func adoptSamplingIfNeeded(_ fingerprint: SamplingFingerprint, options: LlamaGenerationOptions) -> Bool {
        guard autocompleteSamplingFingerprint != fingerprint else { return true }
        guard engine.updateSampling(autocompleteSequenceID, Self.samplingConfig(from: options)) else {
            return false
        }
        autocompleteSamplingFingerprint = fingerprint
        return true
    }

    /// A prompt read cancelled between batches holds a valid prefix of that prompt. Describing it
    /// lets the next request, usually the same text plus one key, continue instead of starting over.
    /// Must be called while holding `autocompleteLock`.
    private func keepPartialRead(sequenceID: Int32, preparation: PreparedPrompt) {
        let count = Int(engine.getCacheDiagnostics(sequenceID).decoded_token_count)
        guard count > 0 else {
            engine.destroySequence(sequenceID)
            autocompleteSequenceID = -1
            return
        }
        autocompleteSequenceID = sequenceID
        autocompletePromptTokens = Array(preparation.promptTokens.prefix(count))
        autocompletePromptBytes = preparation.promptBytes
        autocompleteSamplingFingerprint = preparation.fingerprint
    }

    private func buildFreshSequence(
        preparation: PreparedPrompt,
        options: LlamaGenerationOptions
    ) throws -> Int32 {
        let promptTokens = preparation.promptTokens
        let healingPrefix = preparation.healingPrefix
        lastReusedPromptTokens = 0
        let config = Self.samplingConfig(from: options)
        let seqID = engine.createSequence(config)
        guard seqID >= 0 else {
            throw LlamaRuntimeError.generationFailed("Unable to create inference sequence.")
        }

        // The engine samples the first (seed) token at the end of decodePrompt, so set the
        // word-continuation constraint here, before decoding.
        engine.setForceWordContinuation(seqID, healingPrefix.isEmpty && options.forceWordContinuation)
        setCompletionPrefix(healingPrefix, sequenceID: seqID)
        // Skip the engine's per-token log-probability work (two O(vocab) passes per token)
        // whenever confidence suppression is disabled — the shipping default — since the value
        // would be summed and then discarded.
        engine.setComputeLogprob(seqID, options.confidenceFloor > -.infinity)

        setAbortTarget(seqID)
        var tokens = promptTokens
        let status = engine.decodePrompt(seqID, &tokens, Int32(tokens.count), 0)
        guard status == .ok else {
            if status == .cancelled {
                // Superseded between prompt batches; skip the remaining stale prompt so a new
                // request can acquire the lock. Quiet cancellation, no runtime error.
                keepPartialRead(sequenceID: seqID, preparation: preparation)
                throw CancellationError()
            }
            engine.destroySequence(seqID)
            throw LlamaRuntimeError.generationFailed("Prompt decoding failed.")
        }

        autocompleteSequenceID = seqID
        return seqID
    }

    /// Records a cold fallback without permanently disabling prefill. A checkpoint is bounded:
    /// editing before it can miss even when ordinary typing reuses the same model successfully.
    private func logTrimRejectionIfNeeded(reusableTokenCount: Int) {
        if !loggedTrimRejectionForCurrentModel {
            loggedTrimRejectionForCurrentModel = true
            GhostypeLogger.runtime.info(
                "Prompt cache restoration missed; rebuilding this request",
                metadata: [
                    "model": .string(preparedRuntime?.resolvedRuntime.modelDisplayName ?? "unknown"),
                    "rejected_reusable_tokens": .stringConvertible(reusableTokenCount)
                ]
            )
            return
        }

        GhostypeLogger.runtime.debug(
            "KV prefix trim rejected; rebuilding sequence",
            metadata: ["rejected_reusable_tokens": .stringConvertible(reusableTokenCount)]
        )
    }

    private func logCacheRestoration(sequenceID: Int32) {
        // The .debug call below is free in Release, but getCacheDiagnostics is a native call
        // that would otherwise run on every KV reuse (i.e. per keystroke) even with debug off.
        guard GhostypeLogger.runtime.logLevel <= .debug else { return }
        let cache = engine.getCacheDiagnostics(sequenceID)
        GhostypeLogger.runtime.debug(
            "Prompt cache restored",
            metadata: [
                "reused_tokens": .stringConvertible(cache.decoded_token_count),
                "checkpoint_bytes": .stringConvertible(cache.checkpoint_bytes),
                "checkpoint_position": .stringConvertible(cache.checkpoint_position),
                "restore_replayed_tokens": .stringConvertible(cache.last_restore_replayed_tokens),
                "partial_state_checkpoint": .stringConvertible(cache.uses_partial_checkpoint)
            ]
        )
    }

    // MARK: - Private: helpers

    private func tokenize(_ text: String) -> [Int32] {
        // Memoized: prewarm → generate with no typing in between (and retries) otherwise pay
        // native tokenization per call for the identical prompt. Only touched under
        // autocompleteLock (preparedPrompt's callers hold it); cleared when a new model loads.
        if let lastTokenizedPrompt, lastTokenizedPrompt == text {
            return lastTokenizedTokens
        }
        let utf8Count = text.utf8.count
        guard utf8Count > 0 else { return [] }
        let tokens = tailRetokenized(text) ?? Array(engine.tokenize(text, Int32(utf8Count)))
        lastTokenizedPrompt = text
        lastTokenizedTokens = tokens
        return tokens
    }

    /// Keeps the previous prompt's tokens up to a safe line-break boundary before the first changed
    /// byte and tokenizes only the rest (`PromptTailRetokenization`). Nil means tokenize it all.
    private func tailRetokenized(_ text: String) -> [Int32]? {
        guard let previous = lastTokenizedPrompt, !lastTokenizedTokens.isEmpty,
              let leading = tailRetokenizationLeadingTokens() else { return nil }
        let newBytes = Array(text.utf8)
        guard let plan = PromptTailRetokenization.plan(
            previousBytes: Array(previous.utf8),
            previousTokens: lastTokenizedTokens,
            newBytes: newBytes,
            leadingSpecialTokens: leading,
            pieceLength: { Int(engine.tokenPiece($0).size()) }
        ) else { return nil }
        let tail = newBytes[plan.tailStartByte...]
        var tailTokens = tail.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
                    Array(engine.tokenize($0, Int32(buffer.count)))
                }
            } ?? []
        }
        guard tailTokens.count > leading else { return nil }
        tailTokens.removeFirst(leading)
        let tokens = Array(lastTokenizedTokens[..<plan.keptTokenCount]) + tailTokens
        // Debug builds (and the test suite) prove every reuse equals a full tokenization.
        assert(tokens == Array(engine.tokenize(text, Int32(newBytes.count))), "Tail retokenization diverged")
        return tokens
    }

    /// Whether the loaded model keeps prompt state through partial checkpoints (hybrid/recurrent),
    /// read once per model from a live sequence.
    private func modelUsesPartialCheckpoint(_ sequenceID: Int32) -> Bool {
        if let cachedUsesPartialCheckpoint { return cachedUsesPartialCheckpoint }
        let uses = engine.getCacheDiagnostics(sequenceID).uses_partial_checkpoint
        cachedUsesPartialCheckpoint = uses
        return uses
    }

    /// Tokens the tokenizer prepends to every text (BOS), measured once per model, or nil when the
    /// model's tokenizer reads a text's start differently from the same text after a line break
    /// (SentencePiece models that add a leading space, e.g. Llama 2 or Mistral from Hugging Face).
    private func tailRetokenizationLeadingTokens() -> Int? {
        if let cachedLeadingSpecialTokens { return cachedLeadingSpecialTokens >= 0 ? cachedLeadingSpecialTokens : nil }
        let probe = Array(engine.tokenize("a", 1))
        let leading = probe.prefix { engine.tokenPiece($0).size() == 0 }.count
        let whole = Array(engine.tokenize("a\nb c", 5))
        let head = Array(engine.tokenize("a\n", 2))
        let tail = Array(engine.tokenize("b c", 3).dropFirst(leading))
        let safe = whole == head + tail
        cachedLeadingSpecialTokens = safe ? leading : -1
        return safe ? leading : nil
    }

    private func setCompletionPrefix(_ bytes: [UInt8], sequenceID: Int32) {
        bytes.withUnsafeBufferPointer { buffer in
            engine.setCompletionPrefix(sequenceID, buffer.baseAddress, Int32(buffer.count))
        }
    }

    private static func extractPieceBytes(_ result: SampleResult) -> [UInt8] {
        guard let piece = result.piece, result.piece_length > 0 else { return [] }
        let buffer = UnsafeBufferPointer(
            start: UnsafeRawPointer(piece).assumingMemoryBound(to: UInt8.self),
            count: Int(result.piece_length)
        )
        return Array(buffer)
    }

    /// Fixed default sampler seed so suggestions are reproducible for the same context. The engine
    /// treats seed 0 as "reseed randomly per sequence", which made identical contexts produce
    /// different ghost text run to run; a stable nonzero seed removes that variance. Requests can
    /// still override via `LlamaGenerationOptions.seed` (used by tests and microbenches).
    private static let defaultSamplerSeed: UInt32 = 0x00C0_FFEE
    /// Temperatures at or below this sample greedily (see `samplingConfig`).
    static let greedyTemperatureCeiling = 0.1

    private static func samplingConfig(from options: LlamaGenerationOptions) -> SamplingConfig {
        // Assign the fields after default construction so the app remains source-compatible while
        // GhostypeInference removes native configuration fields that Swift never consumed. C++
        // aggregate memberwise initializers otherwise require every imported field at the call site.
        var config = SamplingConfig()
        // At the shipped 0.1 with top-p 0.7, a second token survives only when the top two logits
        // are within ~0.085 of each other: the draw is already greedy in practice. The greedy
        // sampler skips the temperature/top-k/min-p/top-p/dist stages over the whole vocabulary
        // (measured 2026-12-22 on Gemma E2B: ~1.5 ms per suggestion, same text in 9 of 10 prompts).
        config.temperature = options.temperature <= Self.greedyTemperatureCeiling ? 0 : Float(options.temperature)
        config.top_k = Int32(options.topK)
        config.top_p = Float(options.topP)
        config.min_p = Float(options.minP)
        config.repetition_penalty = Float(options.repetitionPenalty)
        config.seed = options.seed ?? Self.defaultSamplerSeed
        config.single_line = options.singleLine
        return config
    }

    private static func reusableTokenCount(commonTokenPrefix: Int, newPromptTokenCount: Int) -> Int {
        guard newPromptTokenCount > 1 else { return 0 }
        return min(commonTokenPrefix, newPromptTokenCount - 1)
    }

    private static func commonPrefixCount<Element: Equatable>(_ lhs: [Element], _ rhs: [Element]) -> Int {
        var index = 0
        let limit = min(lhs.count, rhs.count)
        while index < limit, lhs[index] == rhs[index] {
            index += 1
        }
        return index
    }

    /// The settings baked into the native sampler chain. A change swaps the chain in place
    /// (`adoptSamplingIfNeeded`); it never invalidates the KV prefix. The output-token budget is
    /// deliberately absent: the Swift decode loop enforces it, so performance tuning that moves the
    /// budget between requests must not look like a different sampler.
    private struct SamplingFingerprint: Equatable {
        let temperature: Double
        let topK: Int
        let topP: Double
        let minP: Double
        let repetitionPenalty: Double
        let seed: UInt32?
        let singleLine: Bool

        init(options: LlamaGenerationOptions) {
            temperature = options.temperature
            topK = options.topK
            topP = options.topP
            minP = options.minP
            repetitionPenalty = options.repetitionPenalty
            seed = options.seed
            singleLine = options.singleLine
        }
    }
}
