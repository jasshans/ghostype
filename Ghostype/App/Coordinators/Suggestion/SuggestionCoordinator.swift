import Combine
import Foundation

/// File overview:
/// Declares the shared state and dependency graph for Ghostype's inline-completion orchestrator.
/// The behavior now lives in `SuggestionCoordinator+*.swift` files so maintainers can read the
/// state machine by concern instead of scrolling through one monolithic source file.
///
/// Swift does not offer a "type-private across multiple files" access level. Because this
/// coordinator is split across extension files, coordinator-owned mutable state uses module
/// visibility and is protected by convention: other types should observe these properties, not
/// mutate them.
@MainActor
final class SuggestionCoordinator: ObservableObject {
    /// Coordinator-owned state machine values. Tests inspect these directly, but no UI subscribes
    /// to them, so keeping them as plain properties avoids unrelated menu re-renders.
    var state: SuggestionDebugState = .idle
    var overlayState: OverlayState = .hidden(reason: "Overlay idle.")
    var latestGenerationNumber: UInt64?
    /// True while the latest focus snapshot carried host-owned marked text (system inline
    /// prediction or IME composition); see `SuggestionCoordinator+HostMarkedText.swift`.
    var isHoldingForHostMarkedText = false
    /// Work id of a generation re-issued from the word boundary after a seam misspelling, so the
    /// retry's own result is judged once and never retried again.
    @Published var visualContextStatus: VisualContextStatus = .idle
    @Published var latestVisualContextText: String?
    @Published var totalTabAcceptedWordCount: Int = 0

    // Core collaborators. The coordinator depends on capability-shaped protocols here so its
    // orchestration logic stays separated from concrete service implementations.
    let permissionManager: any SuggestionPermissionProviding
    /// Provides the initial Low Power Mode state and subsequent transitions.
    let lowPowerModeProvider: any SuggestionLowPowerModeProviding
    let focusModel: any SuggestionFocusProviding
    let inputMonitor: any SuggestionInputMonitoring
    let overlayController: any SuggestionOverlayControlling
    let suggestionInserter: any SuggestionInserting
    let suggestionEngine: any SuggestionGenerating
    let suggestionSettings: any SuggestionSettingsProviding
    let clipboardContextProvider: any ClipboardContextProviding
    let clipboardRelevanceFilter: any ClipboardRelevanceFiltering
    let visualContextCoordinator: any VisualContextCoordinating
    let interactionState: SuggestionInteractionState
    let workController: SuggestionWorkController
    let baseConfiguration: SuggestionConfiguration
    let userDefaults: UserDefaults
    /// The shipped configuration with the Speed pane's toggles applied (see `SpeedSettings`).
    var configuration: SuggestionConfiguration {
        SpeedSettings.applied(to: baseConfiguration, defaults: userDefaults, autoTuner: latencyAutoTuner)
    }
    let overlayPresenter: SuggestionOverlayPresenter
    let logger: SuggestionDebugLogger
    /// Drives the typo gate before each prediction. Owned at app scope (constructed once in
    /// `GhostypeAppEnvironment`) so the underlying `NSSpellChecker` document tag persists across the
    /// coordinator's lifetime instead of churning per keystroke.
    let spellChecker: CurrentWordSpellChecker
    /// Always-on quality counters (shown / suppressed / accepted). The router counts generation
    /// outcomes; the coordinator owns the display-time and acceptance events only it can see.
    let qualityMetricsStore: SuggestionQualityMetricsStore
    /// Per-day accepted word counts. The coordinator notifies it from the same place it bumps
    /// the all-time total, so the two can never disagree.
    let dailyCompletionStats: DailyCompletionStats
    /// Frequency-ranked correction source (SymSpell). Used first for the correction word, with
    /// `spellChecker` as the fallback while its index is still loading or when it has no suggestion.
    let symSpellCorrector: SymSpellCorrector
    /// Chooses at most one enabled SymSpell language from the text surrounding the typo. Ambiguous
    /// contexts return nil so correction ranking falls back to the system spell checker.
    let spellingLanguageResolver: SpellingLanguageResolver

