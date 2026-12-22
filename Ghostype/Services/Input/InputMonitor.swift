import ApplicationServices
import Foundation
import Logging

/// File overview:
/// Owns the global input event taps used to detect typing, navigation, dismissal keys, `Tab`
/// acceptance, and compatibility-relevant pointer presses. This is the boundary between raw
/// CGEvents and Ghostype's smaller input-event vocabulary.
///
/// `CapturedInputEvent` now lives in `Models/InputModels.swift` so the rest of the app can depend
/// on the semantic event type without importing this event-tap implementation.

/// Snapshot of the key data `InputMonitor` needs after a raw `CGEvent` enters the tap callback.
///
/// Keeping this as a tiny value type lets unit tests exercise tap ownership without constructing
/// synthetic CoreGraphics events. That matters because app-hosted macOS tests can crash in CGEvent
/// allocation/teardown even when the production code path is correct.
struct InputMonitorKeyEvent {
    let keyCode: CGKeyCode
    let characters: String
    let flags: CGEventFlags
    /// Mirrors `kCGKeyboardEventAutorepeat`: the key is being held, not pressed again.
    let isAutorepeat: Bool

    init(keyCode: CGKeyCode, characters: String = "", flags: CGEventFlags = [], isAutorepeat: Bool = false) {
        self.keyCode = keyCode
        self.characters = characters
        self.flags = flags
        self.isAutorepeat = isAutorepeat
    }
}

/// The consuming tap has three possible outcomes for a key-down event.
///
/// `notHandled` means the key was not one of Ghostype's configured accept keys. `passThrough`
/// means it was an accept key but Ghostype declined to consume it. `consume` means the coordinator
/// accepted successfully and the original key event should be swallowed.
enum InputMonitorAcceptTapDecision: Equatable {
    case notHandled
    case passThrough
    case consume
}

/// Installs two taps:
/// - A steady-state `.listenOnly` observer at the head of the chain. Listen-only taps do not gate
///   event delivery on the callback's return, so a slow main actor cannot stall input in unrelated
///   apps (DaVinci Resolve's Spacebar play/pause is the canonical victim of an active tap here — see
///   issue #328). It handles ordinary typing, navigation, dismissal, and pointer observation.
/// - A narrow `.defaultTap` accept tap at the tail, installed only while a suggestion is visible.
///   This is the only path that consumes events, so it also owns acceptance side effects. Keeping
///   insertion and consumption in the same callback prevents the coordinator from hiding the overlay
///   before the tap has decided what to do with the original key.
@MainActor
final class InputMonitor {
    var onEvent: ((CapturedInputEvent) -> Bool)?
    var onSuppressedSyntheticInput: (() -> Void)?

    /// Reports physical pointer-down locations from the existing listen-only tap. The Calendar AX
    /// compatibility guard uses this to pause focus-tree reads before Calendar handles its fragile
    /// date/time disclosure click. No pointer event is consumed or modified.
    var onPointerDown: (@MainActor (CGPoint) -> Void)?

    /// While an emoji capture session is active, the picker controller decides per key whether the
    /// active tap should swallow it (navigation, Return/Tab, Escape) or let it reach the field
    /// (query characters). `.notHandled` means no capture is active, so the accept tap falls through
    /// to its normal accept-key logic. The decision is computed by the observer pass for the same
    /// event, so this closure is a fast, side-effect-free read.
    var emojiCaptureKeyDecider: (@MainActor (InputMonitorKeyEvent) -> InputMonitorAcceptTapDecision)?

    /// Reads the current word-accept binding atomically at event time.
    var acceptanceBindingProvider: @MainActor () -> (keyCode: CGKeyCode, modifiers: ShortcutModifierMask) = {
        (48, [])
    }

    /// Reads the current full-accept binding (key code + required modifiers) from the model at event time.
    var fullAcceptanceBindingProvider: @MainActor () -> (keyCode: CGKeyCode, modifiers: ShortcutModifierMask) = {
        (CGKeyCode(UInt16.max), [])
    }

    /// Reads the global-toggle hotkey at event time. `disabledKeyCode` (UInt16.max) means unbound;
    /// the dedicated toggle tap is torn down whenever the provider returns that sentinel so users
    /// who never set the hotkey pay no per-keystroke cost.
    var globalToggleKeyCodeProvider: @MainActor () -> CGKeyCode = { CGKeyCode(UInt16.max) }

    /// Modifier mask required alongside the global-toggle hotkey. Empty means the bare key.
    var globalToggleKeyModifiersProvider: @MainActor () -> ShortcutModifierMask = { [] }

    /// Fired when a key event matches the configured global-toggle hotkey. Wired to flip the
    /// `isGloballyEnabled` setting; the keystroke is then consumed so the host app never sees it.
    var onGlobalToggleHotkey: (@MainActor () -> Void)?

    /// When false, the observer passes keystrokes through without classifying or notifying the
    /// coordinator. This eliminates per-keystroke overhead in apps where Ghostype will never act
    /// (terminals, globally disabled, per-app disabled).
    var shouldProcessEventsProvider: @MainActor () -> Bool = { true }

    /// Fail-open authorization for routing a matching accept key into the active accept tap.
    /// The tap still consumes only when the coordinator successfully accepts the event; this
    /// preflight keeps stale or misinstalled taps from even attempting acceptance.
    var shouldConsumeAcceptKeyProvider: @MainActor @Sendable () -> Bool = { false }

    private let permissionProvider: @MainActor () -> Bool
    private let suppressionController: InputSuppressionController

    private var observerTap: CFMachPort?
    private var observerRunLoopSource: CFRunLoopSource?

