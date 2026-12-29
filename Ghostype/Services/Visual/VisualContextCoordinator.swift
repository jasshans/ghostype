import Foundation
import Logging

/// File overview:
/// Owns the screenshot-derived prompt-augmentation lifecycle for the currently focused input.
/// This service manages one field-scoped visual-context session at a time and reports state back
/// to `SuggestionCoordinator`, which remains responsible for deciding when to schedule prediction.
@MainActor
final class VisualContextCoordinator {
    /// The coordinator consumes these callbacks to mirror service state into published UI state
    /// without taking back ownership of the visual-context task lifecycle.
    var onStateChange: ((VisualContextStatus, String?) -> Void)?
    var onInjectedContextReady: ((FocusedInputIdentity) -> Void)?
    var refreshContextProvider: (() -> FocusedInputSnapshot?)?
    /// The writer left this field or conversation: its last screen text and the last thing typed there.
    var onConversationLeft: ((_ field: FocusedInputSnapshot, _ screen: String, _ written: String) -> Void)?
    /// The active field as last seen, and the last draft long enough to say something (sending empties it).
    private var activeField: FocusedInputSnapshot?
    private var lastWritten = ""

    private let screenshotContextGenerator: any ScreenshotContextGenerating
    private let screenRecordingPermissionProvider: @MainActor () -> Bool
    private let refreshIntervalNanoseconds: UInt64
    private let excerptLifetimeNanoseconds: UInt64
    private let now: () -> TimeInterval
    private var configuration = VisualContextConfiguration.default
    private var refreshTask: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var excerptCapturedAt: TimeInterval?
    private var activeSessionIdentity: FocusedInputSessionIdentity?
    /// Refreshes in a row that found the same draft and brought no new excerpt; see `refreshDelayNanoseconds`.
    private var idleRefreshes = 0
    /// The draft the pending refresh compares with.
    private var refreshDraft = ""
    /// Set when typing ends an idle stretch: the next capture is used even in the middle of typing.
    private var adoptsNextCapture = false

    private(set) var status: VisualContextStatus = .idle
    private(set) var latestExcerpt: String?

    private var activeAugmentationSession: FocusedInputAugmentationSession?
    private var visualContextTask: Task<Void, Never>?

    /// Debounce state for the capture pipeline. `pendingStartContext` is the field whose start is
    /// currently waiting out the settle delay; a matching repeat call is ignored so a churning focus
    /// doesn't keep re-arming the timer.
    private var pendingStartTask: Task<Void, Never>?
    private var pendingStartContext: FocusedInputSnapshot?
    private static let sessionStartSettleNanoseconds: UInt64 = 250_000_000

    private static let permissionMissingReason =
        "Screen Recording permission is required for screenshot-derived prompt context."

    init(
        screenshotContextGenerator: any ScreenshotContextGenerating,
        screenRecordingPermissionProvider: @escaping @MainActor () -> Bool,
        refreshIntervalNanoseconds: UInt64 = 3_000_000_000,
        // A lapsed excerpt drops out of the prompt and returns with the next capture, and each
        // change re-decodes ~1,000 tokens (1-2 s). Outliving several failed or slow refreshes keeps
        // the prompt head stable; a real screen change still swaps it on the next capture.
        excerptLifetimeNanoseconds: UInt64 = 30_000_000_000,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.screenshotContextGenerator = screenshotContextGenerator
        self.screenRecordingPermissionProvider = screenRecordingPermissionProvider
        self.refreshIntervalNanoseconds = refreshIntervalNanoseconds
        self.excerptLifetimeNanoseconds = excerptLifetimeNanoseconds
        self.now = now
    }