    /// Optional first-look hook the emoji picker installs to observe the keystroke stream. Called at
    /// the very top of `handleInputEvent`, before any suggestion logic. Returns `true` when an emoji
    /// capture is involved with this key, in which case the coordinator stands down so ghost text does
    /// not compete with the picker. It never consumes keys here (the listen-only observer cannot);
    /// consumption happens through `InputMonitor.emojiCaptureKeyDecider`.
    var emojiInputObserver: ((CapturedInputEvent) -> Bool)?

    static let totalTabAcceptedWordCountDefaultsKey = "ghostypeTotalAcceptedWordCount"

    // Combine subscriptions are the coordinator's remaining direct mutable bookkeeping.
    // Async work and active-session storage now live in dedicated collaborators below.
    var cancellables = Set<AnyCancellable>()
    var settingsSnapshot: SuggestionSettingsSnapshot
    /// Last completed round trip per backend, retained across keystrokes. Keeping this separate lets
    /// a slow HTTP backend retain an appropriate debounce without leaking that latency into the
    /// in-process engines.
    var lastLatencyByEngine: [SuggestionEngineKind: Int] = [:]
    /// Rolling latency tracker for Speed auto-tune (see `LatencyAutoTuner`). Fed from the same
    /// completion path that updates `lastLatencyByEngine`, so the auto-tune decision always
    /// reflects the most recent requests.
    var latencyAutoTuner = LatencyAutoTuner()
    /// Latency to the first streamed text of the most recent requests per backend: what starting a
    /// request costs once the KV prefix is warm. `DebouncePolicy` prefers it, because a superseded
    /// request stops at its next token while a debounce delays every keystroke. Recorded once per
    /// work item (`firstTextRecordedWorkID`), only for the request that is still current, and read
    /// as the median of the last few so one cache miss (a context refresh re-decoding a whole
    /// section) cannot put the next keystroke behind the slow tier.
    var recentFirstTextLatenciesByEngine: [SuggestionEngineKind: [Int]] = [:]
    var firstTextRecordedWorkID: UInt64?

    func recordFirstTextLatency(_ milliseconds: Int, engine: SuggestionEngineKind) {
        // Same floor as the full-generation latency signal (Phase 1): sub-5 ms values are
        // measurement artifacts, not real latencies, and a single one would pin the debounce
        // at 0 for the next three requests.
        guard milliseconds >= 5 else { return }
        recentFirstTextLatenciesByEngine[engine] = Array((recentFirstTextLatenciesByEngine[engine, default: []] + [milliseconds]).suffix(3))
    }

    func typicalFirstTextLatency(engine: SuggestionEngineKind) -> Int? {
        let recent = recentFirstTextLatenciesByEngine[engine, default: []].sorted()
        return recent.isEmpty ? nil : recent[recent.count / 2]
    }
    // Synchronous input/focus callbacks cannot directly `await`, so resets are represented as a
    // barrier task that the next generation must cross before it can ask the runtime for output.
    var cacheResetSequence: UInt64 = 0
    var pendingCacheReset: (sequence: UInt64, task: Task<Void, Never>)?
    /// One accepted clipboard-relevance verdict per (field session, pasteboard state). The verdict
    /// used to be re-evaluated against the live prefix on every request, and because the clipboard
    /// section precedes the typed prefix in the prompt, every flip rewrote the prompt HEAD and
    /// collapsed the engine's reusable common prefix back to zero (a full re-prefill). A pinned
    /// non-nil verdict keeps the prompt head stable for the field session; a nil verdict keeps
    /// re-evaluating because adding nothing to the prompt cannot destabilize the head, and the
    /// clipboard may only become relevant once more text is typed. A new copy (change count) or a
    /// field switch (focus sequence) always re-evaluates. See `pinnedClipboardContext`.
    struct ClipboardPrefaceMemo {
        let focusSequence: UInt64
        let changeCount: Int
        /// The accepted clipboard in full; `value` holds only its relevant lines.
        let raw: String?
        var value: String?
    }