    private var acceptTap: CFMachPort?
    private var acceptRunLoopSource: CFRunLoopSource?
    /// Whether `acceptTap` is currently intercepting, as last verified against the system tap
    /// (`CGEvent.tapIsEnabled`) rather than assumed from our own enable calls. Between suggestions
    /// the tap is disabled rather than destroyed (see `updateAcceptTapState`), so this distinguishes
    /// an intentional pause from the system disabling it on timeout or Secure Input, which the
    /// callback re-enables and the retry cadence keeps re-checking while the tap is wanted.
    private var acceptTapEnabled = false
    private var acceptTapRetryScheduled = false
    /// Names of the other taps being retried; see `keepReenabling`.
    private var tapsAwaitingReenable: Set<String> = []

    /// Dedicated consuming tap for the global-toggle hotkey. Lives independently of the accept tap
    /// because it must fire even when no suggestion is visible — and even when Ghostype is globally
    /// disabled, since the whole purpose of the hotkey is to flip that switch back on.
    private var toggleTap: CFMachPort?
    private var toggleRunLoopSource: CFRunLoopSource?

    /// Read by the consuming taps on `ActiveTapThread` so ordinary keys never wait for the main actor.
    nonisolated let fastPath = ActiveTapFastPathState()

    /// Copies the settings the consuming taps classify keys with. Cheap; called on every observed key
    /// and on every tap state change so binding edits reach the background taps immediately.
    func refreshFastPathSnapshot() {
        fastPath.update(ActiveTapFastPathSnapshot(
            acceptKeyCode: acceptanceBindingProvider().keyCode,
            fullAcceptKeyCode: fullAcceptanceBindingProvider().keyCode,
            toggleKeyCode: globalToggleKeyCodeProvider(),
            captureActive: captureInterceptionActive
        ))
    }

    /// Background-thread entry for the consuming taps. Keys Ghostype cannot consume pass at once;
    /// the rest are decided on the main actor within `ActiveTapMainActorGate.mainThreadBudget`.
    nonisolated func dispatchActiveTap(
        isToggleTap: Bool,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        guard type == .keyDown else {
            // Timeout/user-input disables only need a re-enable; never block on them.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if isToggleTap {
                        _ = self.handleToggleTap(type: type, event: event)
                    } else {
                        _ = self.handleAcceptTap(type: type, event: event)
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }
        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let snapshot = fastPath.read()
        let needsMain = isToggleTap
            ? snapshot.toggleTapNeedsMainActor(keyCode: keyCode)
            : snapshot.acceptTapNeedsMainActor(keyCode: keyCode, flags: event.flags)
        guard needsMain else {
            return Unmanaged.passUnretained(event)
        }
        let outcome = ActiveTapMainActorGate.run { [weak self] in
            guard let self else { return false }
            let result = isToggleTap
                ? self.handleToggleTap(type: type, event: event)
                : self.handleAcceptTap(type: type, event: event)
            return result == nil
        }
        switch outcome {
        case let .answered(consume):
            return consume ? nil : Unmanaged.passUnretained(event)
        case .timedOut:
            // The decision never ran: the main thread was busy past the budget, so this key
            // reaches the host unexamined. With a ghost on screen that is indistinguishable
            // from Ghostype declining the accept, which is why it must leave a log line.
            if isToggleTap {
                GhostypeLogger.app.debug(
                    "Toggle tap passed keyCode=\(keyCode) through: main thread busy past the tap budget"
                )
            } else if AcceptTapDeclineReason.shouldLog(
                keyCode: keyCode,
                acceptKeyCode: snapshot.acceptKeyCode,
                fullAcceptKeyCode: snapshot.fullAcceptKeyCode
            ) {
                Self.logAcceptDecline(
                    .mainThreadBudgetExceeded,
                    keyCode: keyCode,
                    message: "Accept tap passed keyCode=\(keyCode) through: "
                        + "main thread busy past the tap budget, accept decision never ran"
                )
            }
            return Unmanaged.passUnretained(event)
        }
    }

    /// Whether declining this key earns a log line, resolving the current bindings only when the
    /// key is not Tab (Tab always logs; see `AcceptTapDeclineReason.shouldLog`). The providers
    /// read the settings snapshot, so the common typing path stays a single integer comparison.
    private func shouldLogDecline(forKeyCode keyCode: CGKeyCode) -> Bool {
        if keyCode == AcceptTapDeclineReason.tabKeyCode { return true }
        return AcceptTapDeclineReason.shouldLog(
            keyCode: keyCode,
            acceptKeyCode: acceptanceBindingProvider().keyCode,
            fullAcceptKeyCode: fullAcceptanceBindingProvider().keyCode
        )
    }

    /// One structured decline line for the JSONL stream, shared by every accept-tap path that
    /// lets a would-be accept key reach the host. `nonisolated` because the gate-timeout decline
    /// is decided on the tap thread; `GhostypeLogger` is swift-log based and safe to call there.
    /// The level check comes first so the metadata dictionary is never built at the default
    /// `.info` floor, matching `logStage` in the coordinator.
    nonisolated static func logAcceptDecline(
        _ reason: AcceptTapDeclineReason,
        keyCode: CGKeyCode,
        message: @autoclosure () -> String
    ) {
        guard GhostypeLogger.app.logLevel <= .debug else { return }
        GhostypeLogger.app.debug(.init(stringLiteral: message()), metadata: [
            "stage": .string(AcceptTapDeclineReason.stage),
            "decline_reason": .string(reason.rawValue),
            "key_code": .stringConvertible(keyCode)
        ])
    }

    /// Tracks whether the consuming tap currently owns accept-key semantics. This is separate
    /// from "a suggestion exists": the observer should only suppress accept-key callbacks when a
    /// real default tap can make the consume/pass-through decision for that same physical key.
    ///
    /// Internal instead of private so unit tests can exercise observer routing without installing
    /// global event taps.
    var isAcceptTapOwningAcceptKeys = false