    /// Starts one screenshot-derived augmentation session per focused field.
    /// This is intentionally scoped to field identity rather than text generation number because
    /// the screenshot context should survive normal typing inside the same input.
    ///
    /// Field identity is checked using both `elementIdentifier` and `focusChangeSequence`.
    /// `elementIdentifier` alone is unreliable because macOS can recycle `CFHash` values
    /// across unrelated AX elements. The monotonic `focusChangeSequence` counter provides a
    /// guaranteed-unique signal that the focus tracker actually observed a new element.
    func startSessionIfNeeded(
        for snapshotContext: FocusedInputSnapshot,
        configuration: VisualContextConfiguration = .default
    ) {
        guard !snapshotContext.isSecure else {
            cancel(resetState: true)
            return
        }
        if self.configuration != configuration {
            cancel(resetState: true)
            self.configuration = configuration
        }
        // Surface facts can change even when an app reuses its composer and AX handle. Drop the
        // old excerpt synchronously; the settle delay below must never expose another chat's text.
        if let previous = activeSessionIdentity ?? pendingStartContext?.sessionIdentity,
           previous != snapshotContext.sessionIdentity {
            cancel(resetState: true)
        }
        // Coalesce repeated calls for the same field (active or already pending) so a flapping focus
        // can't restart the pipeline. The decision is pure so the invariants stay unit-testable.
        let incoming = VisualContextFieldIdentity(
            elementIdentifier: snapshotContext.elementIdentifier,
            focusChangeSequence: snapshotContext.focusChangeSequence
        )
        let decision = VisualContextStartCoalescer.decide(
            incoming: incoming,
            active: activeAugmentationSession.map {
                VisualContextFieldIdentity(elementIdentifier: $0.elementIdentifier, focusChangeSequence: $0.focusChangeSequence)
            },
            activeIsBlockedOnScreenRecording: activeIsBlockedOnScreenRecording,
            hasScreenRecordingPermission: screenRecordingPermissionProvider(),
            pending: pendingStartContext.map {
                VisualContextFieldIdentity(elementIdentifier: $0.elementIdentifier, focusChangeSequence: $0.focusChangeSequence)
            }
        )

        switch decision {
        case .ignore:
            resumeFrequentRefresh(ifDraftMovedOnTo: snapshotContext.precedingText)
            if activeAugmentationSession != nil { noteActiveField(snapshotContext) }
            return
        case .recoverPermissionThenStart:
            cancel(resetState: true)
        case .start:
            break
        }

        // Debounce the expensive screenshot -> OCR -> cleanup pipeline. Chromium/Electron apps
        // flap the focused AX element (lose and re-acquire it), calling this repeatedly with a
        // churning focusChangeSequence. Coalescing (above) plus a short settle window runs the
        // pipeline once focus is stable instead of once per flap — the retrigger storm in #280.
        cancel(resetState: true)
        scheduleSessionStart(for: snapshotContext)
    }

    /// Whether the active session is currently parked on missing Screen Recording permission, so a
    /// permission grant for the same field should restart it rather than be ignored as a duplicate.
    private var activeIsBlockedOnScreenRecording: Bool {
        guard let activeAugmentationSession,
            case .unavailable(let reason) = activeAugmentationSession.status else {
            return false
        }
        return reason.localizedCaseInsensitiveContains("Screen Recording")
    }