    var clipboardPrefaceMemo: ClipboardPrefaceMemo?
    /// History examples and learned vocabulary sit in the prompt before the caret text. Re-picking
    /// them as the user typed changed that head mid-prompt, so the llama KV cache missed and the
    /// GPU re-read the whole prompt (0.6-3s spikes). Both are pinned per field session instead.
    var historyPin = PromptSectionPin()
    /// Set when the field's first screen excerpt lands; that arrival enriches rather than replaces.
    var visualContextJustAppeared = false
    var vocabularyPin = PromptSectionPin()
    /// Coalescing and monotonic-render state for engine partials. The coordinator owns scheduling
    /// and presentation; the value owns the stream's pure state transitions.
    var suggestionStreamingState = SuggestionStreamingState()

    /// Debug-only, text-free input-to-presentation timing; no separate persistent metrics store.
    var suggestionPresentationTiming = SuggestionPresentationTiming()

    /// Pure interaction policies live for the coordinator's lifetime; the only extra task owns a
    /// delayed stream presentation. Work IDs and cancellation protect it when typing resumes.
    var typingCadence = TypingCadence()
    var dismissalMemory = SuggestionDismissalMemory()
    var delayedStreamPresentation: Task<Void, Never>?

    /// One ordinary on-device request may survive matching keys before it becomes visible.
    /// The value owns text reconciliation; this timer bounds how long the model/AX may lag.
    var typingPrediction: TypingPredictionCandidate?
    var typingPredictionExpiry: Task<Void, Never>?

    /// Monotonic cancellation token for the "wait until the host publishes typed text to AX" loop.
    ///
    /// Keystrokes can arrive faster than Chromium publishes contenteditable updates. Without this
    /// token, every key starts its own delayed polling chain and those chains stack up, each doing
    /// synchronous `refreshNow()` calls on the main actor. Bumping the token makes older chains
    /// no-op before they can perform another expensive AX read.
    var hostPublishPollGeneration: UInt64 = 0
    /// Suppresses single-poll `Supported → Blocked → Supported` flicker on the same focused element
    /// so the overlay does not tear down and rebuild on every transient AX redraw. See
    /// `FocusCapabilityFlickerGate` for the rationale and the reproduction (Apple Calendar event
    /// editor).
    var capabilityFlickerGate = FocusCapabilityFlickerGate()
    /// Correlation ID for the most recently built `SuggestionRequest`. Stamped onto every
    /// state-transition log line so all events tied to one suggestion (debounce → generating →
    /// ready → accepted/rejected) can be joined with a single `jq` filter on `request_id`.
    /// `nil` between sessions; replaced when `+Prediction` builds the next request.
    var latestRequestID: String?
    /// The text before the caret the request now in flight was built from. A base model's
    /// completion is exact text following it, so `GhostSpaceBoundary` reads the model's own word
    /// boundary against it (see `SuggestionResult.spacingIsExact`). Kept beside `latestRequestID`
    /// because both describe the in-flight request, and every reader is already guarded by the
    /// work-id check that makes "in flight" meaningful.
    var latestRequestPrecedingText: String?
    /// All the model saw: a long number in it is not made up.
    var latestRequestPrompt = ""
    /// True once the continuation of the active suggestion has been prefetched, so the extra
    /// generation happens at most once per suggestion however many characters are typed through it.
    /// Cleared whenever the session is torn down or replaced.
    var hasPrefetchedContinuation = false
    /// Set when a full acceptance commits its final chunk; consumed by the next `apply`. Lets the
    /// coordinator drop a regeneration that only re-proposes the just-accepted tail before the host
    /// publishes the insert, the Chromium AX-publish race that otherwise loops accept/regenerate/
    /// accept on the last word. See `SuggestionSessionReconciler.isStaleAcceptanceEcho`.
    var lastAcceptedTail: AcceptedSuggestionTail?

    /// Wall-clock moment of the most recent committed acceptance. The stability gate uses its age
    /// to scope the backward-drift hold: only geometry read shortly after our own insert can be
    /// the stale-frame kind, so older backward corrections stay re-anchorable.
    var lastAcceptanceAt: Date?