    /// The two independent reasons to keep the active tap installed. A visible suggestion needs to
    /// consume the accept key; an in-progress emoji capture needs to consume navigation and commit
    /// keys. Tracking them separately means neither feature removes the tap while the other still
    /// needs it. When both are idle the tap stops owning the accept key at once, is disabled after
    /// `acceptTapIdleDisableSeconds`, and is released after a further idle period (issue #328).
    private var suggestionInterceptionActive = false
    /// Internal (not private) for the same reason as `isAcceptTapOwningAcceptKeys`: tests stage the
    /// "emoji capture open" state directly to exercise observer routing without installing real taps.
    /// Production only mutates this through `setCaptureInterceptionActive(_:)`.
    var captureInterceptionActive = false

    /// Timestamps of the last few physical key-downs already routed through the observer path.
    /// The listen-only observer does not hold events, so the consuming tap can see a key before the
    /// observer has: with a `/today` or `:smile` capture open, the decider then had no decision for
    /// that Tab, passed it to the host (which typed a tab), and the commit's first backspace deleted
    /// that tab instead of the sigil (`/18 Oct 2026`). The consuming tap now routes such a key itself
    /// and the observer skips it; both taps see the same event, so its timestamp identifies it.
    private var routedKeyDownTimestamps: [UInt64] = []

    /// Records `timestamp` as routed. Returns false when that key-down was already routed.
    private func claimKeyDownRouting(_ timestamp: UInt64) -> Bool {
        guard !routedKeyDownTimestamps.contains(timestamp) else { return false }
        routedKeyDownTimestamps.append(timestamp)
        if routedKeyDownTimestamps.count > 16 { routedKeyDownTimestamps.removeFirst() }
        return true
    }

    init(
        permissionProvider: @escaping @MainActor () -> Bool,
        suppressionController: InputSuppressionController
    ) {
        self.permissionProvider = permissionProvider
        self.suppressionController = suppressionController
    }

    /// Installs the observer tap and begins listening for global keyboard activity.
    func start() {
        GhostypeLogger.app.info("Input monitor starting")
        refresh()
    }

    /// Removes both taps and stops observing keyboard events.
    func stop() {
        GhostypeLogger.app.info("Input monitor stopping")
        destroyAcceptTap()
        destroyToggleTap()
        destroyObserverTap()
    }

    /// Re-evaluates whether the observer tap should exist after a permission change.
    /// The accept tap is also torn down if permission was revoked; it gets re-installed lazily
    /// the next time the coordinator presents a suggestion.
    func refresh() {
        if permissionProvider() {
            installObserverTapIfNeeded()
            refreshToggleTap()
        } else {
            destroyAcceptTap()
            destroyToggleTap()
            destroyObserverTap()
        }
    }

    /// Installs or removes the global-toggle tap to match the current binding. Called by the
    /// environment whenever the user changes or clears the toggle hotkey, so the tap's lifetime
    /// tracks "binding exists" without paying for it when nothing is bound.
    func refreshToggleTap() {
        refreshFastPathSnapshot()
        guard permissionProvider() else {
            destroyToggleTap()
            return
        }
        if globalToggleKeyCodeProvider() == Self.disabledKeyCode {
            destroyToggleTap()
        } else {
            installToggleTapIfNeeded()
        }
    }

    private static let disabledKeyCode: CGKeyCode = CGKeyCode(UInt16.max)

    /// How long the accept tap stays enabled after the last suggestion hid. Switching an active tap
    /// off pulls it out of the session tap chain, and an event still on its way through it is lost:
    /// a final-chunk accept runs *inside* this tap's own callback, posts the synthetic insertion to
    /// `.cghidEventTap`, then hides the overlay, and tearing the tap down in that same run-loop turn
    /// once made the last accepted word never reach the host (PR #385, "Fix last tab issue"). The
    /// user's own keystrokes are exposed the same way: toggling the tap around every keystroke of a
    /// burst dropped about one typed character in a hundred in upstream's live TextEdit runs, and
    /// none with the app quit. Two seconds spans a typing burst, so the tap is only switched off
    /// once input has gone quiet, and it also covers the synthetic-insertion drain.
    private static let acceptTapIdleDisableSeconds: TimeInterval = 2
    /// How long a disabled accept tap is kept for its next suggestion before it is released.
    private static let acceptTapReleaseDelaySeconds: TimeInterval = 10
    /// Bumped on every accept-tap state change so only the disable scheduled after the last change runs.
    private var acceptTapStateGeneration: UInt64 = 0

    private var acceptTapWanted: Bool {
        permissionProvider() && (suggestionInterceptionActive || captureInterceptionActive)
    }

    /// Suggestion-overlay reason for the active tap. The coordinator calls this when a suggestion
    /// becomes visible or hidden, so Ghostype only enters the synchronous event path while there is
    /// something to accept.
    func setAcceptInterceptionActive(_ active: Bool) {
        suggestionInterceptionActive = active
        updateAcceptTapState()
    }

    /// Emoji-capture reason for the active tap. The emoji controller calls this when a `:query`
    /// capture opens or closes, so the tap can consume navigation and commit keys for the duration.
    func setCaptureInterceptionActive(_ active: Bool) {
        captureInterceptionActive = active
        updateAcceptTapState()
    }