    /// Arms a debounced session start. Repeated calls for a churning focus replace the pending
    /// timer, so only the final settled field actually launches the capture pipeline.
    private func scheduleSessionStart(for snapshotContext: FocusedInputSnapshot) {
        pendingStartContext = snapshotContext
        pendingStartTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.sessionStartSettleNanoseconds)
            guard !Task.isCancelled, let self else {
                return
            }
            self.pendingStartTask = nil
            self.pendingStartContext = nil
            self.launchSession(for: snapshotContext)
        }
    }

    /// Launches the screenshot-derived augmentation session for a settled focused field.
    private func launchSession(for snapshotContext: FocusedInputSnapshot) {
        GhostypeLogger.app.debug("Starting visual context session for element \(snapshotContext.elementIdentifier)")
        let hasPermission = screenRecordingPermissionProvider()
        let initialStatus: VisualContextStatus =
            hasPermission
            ? .capturing
            : .unavailable(Self.permissionMissingReason)
        let session = FocusedInputAugmentationSession(
            sessionID: UUID(),
            elementIdentifier: snapshotContext.elementIdentifier,
            focusChangeSequence: snapshotContext.focusChangeSequence,
            status: initialStatus,
            excerpt: nil
        )

        activeAugmentationSession = session
        activeSessionIdentity = snapshotContext.sessionIdentity
        noteActiveField(snapshotContext)
        latestExcerpt = nil
        status = initialStatus
        publishState()

        guard hasPermission else {
            return
        }

        var captureContext = snapshotContext
        if let provider = refreshContextProvider {
            let currentContext = provider()
            guard !Task.isCancelled, activeAugmentationSession?.sessionID == session.sessionID else { return }
            guard screenRecordingPermissionProvider(), let currentContext,
                  currentContext.identity == snapshotContext.identity,
                  currentContext.sessionIdentity == snapshotContext.sessionIdentity, !currentContext.isSecure else {
                cancel(resetState: true)
                return
            }
            captureContext = currentContext
        }
        capture(context: captureContext, session: session)
    }

    /// Keep the last ready excerpt usable during refresh. Capture and OCR never gate generation;
    /// only a completed, still-current result can replace the context used by subsequent requests.
    private func capture(context snapshotContext: FocusedInputSnapshot, session: FocusedInputAugmentationSession) {
        // Age starts before capture, not after OCR: a slow result cannot renew old pixels.
        let capturedAt = now()
        visualContextTask = Task { [weak self] in
            guard let self else {
                return
            }

            do {
                let excerpt = try await screenshotContextGenerator.generateContext(
                    for: snapshotContext,
                    configuration: configuration,
                    onStatusChange: { [weak self] status in
                        self?.setStatus(status, for: session.sessionID)
                    }
                )
                guard !Task.isCancelled else {
                    return
                }
                if let provider = refreshContextProvider {
                    let liveContext = provider()
                    guard activeAugmentationSession?.sessionID == session.sessionID else { return }
                    guard screenRecordingPermissionProvider(), liveContext?.identity == snapshotContext.identity,
                          liveContext?.sessionIdentity == snapshotContext.sessionIdentity,
                          liveContext?.isSecure == false else {
                        cancel(resetState: true)
                        return
                    }
                    if let draft = liveContext?.precedingText, shouldHoldExcerpt(whileTyping: draft, after: snapshotContext.precedingText) {
                        visualContextTask = nil
                        scheduleRefresh(sessionID: session.sessionID, draft: draft)
                        return
                    }
                }

                applyExcerpt(
                    excerpt,
                    for: session.sessionID,
                    identity: snapshotContext.identity,
                    capturedAt: capturedAt
                )
            } catch is CancellationError {
                GhostypeLogger.app.debug("Visual context generation cancelled")
                return
            } catch let error as ScreenshotContextGenerationError {
                GhostypeLogger.app.warning("Visual context generation error: \(error.localizedDescription)")
                setStatus(errorStatus(for: error), for: session.sessionID)
            } catch {
                GhostypeLogger.app.error("Visual context generation failed: \(error.localizedDescription)")
                setStatus(.failed(error.localizedDescription), for: session.sessionID)
            }
            guard !Task.isCancelled, activeAugmentationSession?.sessionID == session.sessionID else { return }
            visualContextTask = nil
            scheduleRefresh(sessionID: session.sessionID, draft: snapshotContext.precedingText)
        }
    }

    /// About 30 s without typing or new screen text stretches the 3 s refresh to 12 s, so a field left
    /// focused does not screenshot its window every 3 s for hours. It never stops: the excerpt must be
    /// renewed well within its lifetime, or the first suggestion after a break has no screen text.
    var refreshDelayNanoseconds: UInt64 {
        idleRefreshes >= 10 ? refreshIntervalNanoseconds * 4 : refreshIntervalNanoseconds
    }

    /// Typing after an idle stretch captures at once: a message may have arrived since the last slow
    /// refresh, and the user is probably answering it.
    private func resumeFrequentRefresh(ifDraftMovedOnTo draft: String) {
        guard idleRefreshes > 0, draft != refreshDraft else { return }
        let wasSlowed = refreshDelayNanoseconds > refreshIntervalNanoseconds
        idleRefreshes = 0
        guard wasSlowed else { return }
        adoptsNextCapture = true
        // No pending timer means a refresh is running; it re-arms itself when it is done.
        guard let refreshTask, let sessionID = activeAugmentationSession?.sessionID else { return }
        refreshTask.cancel()
        scheduleRefresh(sessionID: sessionID, draft: refreshDraft, delay: 0)
    }

    /// One timer per field, rearmed only after capture completes: slow OCR cannot accumulate jobs.
    /// Refresh uses the same engine-specific crop and limits as the initial capture. In particular,
    /// enabling endpoint refresh does not widen what can reach a network request.
    ///
    /// `draft` is the text before the caret at the previous check: when it moved on by typing, this
    /// refresh is skipped, screenshot included.
    private func scheduleRefresh(sessionID: UUID, draft: String, delay: UInt64? = nil) {
        guard refreshContextProvider != nil else { return }
        refreshDraft = draft
        let delay = delay ?? refreshDelayNanoseconds
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled,
                  let session = self.activeAugmentationSession, session.sessionID == sessionID else { return }
            self.refreshTask = nil
            let liveContext = self.refreshContextProvider?()
            // Refreshing AX can synchronously publish a different field and start its session.
            // Never cancel that replacement on behalf of this old timer.
            guard self.activeAugmentationSession?.sessionID == sessionID else { return }
            guard self.screenRecordingPermissionProvider(),
                  let context = liveContext,
                  context.elementIdentifier == session.elementIdentifier,
                  context.focusChangeSequence == session.focusChangeSequence,
                  context.sessionIdentity == self.activeSessionIdentity,
                  !context.isSecure else {
                self.cancel(resetState: true)
                return
            }
            self.idleRefreshes = context.precedingText == draft ? self.idleRefreshes + 1 : 0
            if self.shouldHoldExcerpt(whileTyping: context.precedingText, after: draft) {
                self.scheduleRefresh(sessionID: sessionID, draft: context.precedingText)
                return
            }
            self.capture(context: context, session: session)
        }
    }

    /// Whether the user is in the middle of typing, so the excerpt in use should stay. New screen
    /// text re-decodes everything after it (1-2 s on a hybrid model) and hides the suggestion, and
    /// in a chat or an AI app it can arrive on every refresh. It is adopted at the next pause, or
    /// once the excerpt nears its expiry.
    ///
    /// Two chats can share every identity fact, and then another draft is the only sign of a switch.
    /// So only a draft that clearly continues the previous one counts as typing.
    private func shouldHoldExcerpt(whileTyping live: String, after previous: String) -> Bool {
        guard !adoptsNextCapture, latestExcerpt != nil, let excerptCapturedAt, live != previous, previous.count >= 12,
              now() - excerptCapturedAt < Double(excerptLifetimeNanoseconds) / 1_000_000_000 * 2 / 3 else { return false }
        let shared = zip(live, previous).prefix { $0 == $1 }.count
        return shared >= max(12, previous.count / 2)
            || SlidingTextWindow.appendedText(live: live, base: previous, maximumAppendedUTF16: 200) != nil
    }

    /// Clears screenshot-derived context state and cancels any in-flight capture/OCR work.
    /// `resetState` lets callers choose between:
    /// 1. Fully returning the service to `.idle`
    /// 2. Silently tearing down a prior session because a replacement session is about to start
    func cancel(resetState: Bool) {
        leaveConversation()
        expiryTask?.cancel()
        expiryTask = nil
        excerptCapturedAt = nil
        activeSessionIdentity = nil
        refreshTask?.cancel()
        refreshTask = nil
        idleRefreshes = 0
        adoptsNextCapture = false
        pendingStartTask?.cancel()
        pendingStartTask = nil
        pendingStartContext = nil
        visualContextTask?.cancel()
        visualContextTask = nil
        activeAugmentationSession = nil
        activeField = nil
        latestExcerpt = nil

        if resetState {
            status = .idle
            publishState()
        }
    }

    private func noteActiveField(_ field: FocusedInputSnapshot) {
        activeField = field
        let written = String(field.precedingText.suffix(400))
        if written.count >= 12 { lastWritten = written }
    }

    private func leaveConversation() {
        if let activeField, let latestExcerpt { onConversationLeft?(activeField, latestExcerpt, lastWritten) }
        lastWritten = ""
    }

    /// Returns the ready visual-context excerpt for the provided focused input, if the current
    /// visual-context session still belongs to that same field.
    func excerpt(for context: FocusedInputContext) -> String? {
        expireExcerptIfNeeded()
        guard let activeAugmentationSession,
            activeSessionIdentity == context.sessionIdentity,
            activeAugmentationSession.elementIdentifier == context.elementIdentifier,
            activeAugmentationSession.focusChangeSequence == context.focusChangeSequence,
            activeAugmentationSession.status == .ready
        else {
            return nil
        }

        return activeAugmentationSession.excerpt?.text
    }

    /// Updates only the current augmentation session so stale async screenshot work cannot mutate
    /// the next field after focus changes.
    private func setStatus(_ status: VisualContextStatus, for sessionID: UUID) {
        guard activeAugmentationSession?.sessionID == sessionID else {
            return
        }

        if activeAugmentationSession?.excerpt != nil, status == .capturing || status == .extractingText {
            return
        }
        // Failed/blank captures must not leave an old conversation masquerading as current context.
        if case .unavailable = status {
            activeAugmentationSession?.excerpt = nil
            latestExcerpt = nil
        } else if case .failed = status {
            activeAugmentationSession?.excerpt = nil
            latestExcerpt = nil
        }
        if latestExcerpt == nil {
            excerptCapturedAt = nil
            expiryTask?.cancel()
            expiryTask = nil
        }
        activeAugmentationSession?.status = status
        self.status = status
        publishState()
    }

    /// Commits the generated screenshot excerpt and reports readiness for the still-focused field.
    private func applyExcerpt(
        _ excerpt: VisualContextExcerpt,
        for sessionID: UUID,
        identity: FocusedInputIdentity,
        capturedAt: TimeInterval
    ) {
        guard activeAugmentationSession?.sessionID == sessionID,
            activeAugmentationSession?.elementIdentifier == identity.elementIdentifier,
            activeAugmentationSession?.focusChangeSequence == identity.focusChangeSequence
        else {
            return
        }

        guard now() - capturedAt < Double(excerptLifetimeNanoseconds) / 1_000_000_000 else {
            setStatus(.unavailable("Screen context expired before recognition completed."), for: sessionID)
            return
        }

        // OCR reads an unchanged screen a little differently on every refresh. When the new reading
        // is the same screen as far as `VisualContextExcerptStability` can tell, keep the excerpt in
        // use byte-identical: no navigation signal, and the llama prompt head (and its KV prefix)
        // stays put. The kept text takes the new capture's age, since it still describes the screen.
        let current = activeAugmentationSession?.excerpt
        let adopted: VisualContextExcerpt
        if let current, !VisualContextExcerptStability.isMaterialChange(
            from: current.text, to: excerpt.text, isAppText: current.isAppText && excerpt.isAppText
        ) {
            adopted = current
            if current.text != excerpt.text {
                GhostypeLogger.app.debug("Visual context refresh kept the current excerpt; only OCR jitter changed")
            }
        } else {
            adopted = excerpt
        }
        let changed = current?.text != adopted.text
        // Some apps switch chats without changing the field, title or address; then only the text tells.
        if let current, changed, !RecentWindowMemory.isShown(current.text, on: adopted.text) {
            // A draft still in the field belongs to the chat now on screen.
            if activeField?.precedingText.hasSuffix(lastWritten) == true { lastWritten = "" }
            leaveConversation()
        }
        adoptsNextCapture = false
        activeAugmentationSession?.status = .ready
        activeAugmentationSession?.excerpt = adopted
        status = .ready
        latestExcerpt = adopted.text
        excerptCapturedAt = capturedAt
        scheduleExpiry(sessionID: sessionID, capturedAt: capturedAt)
        GhostypeLogger.app.debug("Visual context ready: \(adopted.text.count) chars")
        publishState()
        if changed {
            idleRefreshes = 0
            onInjectedContextReady?(identity)
        }
    }

    /// Timer-driven expiry updates the UI and request-driven expiry covers a delayed timer. Both
    /// use monotonic uptime so changing the system clock cannot extend an excerpt's lifetime.
    private func expireExcerptIfNeeded() {
        guard let capturedAt = excerptCapturedAt, let session = activeAugmentationSession,
              now() - capturedAt >= Double(excerptLifetimeNanoseconds) / 1_000_000_000 else { return }
        setStatus(.unavailable("Screen context expired; waiting for a fresh capture."), for: session.sessionID)
    }

    private func scheduleExpiry(sessionID: UUID, capturedAt: TimeInterval) {
        expiryTask?.cancel()
        let remaining = max(0, Double(excerptLifetimeNanoseconds) / 1_000_000_000 - (now() - capturedAt))
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) } catch { return }
            guard let self, self.activeAugmentationSession?.sessionID == sessionID,
                  self.excerptCapturedAt == capturedAt else { return }
            self.expireExcerptIfNeeded()
        }
    }

    private func errorStatus(for error: ScreenshotContextGenerationError) -> VisualContextStatus {
        switch error {
        case .unavailable(let message):
            return .unavailable(message)
        case .failed(let message):
            return .failed(message)
        }
    }

    private func publishState() {
        onStateChange?(status, latestExcerpt)
    }
}

extension VisualContextCoordinator: VisualContextCoordinating {}