    /// Bounded string-only memory of recent suggestions for instant re-show on rollback and
    /// re-entry (see `SuggestionAnchorCache`). `ghostypeAnchorReuseDisabled` is the kill switch.
    var suggestionAnchorCache = SuggestionAnchorCache()
    /// The running continuation prefetch, kept so a request the user is waiting for can stop it.
    var continuationPrefetchTask: Task<Void, Never>?
    static let anchorReuseDisabledDefaultsKey = "ghostypeAnchorReuseDisabled"
    static let speculativePrefetchDisabledDefaultsKey = "ghostypeSpeculativePrefetchDisabled"
    static let continuationPrefetchDisabledDefaultsKey = "ghostypeContinuationPrefetchDisabled"

    /// Expected post-acceptance context. A speculative result may predate the live generation
    /// only when both its writing session and exact text match. A matching draft in a different
    /// conversation must never receive this exemption. The host-publish poll shares that rule.
    var pendingSpeculativeContext: FocusedInputContext? {
        didSet {
            heldSpeculativeResult = nil
            isSpeculationPublished = false
        }
    }

    /// The host published the speculated text while its answer was still being generated. The publish
    /// poll has ended by then, so nothing would deliver an answer held past this point.
    var isSpeculationPublished = false

    /// The answer for `pendingSpeculativeContext` when it arrived before the host published the
    /// text it was built for. Shown once the publish poll confirms that text; it lives only as long
    /// as the bet it answers.
    var heldSpeculativeResult: (result: SuggestionResult, workID: UInt64)?

    /// One bounded next-word request can outlive consumption of its source word. It has its own
    /// work identity so accepting a correction does not cancel the answer being prepared for it.
    /// Normal edits, dismissal, focus changes, and settings changes cancel both work controllers.
    let continuationWorkController = SuggestionWorkController()
    var preparedContinuation: PreparedContinuation?

    /// Pure state for the bounded "keep owning Tab" window after a final-chunk acceptance. The
    /// coordinator continues to own the timer and input-monitor effects around these transitions.
    var postExhaustionAcceptanceState = PostExhaustionAcceptanceState()

    /// Pure state for recognizing a quick second press of the Accept Word key. Only real key presses
    /// feed it; the queued post-exhaustion accept stays a plain one-word accept.
    var doubleTapAcceptanceState = DoubleTapAcceptanceState()

    /// Clock for double-tap timing, in seconds of system uptime. Tests substitute a manual clock so
    /// a busy runner cannot stretch two back-to-back presses past the window.
    var doubleTapUptimeProvider: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// The user's typing history, when the app has one. Optional so test rigs and previews run
    /// without it; the provider itself returns nothing while history is turned off.
    let historyProvider: (any SuggestionHistoryProviding)?
    /// The persistent suggestion memory (accept/reject learning), when the app has one. Optional
    /// for the same reason as the history provider; the recorder gates on its own enable toggle.
    let memoryRecorder: (any SuggestionMemoryRecording)?
    /// The cached learned vocabulary for prompt conditioning. Optional so test rigs run without
    /// it; the provider itself returns nothing while memory is off or for the endpoint engine.
    let memoryContext: (any SuggestionMemoryContextProviding)?
    /// The last answer of `isWritingWithoutDictionary`; it only changes with a finished word.
    var unsupportedLanguageMemo: (sample: String, isUnsupported: Bool)?
    /// The empty field whose context was loaded last, and when (see `preloadEmptyField`).
    var emptyFieldPreload: (session: String, uptime: TimeInterval)?
    /// The window the user just left. Optional like the providers above.
    let recentWindowProvider: (any RecentWindowProviding)?