    /// Installs the active tap when either reason wants it and tears it down otherwise. Recomputes
    /// accept-key ownership: only a visible suggestion claims the accept key at the observer layer.
    /// When the tap exists solely for emoji capture, the observer must keep routing the accept key
    /// (Tab) to the coordinator so the emoji controller — not the suggestion accept path — acts on it.
    private func updateAcceptTapState() {
        let wantsTap = permissionProvider() && (suggestionInterceptionActive || captureInterceptionActive)
        // Only a visible suggestion claims the accept key at the observer layer. When the tap exists
        // solely for emoji capture, the observer must keep routing the accept key (Tab) to the
        // coordinator so the emoji controller — not the suggestion accept path — acts on it. Setting
        // this synchronously (even on teardown) lets the fail-open preflight resume passing keys
        // through immediately.
        isAcceptTapOwningAcceptKeys = wantsTap && suggestionInterceptionActive
        refreshFastPathSnapshot()
        acceptTapStateGeneration &+= 1
        if wantsTap {
            installAcceptTapIfNeeded()
        } else {
            // Defer the disable, so a final-chunk accept's synthetic insertion can drain before the
            // tap stops intercepting (see `acceptTapIdleDisableSeconds`). Re-check both reasons at
            // fire time so a suggestion or an emoji capture that re-armed the tap during the delay
            // keeps it enabled.
            //
            // While typing, a ghost hides and reappears on nearly every keystroke. Destroying the tap
            // each time made the next appearance re-create it, a synchronous WindowServer round trip
            // (~20-30 ms measured upstream) on the main thread right before the ghost could be
            // presented. So the tap is only disabled after a quiet period, never between keystrokes
            // of a burst, and released after a longer idle. A disabled tap intercepts nothing, and
            // accept-key ownership above is already released, so a Tab with no visible suggestion
            // keeps reaching the app while the tap lingers.
            let generation = acceptTapStateGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.acceptTapIdleDisableSeconds) { [weak self] in
                guard let self, generation == self.acceptTapStateGeneration, !self.acceptTapWanted else { return }
                self.disableAcceptTap()
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.acceptTapReleaseDelaySeconds) { [weak self] in
                    guard let self, generation == self.acceptTapStateGeneration,
                          !self.acceptTapWanted, !self.acceptTapEnabled else { return }
                    self.destroyAcceptTap()
                }
            }
        }
    }

    private func installObserverTapIfNeeded() {
        guard observerTap == nil else {
            return
        }

        let mask = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }

            let monitor = Unmanaged<InputMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            return MainActor.assumeIsolated {
                monitor.handleObserverTap(type: type, event: event)
            }
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            GhostypeLogger.app.warning("Failed to create CGEvent observer tap — Input Monitoring permission may be missing")
            return
        }
        GhostypeLogger.app.info("CGEvent observer tap installed (listen-only)")

        observerTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        observerRunLoopSource = source

        if let source {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func installAcceptTapIfNeeded() {
        // Ownership of the accept key is decided by `updateAcceptTapState`, not here, so this method
        // only guarantees the tap exists and is intercepting.
        if let acceptTap {
            CGEvent.tapEnable(tap: acceptTap, enable: true)
            // Verify instead of trusting the local flag. Secure Input (a password field holding
            // the keyboard) disables the system tap, and `tapEnable` during Secure Input is a
            // silent no-op: the flag said enabled while macOS intercepted nothing, so Tab acted
            // like Tab with a ghost on screen and no log line explained it. Reading the real
            // state back keeps the flag honest, and the retry keeps asking while a suggestion
            // still wants the tap, so interception resumes on its own once Secure Input ends.
            let isEnabled = CGEvent.tapIsEnabled(tap: acceptTap)
            if isEnabled, !acceptTapEnabled {
                GhostypeLogger.app.debug("CGEvent accept tap re-enabled")
            }
            acceptTapEnabled = isEnabled
            if !isEnabled {
                GhostypeLogger.app.warning(
                    "CGEvent accept tap still disabled after enable attempt (Secure Input?); retrying"
                )
                scheduleAcceptTapRetry()
            }
            return
        }

        let mask = (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }

            let monitor = Unmanaged<InputMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            return monitor.dispatchActiveTap(isToggleTap: false, type: type, event: event)
        }

        // Tail-append so this tap runs *after* the head-inserted observer. The observer is
        // listen-only and intentionally ignores acceptance keys, so the default tap remains the
        // single place where accept insertion and original-key consumption are decided.
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            GhostypeLogger.app.warning("Failed to create CGEvent accept tap")
            scheduleAcceptTapRetry()
            return
        }
        GhostypeLogger.app.info("CGEvent accept tap installed (active, accept-key only)")

        acceptTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        acceptRunLoopSource = source

        refreshFastPathSnapshot()
        if let source {
            CFRunLoopAddSource(ActiveTapThread.shared.runLoop, source, .commonModes)
        }

        CGEvent.tapEnable(tap: tap, enable: true)
        acceptTapEnabled = true
    }

    /// Stops the accept tap from intercepting without releasing it, so the next visible
    /// suggestion only has to re-enable it.
    private func disableAcceptTap() {
        isAcceptTapOwningAcceptKeys = false
        guard let acceptTap else { return }
        // Disable unconditionally rather than trusting `acceptTapEnabled`: if the flag ever
        // desyncs from the system tap, a skipped disable would leave the tap intercepting while
        // ownership is released. `tapEnable(false)` on a disabled tap is a no-op.
        let wasEnabled = acceptTapEnabled || CGEvent.tapIsEnabled(tap: acceptTap)
        CGEvent.tapEnable(tap: acceptTap, enable: false)
        acceptTapEnabled = false
        if wasEnabled {
            GhostypeLogger.app.debug("CGEvent accept tap disabled")
        }
    }

    /// Retry a transient tap-creation failure while a visible suggestion still needs Tab.
    private func scheduleAcceptTapRetry() {
        guard !acceptTapRetryScheduled else { return }
        acceptTapRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.acceptTapRetryScheduled = false
            guard self.acceptTapWanted else { return }
            self.installAcceptTapIfNeeded()
        }
    }

    /// Asks the system to run `tap` again and reports whether it does; nil when there is no tap.
    private static func reenable(_ tap: CFMachPort?) -> Bool? {
        guard let tap else { return nil }
        CGEvent.tapEnable(tap: tap, enable: true)
        return CGEvent.tapIsEnabled(tap: tap)
    }

    /// Repeats `attempt` until it succeeds or its tap is gone (nil), with one retry loop per `name`:
    /// enabling a tap during Secure Input silently does nothing, and nothing else revives it.
    func keepReenabling(_ name: String, everyMilliseconds interval: Int = 500, attempt: @escaping @MainActor () -> Bool?) {
        guard attempt() == false, tapsAwaitingReenable.insert(name).inserted else { return }
        GhostypeLogger.app.warning("\(name) still disabled after re-enable (Secure Input?); retrying")
        Task { [weak self] in
            repeat {
                try? await Task.sleep(for: .milliseconds(interval))
            } while attempt() == false
            self?.tapsAwaitingReenable.remove(name)
            GhostypeLogger.app.info("\(name) retry finished")
        }
    }

    private func installToggleTapIfNeeded() {
        guard toggleTap == nil else {
            return
        }

        let mask = (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }

            let monitor = Unmanaged<InputMonitor>.fromOpaque(userInfo).takeUnretainedValue()
            return monitor.dispatchActiveTap(isToggleTap: true, type: type, event: event)
        }

        // Head-inserted so the toggle hotkey is decided before any other tap (including the accept
        // tap) gets a chance to consume the keystroke. The callback returns `nil` only when the
        // event matches the bound hotkey, so unrelated keys still drain through to the rest of the
        // chain in their normal order.
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            GhostypeLogger.app.warning("Failed to create CGEvent toggle tap")
            return
        }
        GhostypeLogger.app.info("CGEvent toggle tap installed (active, toggle-hotkey only)")

        toggleTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        toggleRunLoopSource = source

        refreshFastPathSnapshot()
        if let source {
            CFRunLoopAddSource(ActiveTapThread.shared.runLoop, source, .commonModes)
        }

        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func destroyObserverTap() {
        if let source = observerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        observerRunLoopSource = nil

        if let tap = observerTap {
            CFMachPortInvalidate(tap)
        }
        observerTap = nil
    }

    private func destroyAcceptTap() {
        isAcceptTapOwningAcceptKeys = false
        guard acceptTap != nil || acceptRunLoopSource != nil else {
            return
        }
        if let source = acceptRunLoopSource {
            CFRunLoopRemoveSource(ActiveTapThread.shared.runLoop, source, .commonModes)
        }
        acceptRunLoopSource = nil

        if let tap = acceptTap {
            CFMachPortInvalidate(tap)
        }
        acceptTap = nil
        acceptTapEnabled = false
        GhostypeLogger.app.info("CGEvent accept tap removed")
    }

    private func destroyToggleTap() {
        guard toggleTap != nil || toggleRunLoopSource != nil else {
            return
        }
        if let source = toggleRunLoopSource {
            CFRunLoopRemoveSource(ActiveTapThread.shared.runLoop, source, .commonModes)
        }
        toggleRunLoopSource = nil

        if let tap = toggleTap {
            CFMachPortInvalidate(tap)
        }
        toggleTap = nil
        GhostypeLogger.app.info("CGEvent toggle tap removed")
    }

    /// Active toggle tap: consumes a keystroke only when it matches the configured global-toggle
    /// hotkey. The match is intentionally evaluated against the providers (not a cached snapshot)
    /// so a settings change is picked up on the very next keystroke. Runs independently of
    /// `shouldProcessEventsProvider` because the hotkey must work even when Ghostype is globally
    /// disabled — that is its only job.
    func handleToggleTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            GhostypeLogger.app.warning("Toggle tap was disabled by system, re-enabling")
            keepReenabling("Toggle tap") { [weak self] in Self.reenable(self?.toggleTap) }
            return Unmanaged.passUnretained(event)

        case .keyDown:
            if suppressionController.isSynthetic(event) {
                return Unmanaged.passUnretained(event)
            }

            let bound = globalToggleKeyCodeProvider()
            guard bound != Self.disabledKeyCode else {
                return Unmanaged.passUnretained(event)
            }

            let keyCode = keyCode(from: event)
            let modifiers = ShortcutModifierMask(eventFlags: event.flags)
            guard keyCode == bound, modifiers == globalToggleKeyModifiersProvider() else {
                return Unmanaged.passUnretained(event)
            }

            // A held key repeats: still ours to swallow, but one press is one toggle.
            guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return nil }

            onGlobalToggleHotkey?()
            GhostypeLogger.app.debug("Toggle tap consumed keyCode=\(keyCode) modifiers=\(modifiers.rawValue)")
            return nil

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// A timeout means the main thread stalled for about a second; user input means Secure Input
    /// (a password field) took the keyboard. Logged apart so stalls are not overcounted.
    private static func disableReason(_ type: CGEventType) -> String {
        type == .tapDisabledByTimeout ? "timeout" : "user input"
    }

    /// Listen-only observer: classifies the event and notifies the coordinator. The return value
    /// of `onEvent` is ignored here because a listen-only tap cannot drop or modify events.
    /// Consumption of the accept key is handled by the separate active accept tap.
    ///
    /// Internal so tests can lock down which tap owns acceptance without installing real global
    /// event taps.
    func handleObserverTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        refreshFastPathSnapshot()
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            GhostypeLogger.app.warning("Observer tap was disabled by system (\(Self.disableReason(type))), re-enabling")
            keepReenabling("Observer tap") { [weak self] in Self.reenable(self?.observerTap) }
            return Unmanaged.passUnretained(event)

        case .keyDown:
            // Every event the inserter posts carries the synthetic marker. Identity is the only gate:
            // counting expected events instead made a real key that arrived first take the token, so
            // the ghost never reacted to it.
            if suppressionController.isSynthetic(event) {
                onSuppressedSyntheticInput?()
                return Unmanaged.passUnretained(event)
            }

            // Short-circuit before classification when Ghostype won't act on events for the
            // current app. Even though this tap is listen-only, classification still does work
            // on the main actor that we should skip when nothing will use the result.
            guard shouldProcessEventsProvider(), claimKeyDownRouting(event.timestamp) else {
                return Unmanaged.passUnretained(event)
            }

            _ = routeObserverKeyDown(
                InputMonitorKeyEvent(
                    keyCode: keyCode(from: event),
                    characters: event.unicodeString,
                    flags: event.flags
                )
            )
            return Unmanaged.passUnretained(event)

        case .leftMouseDown, .rightMouseDown:
            handleObserverPointerDown(at: event.location)
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Testable pointer path for the listen-only observer tap.
    ///
    /// Production enters through `handleObserverTap`; accepting a value here lets tests verify that
    /// pointer coordinates reach compatibility guards without allocating a CoreGraphics event in the
    /// app-hosted test process.
    func handleObserverPointerDown(at point: CGPoint) {
        onPointerDown?(point)
    }

    /// Testable observer path for semantic key snapshots.
    ///
    /// Production still enters through `handleObserverTap`; this method exists so tests can verify
    /// ownership rules without depending on CoreGraphics event allocation.
    func handleObserverKeyDown(_ keyEvent: InputMonitorKeyEvent) -> CapturedInputEvent? {
        guard shouldProcessEventsProvider() else {
            return nil
        }
        return routeObserverKeyDown(keyEvent)
    }

    /// Active accept tap: only consumes the configured accept keys, so the focused application
    /// never sees them when a suggestion is accepted. All other keys pass through unchanged.
    /// This tap owns acceptance because it can return `nil` for the exact key event that triggered
    /// insertion. The listen-only observer cannot do that safely.
    ///
    /// Internal so tests can verify that successful acceptance returns `nil` for the original key
    /// while declined acceptance passes that key through.
    func handleAcceptTap(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            handleAcceptTapDisabled(type: type)
            return Unmanaged.passUnretained(event)

        case .keyDown:
            // The consuming tap has no suppression countdown of its own (the observer owns that), so
            // it recognizes Ghostype's synthetic insertion events by identity instead. Without this an
            // accept key bound to keyCode 0 (the inserter's placeholder virtualKey) would make the tap
            // swallow our own inserted text. Pass synthetic events straight through.
            if suppressionController.isSynthetic(event) {
                return Unmanaged.passUnretained(event)
            }

            guard shouldProcessEventsProvider() else {
                if shouldLogDecline(forKeyCode: keyCode(from: event)) {
                    Self.logAcceptDecline(
                        .processingDisabled,
                        keyCode: keyCode(from: event),
                        message: "Accept tap passed keyCode=\(keyCode(from: event)) through: "
                            + "processing disabled (mods=\(ShortcutModifierMask(eventFlags: event.flags).rawValue))"
                    )
                }
                return Unmanaged.passUnretained(event)
            }

            // Holding Accept Word repeats its key-down. The flag lets double-tap recognition treat
            // those repeats as one long press instead of a second tap.
            let keyEvent = InputMonitorKeyEvent(
                keyCode: keyCode(from: event),
                characters: event.unicodeString,
                flags: event.flags,
                isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            )
            switch resolveCaptureAwareKeyDown(keyEvent, timestamp: event.timestamp) {
            case .consume:
                return nil
            case .notHandled, .passThrough:
                return Unmanaged.passUnretained(event)
            }

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// The system disabled the accept tap (timeout or user input). Re-enable is unconditional
    /// (the old flag-gated version could leave the tap dead forever), but it is not guaranteed:
    /// during Secure Input it silently does nothing. Verify, keep the flag honest, and let the
    /// retry cadence resume interception once the system allows it again.
    private func handleAcceptTapDisabled(type: CGEventType) {
        guard let acceptTap else { return }
        GhostypeLogger.app.warning("Accept tap was disabled by system (\(Self.disableReason(type))), re-enabling")
        CGEvent.tapEnable(tap: acceptTap, enable: true)
        acceptTapEnabled = CGEvent.tapIsEnabled(tap: acceptTap)
        if !acceptTapEnabled {
            GhostypeLogger.app.warning(
                "Accept tap still disabled after re-enable (Secure Input?); retrying while wanted"
            )
        }
        if acceptTapWanted { scheduleAcceptTapRetry() }
    }

    /// The consuming tap's entry for a physical key-down. While an emoji or macro capture is open, a
    /// key the observer has not routed yet is routed here first, so the capture's decision exists
    /// before the decider is asked (see `routedKeyDownTimestamps`).
    func resolveCaptureAwareKeyDown(_ keyEvent: InputMonitorKeyEvent, timestamp: UInt64) -> InputMonitorAcceptTapDecision {
        if captureInterceptionActive, claimKeyDownRouting(timestamp) {
            _ = routeObserverKeyDown(keyEvent)
        }
        return resolveAcceptKeyDown(keyEvent)
    }

    /// Testable resolution of a keydown at the active tap: the emoji decider wins while a capture is
    /// open, otherwise the suggestion accept-key logic decides. `.notHandled` from the emoji decider
    /// means no capture is active, so the accept-key path takes over. Mirrors `handleAcceptTap`'s
    /// keydown branch without CoreGraphics event allocation.
    func resolveAcceptKeyDown(_ keyEvent: InputMonitorKeyEvent) -> InputMonitorAcceptTapDecision {
        if let emojiCaptureKeyDecider {
            let decision = emojiCaptureKeyDecider(keyEvent)
            if decision != .notHandled {
                return decision
            }
        }
        return handleAcceptKeyDown(keyEvent)
    }

    /// Testable accept-tap path for semantic key snapshots.
    ///
    /// Returning a decision instead of a CoreGraphics callback result keeps the ownership rule easy
    /// to test: a successful coordinator accept is the only path that consumes the original key.
    func handleAcceptKeyDown(_ keyEvent: InputMonitorKeyEvent) -> InputMonitorAcceptTapDecision {
        guard shouldProcessEventsProvider() else {
            if shouldLogDecline(forKeyCode: keyEvent.keyCode) {
                Self.logAcceptDecline(
                    .processingDisabled,
                    keyCode: keyEvent.keyCode,
                    message: "Accept tap passed keyCode=\(keyEvent.keyCode) through: "
                        + "processing disabled (mods=\(ShortcutModifierMask(eventFlags: keyEvent.flags).rawValue))"
                )
            }
            return .passThrough
        }

        // The cycle-alternatives key (Control+Option+Space) rides the same consuming tap as the
        // accept keys: only this tap can swallow the key when the coordinator cycles, and pass it
        // through when there is nothing to cycle to. Accept bindings are checked first so a
        // user-configured binding on the same key still wins.
        let kind: CapturedInputEvent.Kind
        if let acceptKind = acceptanceKind(for: keyEvent) {
            kind = acceptKind
        } else if keyEvent.keyCode == 49, ShortcutModifierMask(eventFlags: keyEvent.flags) == [.control, .option] {
            kind = .cycleAlternatives
        } else {
            if shouldLogDecline(forKeyCode: keyEvent.keyCode) {
                let binding = acceptanceBindingProvider()
                let modifiers = ShortcutModifierMask(eventFlags: keyEvent.flags)
                Self.logAcceptDecline(
                    .bindingMiss,
                    keyCode: keyEvent.keyCode,
                    message: "Accept tap passed keyCode=\(keyEvent.keyCode) through: binding miss "
                        + "(event mods=\(modifiers.rawValue), "
                        + "accept=\(binding.keyCode)/\(binding.modifiers.rawValue))"
                )
            }
            return .notHandled
        }

        // Fail open. A stale accept tap with no visible suggestion should never steal the user's
        // key. When a visible overlay exists, the coordinator remains the final validator and can
        // clean up stale UI before this method passes the original key through.
        guard shouldConsumeAcceptKeyProvider() else {
            Self.logAcceptDecline(
                .noVisibleSuggestion,
                keyCode: keyEvent.keyCode,
                message: "Accept tap declining to consume keyCode=\(keyEvent.keyCode): "
                    + "coordinator reports no visible suggestion"
            )
            return .passThrough
        }

        guard let onEvent else {
            Self.logAcceptDecline(
                .noEventHandler,
                keyCode: keyEvent.keyCode,
                message: "Accept tap declining to consume keyCode=\(keyEvent.keyCode): no event handler"
            )
            return .passThrough
        }

        let capturedEvent = CapturedInputEvent(
            kind: kind,
            keyCode: keyEvent.keyCode,
            characters: "",
            flags: keyEvent.flags,
            isAutorepeat: keyEvent.isAutorepeat
        )
        guard onEvent(capturedEvent) else {
            Self.logAcceptDecline(
                .coordinatorDeclined,
                keyCode: keyEvent.keyCode,
                message: "Accept tap passed keyCode=\(keyEvent.keyCode) through "
                    + "because coordinator declined acceptance"
            )
            return .passThrough
        }

        let eventModifiers = ShortcutModifierMask(eventFlags: keyEvent.flags)
        GhostypeLogger.app.debug(
            "Accept tap consumed keyCode=\(keyEvent.keyCode) modifiers=\(eventModifiers.rawValue)"
        )
        return .consume
    }

    private func routeObserverKeyDown(_ keyEvent: InputMonitorKeyEvent) -> CapturedInputEvent? {
        // While an emoji capture is open, the accept key must reach the observer's `onEvent` so the
        // emoji controller can commit on it. The emoji commit fires from the listen-only observer pass
        // (the accept tap only swallows the key afterward), so suppressing the accept key here — which
        // we do whenever a ghost suggestion is concurrently visible (`isAcceptTapOwningAcceptKeys`) —
        // would freeze the emoji controller out of its own commit key and route Tab to the suggestion
        // accept path instead. Excluding capture from acceptance recognition keeps the emoji picker's
        // "first look at every keystroke" invariant intact even when a suggestion overlay is showing.
        let recognizesAcceptance = isAcceptTapOwningAcceptKeys && !captureInterceptionActive
        let capturedEvent = classify(keyEvent: keyEvent, recognizesAcceptance: recognizesAcceptance)
        // Trace-level so it is free at the default floor; under `-ghostype-debug` every observed key
        // lands in the JSONL stream, which is how a "why did the ghost vanish" report gets answered.
        // Metadata only: this monitor sees every field, secure ones included, and the secure-field
        // gate runs later in the coordinator, so neither the characters nor a printable key's code
        // (which names the character just as well) may reach the on-disk log.
        if GhostypeLogger.app.logLevel <= .trace {
            var metadata: Logger.Metadata = [
                "stage": .string("input-event"),
                "kind": .string(capturedEvent.kind.rawValue),
                "char_count": .stringConvertible(capturedEvent.characters.count)
            ]
            if capturedEvent.kind != .textMutation {
                metadata["key_code"] = .stringConvertible(capturedEvent.keyCode)
            }
            GhostypeLogger.app.trace("Observed key", metadata: metadata)
        }
        guard !capturedEvent.kind.isConsumedByActiveTap else {
            // Acceptance (and alternative cycling) is handled by the active default tap, because
            // only that callback can make insertion and "consume the original key" one atomic
            // decision. Handling one here would apply it twice: once from the observer, once
            // from the active tap. If the active tap is absent, printable accept bindings are
            // classified as ordinary typing.
            return nil
        }

        _ = onEvent?(capturedEvent)
        return capturedEvent
    }

    private func keyCode(from event: CGEvent) -> CGKeyCode {
        CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    }

    /// Reduces a key snapshot into the smaller event categories the suggestion coordinator understands.
    private func classify(keyEvent: InputMonitorKeyEvent, recognizesAcceptance: Bool = true) -> CapturedInputEvent {
        let keyCode = keyEvent.keyCode
        let flags = keyEvent.flags

        // Normalize to just the four bits we care about — `CGEventFlags` also carries caps lock,
        // numeric pad, secondary fn, and device flags that must not influence shortcut equality.
        if recognizesAcceptance, let kind = acceptanceKind(for: keyEvent) {
            return CapturedInputEvent(kind: kind, keyCode: keyCode, characters: "", flags: flags)
        }

        // Control+Option+Space cycles the visible suggestion through its alternatives (n-gram
        // candidates today, beam candidates later). Space is keyCode 49; the exact modifier
        // match keeps Shift+Space and plain Space on their ordinary paths.
        if keyCode == 49, ShortcutModifierMask(eventFlags: flags) == [.control, .option] {
            return CapturedInputEvent(kind: .cycleAlternatives, keyCode: keyCode, characters: "", flags: flags)
        }

        // We classify events by behavior instead of raw key codes alone.
        // That keeps the prediction layer coupled to "what happened" rather than "which key fired."
        if [123, 124, 125, 126].contains(keyCode) {
            return CapturedInputEvent(kind: .navigation, keyCode: keyCode, characters: "", flags: flags)
        }

        // Backspace (51) and forward-delete (117) mutate field content. Return (36) and Keypad
        // Enter (76) intentionally fall through to the dismissal block below alongside Escape.
        // Enter often acts as navigation rather than text input (Find Bar next-match, single-line
        // form submit, chat send), and even in multi-line fields the next character typed will
        // schedule a fresh prediction anyway — regenerating on Enter itself just masks the user's
        // post-Enter action with a stale overlay.
        if [51, 117].contains(keyCode) {
            return CapturedInputEvent(kind: .textMutation, keyCode: keyCode, characters: "", flags: flags)
        }

        // 53 = Escape, 36 = Return, 76 = Keypad Enter.
        if [53, 36, 76].contains(keyCode) {
            return CapturedInputEvent(kind: .dismissal, keyCode: keyCode, characters: "", flags: flags)
        }

        if flags.contains(.maskCommand) {
            // Matched by letter so AZERTY, QWERTZ and Dvorak work. Layouts that type no Latin letters
            // resolve Command shortcuts by key position.
            let letter = keyEvent.characters.lowercased()
            let isMutation = letter.first?.isASCII == true && letter.first?.isLetter == true
                ? ["a", "z", "x", "v"].contains(letter)
                : [0, 6, 7, 9].contains(keyCode)
            let kind: CapturedInputEvent.Kind = isMutation ? .shortcutMutation : .dismissal
            return CapturedInputEvent(kind: kind, keyCode: keyCode, characters: "", flags: flags)
        }

        let characters = keyEvent.characters
        if !characters.trimmingCharacters(in: .controlCharacters).isEmpty {
            return CapturedInputEvent(kind: .textMutation, keyCode: keyCode, characters: characters, flags: flags)
        }

        return CapturedInputEvent(kind: .other, keyCode: keyCode, characters: characters, flags: flags)
    }

    /// True when the key matches the user's configured word-accept binding (keyCode + modifiers),
    /// using the same match the suggestion accept path uses. The emoji picker commits on this key so
    /// its commit stays consistent with accepting a suggestion word instead of hardcoding Tab/Return.
    func isWordAcceptKey(_ keyEvent: InputMonitorKeyEvent) -> Bool {
        acceptanceKind(for: keyEvent) == .acceptance
    }

    private func acceptanceKind(for keyEvent: InputMonitorKeyEvent) -> CapturedInputEvent.Kind? {
        let eventModifiers = ShortcutModifierMask(eventFlags: keyEvent.flags)

        // Read each binding once so its key code and modifiers come from the same resolution.
        let fullAccept = fullAcceptanceBindingProvider()
        let accept = acceptanceBindingProvider()

        // Full-suggestion acceptance takes priority so pressing the full-accept key doesn't
        // silently fall through to word-accept when both are assigned. The bound modifier set must
        // match exactly after normalization, so `Tab` and `Shift+Tab` remain distinct bindings.
        if keyEvent.keyCode == fullAccept.keyCode, eventModifiers == fullAccept.modifiers {
            return .fullAcceptance
        }

        if keyEvent.keyCode == accept.keyCode, eventModifiers == accept.modifiers {
            return .acceptance
        }

        return nil
    }
}

extension InputMonitor: SuggestionInputMonitoring {}
extension InputMonitor: EmojiInputIntercepting {}

private extension CapturedInputEvent.Kind {
    /// Acceptance and alternative cycling are the event families that must be handled by the
    /// consuming tap, not the listen-only observer. The observer can describe these keys, but
    /// it cannot stop them.
    var isConsumedByActiveTap: Bool {
        self == .acceptance || self == .fullAcceptance || self == .cycleAlternatives
    }
}

private extension CGEvent {
    var unicodeString: String {
        var length: Int = 0
        keyboardGetUnicodeString(maxStringLength: 0, actualStringLength: &length, unicodeString: nil)
        guard length > 0 else {
            return ""
        }

        // Core Graphics fills a caller-provided UTF-16 buffer here, so we allocate manually and
        // then construct a Swift `String` from those code units. This is one of the common places
        // where Swift code still has to interact with C-style memory management explicitly.
        let buffer = UnsafeMutablePointer<UniChar>.allocate(capacity: length)
        defer {
            buffer.deallocate()
        }

        keyboardGetUnicodeString(maxStringLength: length, actualStringLength: &length, unicodeString: buffer)
        return String(utf16CodeUnits: buffer, count: length)
    }
}
