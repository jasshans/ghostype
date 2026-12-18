import ApplicationServices
import CoreGraphics
import Foundation

/// File overview:
/// Defines the small, semantic input-event vocabulary that the rest of Ghostype uses.
/// `InputMonitor` translates raw global keyboard events into these values so the suggestion
/// pipeline can reason about intent such as "text changed" or "caret moved" instead of
/// platform-specific key codes.

/// Normalized representation of the four modifier keys a Ghostype shortcut can require.
///
/// We don't reuse `CGEventFlags` directly because it carries unrelated bits — caps lock,
/// numeric pad, secondary fn, device-specific flags — that we don't want to participate in
/// shortcut equality. Reducing to a 4-bit mask gives unambiguous storage and comparison.
struct ShortcutModifierMask: OptionSet, Hashable, Sendable, Codable {
    let rawValue: UInt32

    init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    static let command = ShortcutModifierMask(rawValue: 1 << 0)
    static let shift = ShortcutModifierMask(rawValue: 1 << 1)
    static let option = ShortcutModifierMask(rawValue: 1 << 2)
    static let control = ShortcutModifierMask(rawValue: 1 << 3)

    /// Reduces a raw `CGEventFlags` to just the four modifier bits we honor. Anything else
    /// in `flags` (caps lock, fn, numeric pad markers) is intentionally discarded.
    init(eventFlags: CGEventFlags) {
        var mask: ShortcutModifierMask = []
        if eventFlags.contains(.maskCommand) { mask.insert(.command) }
        if eventFlags.contains(.maskShift) { mask.insert(.shift) }
        if eventFlags.contains(.maskAlternate) { mask.insert(.option) }
        if eventFlags.contains(.maskControl) { mask.insert(.control) }
        self = mask
    }

    // Keep persisted modifier masks scalar, matching the existing shortcut defaults.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(UInt32.self)
        self.init(rawValue: raw)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

struct CapturedInputEvent: Equatable {
    /// This enum is intentionally smaller than the raw CGEvent universe.
    /// A reduced vocabulary keeps the suggestion state machine easier to reason about and test.
    enum Kind: String, Equatable {
        case acceptance
        case fullAcceptance
        case cycleAlternatives
        case textMutation
        case navigation
        case shortcutMutation
        case dismissal
        case other
    }

    let kind: Kind
    let keyCode: CGKeyCode
    let characters: String
    let flags: CGEventFlags
    /// True when the system generated this key-down because the key is being held
    /// (`kCGKeyboardEventAutorepeat`). Only the accept tap stamps it: double-tap recognition is the
    /// one consumer that must tell a held Accept Word key apart from a second, separate press.
    let isAutorepeat: Bool

    init(
        kind: Kind,
        keyCode: CGKeyCode,
        characters: String,
        flags: CGEventFlags,
        isAutorepeat: Bool = false
    ) {
        self.kind = kind
        self.keyCode = keyCode
        self.characters = characters
        self.flags = flags
        self.isAutorepeat = isAutorepeat
    }

    var shouldSchedulePrediction: Bool {
        switch kind {
        case .textMutation, .shortcutMutation:
            return true
        default:
            return false
        }
    }

    var shouldClearSuggestion: Bool {
        switch kind {
        case .textMutation, .navigation, .shortcutMutation, .dismissal:
            return true
        case .acceptance, .fullAcceptance, .cycleAlternatives, .other:
            return false
        }
    }
}

/// Why the consuming accept tap let a key reach the host instead of accepting the visible ghost.
///
/// Every decline path in `InputMonitor` maps to one of these values and logs it under the shared
/// `tab-passed-through` stage, the same stage the coordinator uses for its own declines. That makes
/// one `jq 'select(.stage == "tab-passed-through")'` query answer "why did Tab act like Tab" for
/// the whole chain, tap thread included. A decline with no log line is the failure mode this type
/// exists to prevent: the next occurrence would be undiagnosable.
///
/// The raw values are stable log vocabulary, not user-facing text. Renaming one breaks saved `jq`
/// recipes, so treat them like stage names.
enum AcceptTapDeclineReason: String, Equatable, Sendable {
    /// The main actor did not start the accept decision within the tap's time budget, so the key
    /// passed through rather than freezing the keyboard (see `ActiveTapMainActorGate`).
    case mainThreadBudgetExceeded = "main-thread-budget"
    /// `shouldProcessEventsProvider` said Ghostype must not act in the current app or state
    /// (globally disabled, paused, terminal, per-app disabled).
    case processingDisabled = "processing-disabled"
    /// The key was Tab or a bound accept key, but its modifiers did not match the binding resolved
    /// for the focused app, so it was never an accept press.
    case bindingMiss = "binding-miss"
    /// The fail-open preflight reported no visible suggestion (and no armed post-exhaustion
    /// window), so the tap declined to route the key into the coordinator at all.
    case noVisibleSuggestion = "no-visible-suggestion"
    /// No coordinator event handler was installed. Wiring bug if it ever fires.
    case noEventHandler = "no-event-handler"
    /// The coordinator received the press and declined it. Its own `tab-passed-through` line
    /// carries the specific validation reason; this value marks the tap-side half of that pair.
    case coordinatorDeclined = "coordinator-declined"

    /// Stage name shared with coordinator declines in the JSONL stream.
    static let stage = "tab-passed-through"

    /// Tab's key code. Tab is always worth logging: it is the default accept key and the one in
    /// every "Tab acted like Tab" report, even when the user rebound acceptance elsewhere.
    static let tabKeyCode: CGKeyCode = 48

    /// Whether declining this key is worth a log line. Ordinary typing passes through the accept
    /// tap constantly and must stay silent; only Tab and the two bound accept keys can be the
    /// press the user meant as acceptance. The unbound full-accept sentinel (`UInt16.max`) never
    /// equals a physical key code, so it needs no special case.
    static func shouldLog(keyCode: CGKeyCode, acceptKeyCode: CGKeyCode, fullAcceptKeyCode: CGKeyCode) -> Bool {
        keyCode == tabKeyCode || keyCode == acceptKeyCode || keyCode == fullAcceptKeyCode
    }
}