    /// A screen capture produced new context for `identity`'s field (see `onInjectedContextReady`).
    private func handleVisualContextReady(_ identity: FocusedInputIdentity) {
        guard focusModel.snapshot.context?.identity == identity else { return }
        // The field's first capture adds context to a suggestion that is still right for the
        // text: keep it on screen and let the next request carry the screen section. Hiding it
        // here made every new field start twice (a cold answer, then a second cold rebuild).
        if visualContextJustAppeared {
            visualContextJustAppeared = false
            if interactionState.activeSession == nil {
                schedulePredictionForCurrentFocusIfPossible(matching: identity)
            } else if let live = focusModel.snapshot.context {
                prewarmBehindVisibleSuggestion(rawContext: live)
            }
            return
        }
        // The visible suggestion still continues this exact draft: a new message arrived or a page
        // moved. Keep it, and read the new screen text into the model for the next one.
        if let live = focusModel.snapshot.context, visibleSuggestionContinues(live) {
            prewarmBehindVisibleSuggestion(rawContext: live)
            return
        }
        // A host may expose identical URL/title/geometry for two chats. Changed screen text is
        // then our next navigation signal. Retire visible tails as well as cached/async work.
        suggestionAnchorCache = SuggestionAnchorCache()
        clipboardPrefaceMemo = nil
        cancelPredictionWork()
        clearSuggestion()
        hideOverlay(reason: "Overlay hidden because screen context changed.")
        schedulePredictionForCurrentFocusIfPossible(matching: identity)
    }

    /// The page just left was read after this field was prepared. Read it into the model now, or the first
    /// letter waits for it. A suggestion still being written goes first.
    func handleRecentWindowRemembered() {
        guard let live = focusModel.snapshot.context else { return }
        if case .idle = state { prewarmEngineForCurrentField(rawContext: live) } else { prewarmBehindVisibleSuggestion(rawContext: live) }
    }

    /// Reading a changed prompt stops whatever the model is still writing, and the words it had by then
    /// would count as its whole answer. So this waits while the suggestion or its continuation is not
    /// finished; the next request then reads the new screen text itself.
    private func prewarmBehindVisibleSuggestion(rawContext: FocusedInputSnapshot) {
        guard case .ready = state, preparedContinuation == nil || preparedContinuation?.text != nil else { return }
        // A prefetch was built on the old screen text, and a cancelled one is not cached.
        continuationPrefetchTask?.cancel()
        prewarmEngineForCurrentField(rawContext: rawContext)
    }

    /// Whether the visible suggestion was made for the text now in `live`, letters typed through it
    /// included. Two chats can share every identity fact, and then only the draft tells them apart,
    /// so a draft too short to be distinctive does not count (`shouldHoldExcerpt` uses the same 12).
    private func visibleSuggestionContinues(_ live: FocusedInputSnapshot) -> Bool {
        guard overlayState.isVisible, let session = interactionState.activeSession,
              live.precedingText.count >= 12,
              live.sessionIdentity == session.baseContext.sessionIdentity,
              live.trailingText == session.baseContext.trailingText else { return false }
        return live.precedingText
            == session.baseContext.precedingText + session.fullText.prefix(session.consumedCharacterCount)
    }

    /// Examples of the user's past writing for this field, for every request built from it.
    /// Every request kind (ordinary, speculative, continuation, prewarm) passes the same examples so
    /// their prompts share one head and the llama KV cache stays reusable between them.
    func historyExamples(for context: FocusedInputContext) -> [String] {
        historyPin.resolve(session: promptPinSession(context)) {
            historyProvider?.historyExamples(for: context, engine: settingsSnapshot.selectedEngine) ?? []
        }
    }

    /// The window left before this field. Not pinned: it only changes with a switch, and it must
    /// go when its time is up.
    func recentWindow(for context: FocusedInputContext) -> RecentWindowText? {
        recentWindowProvider?.text(typingIn: context.sessionIdentity, screen: visualContextCoordinator.excerpt(for: context))
    }

    /// Learned vocabulary for this request, for every request built from it. Like the history
    /// examples, every request kind passes the same words so their prompts share one head. The
    /// provider owns the endpoint-engine and feature-off gates, so callers never branch.
    /// The vocabulary is per-app: the focused field's bundle identifier selects that app's
    /// learned phrases, with the global aggregate as fallback.
    func learnedVocabulary(for context: FocusedInputContext) -> [String] {
        vocabularyPin.resolve(session: promptPinSession(context)) {
            // Personal dictionary terms lead so the section's character budget never drops them.
            PersonalDictionary.terms(userDefaults) + (memoryContext?.vocabularyForPrompt(
                engine: settingsSnapshot.selectedEngine,
                bundleIdentifier: context.bundleIdentifier
            ) ?? [])
        }
    }

    /// One field session under one engine: the span over which both prompt sections stay pinned.
    private func promptPinSession(_ context: FocusedInputContext) -> String {
        "\(context.focusChangeSequence)|\(context.elementIdentifier)|\(settingsSnapshot.selectedEngine.rawValue)"
    }

    init(
        permissionManager: any SuggestionPermissionProviding,
        lowPowerModeProvider: any SuggestionLowPowerModeProviding,
        focusModel: any SuggestionFocusProviding,
        inputMonitor: any SuggestionInputMonitoring,
        overlayController: any SuggestionOverlayControlling,
        suggestionInserter: any SuggestionInserting,
        suggestionEngine: any SuggestionGenerating,
        suggestionSettings: any SuggestionSettingsProviding,
        clipboardContextProvider: any ClipboardContextProviding,
        clipboardRelevanceFilter: any ClipboardRelevanceFiltering,
        visualContextCoordinator: any VisualContextCoordinating,
        interactionState: SuggestionInteractionState,
        workController: SuggestionWorkController,
        configuration: SuggestionConfiguration,
        spellChecker: CurrentWordSpellChecker,
        symSpellCorrector: SymSpellCorrector,
        spellingLanguageResolver: SpellingLanguageResolver = SpellingLanguageResolver(),
        qualityMetricsStore: SuggestionQualityMetricsStore,
        dailyCompletionStats: DailyCompletionStats,
        historyProvider: (any SuggestionHistoryProviding)? = nil,
        memoryRecorder: (any SuggestionMemoryRecording)? = nil,
        memoryContext: (any SuggestionMemoryContextProviding)? = nil,
        recentWindowProvider: (any RecentWindowProviding)? = nil,
        userDefaults: UserDefaults = .standard
    ) {
        let storedTotalTabAcceptedWordCount = userDefaults.integer(
            forKey: Self.totalTabAcceptedWordCountDefaultsKey)

        self.permissionManager = permissionManager
        self.lowPowerModeProvider = lowPowerModeProvider
        self.focusModel = focusModel
        self.inputMonitor = inputMonitor
        self.overlayController = overlayController
        self.suggestionInserter = suggestionInserter
        self.suggestionEngine = suggestionEngine
        self.suggestionSettings = suggestionSettings
        self.clipboardContextProvider = clipboardContextProvider
        self.clipboardRelevanceFilter = clipboardRelevanceFilter
        self.visualContextCoordinator = visualContextCoordinator
        self.interactionState = interactionState
        self.workController = workController
        self.baseConfiguration = configuration
        self.spellChecker = spellChecker
        self.symSpellCorrector = symSpellCorrector
        self.spellingLanguageResolver = spellingLanguageResolver
        self.qualityMetricsStore = qualityMetricsStore
        self.dailyCompletionStats = dailyCompletionStats
        self.historyProvider = historyProvider
        self.memoryRecorder = memoryRecorder
        self.memoryContext = memoryContext
        self.recentWindowProvider = recentWindowProvider
        self.userDefaults = userDefaults
        settingsSnapshot = suggestionSettings.snapshot
        // These collaborators isolate "how overlay/logging works" from "when the coordinator
        // wants to show state," which keeps the coordinator closer to orchestration code.
        overlayPresenter = SuggestionOverlayPresenter(overlayController: overlayController)
        logger = SuggestionDebugLogger()
        totalTabAcceptedWordCount = max(storedTotalTabAcceptedWordCount, 0)
        visualContextStatus = visualContextCoordinator.status
        latestVisualContextText = visualContextCoordinator.latestExcerpt

        overlayState = overlayController.state

        focusModel.snapshotPublisher
            .sink { [weak self] snapshot in
                self?.handleFocusSnapshotChange(snapshot)
            }
            .store(in: &cancellables)

        permissionManager.inputMonitoringGrantedPublisher
            // `@Published` emits in willSet; deliver after the store so the handler reads the new value.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handlePermissionChange()
            }
            .store(in: &cancellables)

        permissionManager.screenRecordingGrantedPublisher
            // `@Published` emits in willSet; deliver after the store so the handler reads the new value.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.handlePermissionChange()
            }
            .store(in: &cancellables)

        lowPowerModeProvider.lowPowerModeChanges
            .sink { [weak self] _ in
                self?.handleLowPowerModeChange()
            }
            .store(in: &cancellables)

        // The monitor and overlay controller are callback-driven. The coordinator translates those
        // callbacks back into its state-machine methods.
        inputMonitor.onEvent = { [weak self] event in
            self?.handleInputEvent(event) ?? false
        }

        inputMonitor.onSuppressedSyntheticInput = { [weak self] in
            self?.handleSuppressedSyntheticInput()
        }

        // Fail-open preflight for the active accept tap. The tap should only route a matching key
        // into the coordinator while there is visible suggestion UI. We deliberately do not require
        // `.ready` or even an active session here: a background refresh can move `state`, and if the
        // session has gone stale the coordinator still needs one chance to hide the stale overlay
        // before the tap passes the original key through.
        inputMonitor.shouldConsumeAcceptKeyProvider = { [weak self] in
            guard let self else { return false }
            // Keep owning the accept key through the brief post-acceptance regeneration window too,
            // even though the overlay is hidden then. Otherwise a fast follow-up Tab in that gap
            // falls through to the host app as a real Tab and focus jumps out of the field — the
            // "rapid Tab breaks, slow Tab is fine" report. See `armPostExhaustionAcceptance`.
            guard self.overlayState.isVisible || self.postExhaustionAcceptanceState.isArmed else { return false }
            return true
        }

        overlayController.onStateChange = { [weak self] state in
            guard let self else { return }
            self.overlayState = state
            // Only sit in the synchronous keystroke critical path while a suggestion is actually
            // visible. With the overlay hidden, Ghostype observes via a listen-only tap that does
            // not gate event delivery to other apps (issue #328).
            switch state {
            case .visible:
                self.inputMonitor.setAcceptInterceptionActive(true)
            case .hidden:
                self.inputMonitor.setAcceptInterceptionActive(false)
                // A hidden overlay ends any post-exhaustion Tab-ownership window. Every teardown and
                // abort path hides the overlay, so ending the window here is the single catch-all
                // that returns the accept key to the host (and cancels the backstop timer) once the
                // window is genuinely over. The `.exhausted` accept re-arms *after* its own
                // `hideOverlay` call, so this never cancels a window that was just opened.
                self.clearPostExhaustionAcceptanceWindow()
            }
        }

        visualContextCoordinator.onStateChange = { [weak self] status, excerpt in
            guard let self else { return }
            let lostContext = self.latestVisualContextText != nil && excerpt == nil
            self.visualContextJustAppeared = self.latestVisualContextText == nil && excerpt != nil
            self.visualContextStatus = status
            self.latestVisualContextText = excerpt
            // Expired or invalidated screen text must not survive indirectly in a visible tail,
            // cached completion, or late result. New requests can use the live draft immediately.
            if lostContext {
                self.suggestionAnchorCache = SuggestionAnchorCache()
                self.cancelPredictionWork()
                self.clearSuggestion()
                self.hideOverlay(reason: "Overlay hidden because screen context was invalidated.")
                if case .disabled = self.state { return }
                self.state = .idle
            }
        }

        visualContextCoordinator.onInjectedContextReady = { [weak self] identity in
            self?.handleVisualContextReady(identity)
        }
        visualContextCoordinator.refreshContextProvider = { [weak self] in
            self?.currentVisualRefreshContext()
        }

        suggestionSettings.snapshotPublisher
            .dropFirst()
            .sink { [weak self] snapshot in
                self?.handleSuggestionSettingsChange(snapshot)
            }
            .store(in: &cancellables)
    }

    /// Exposes the latest cancellation token for the split extension files.
    var currentWorkID: UInt64 {
        workController.currentWorkID
    }
}
