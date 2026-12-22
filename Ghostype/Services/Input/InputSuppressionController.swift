import CoreGraphics
import Foundation

/// File overview:
/// Marks Ghostype's own synthetic key events so inserted suggestions do not recursively trigger
/// the input-monitoring pipeline and cause bogus follow-up completions.
///
/// Think of this as a tiny "ignore my own write" guard. When Ghostype injects accepted text back into
/// the focused app, the global event tap would otherwise observe those synthetic key events and
/// treat them like fresh user typing.
@MainActor
final class InputSuppressionController {
    // Avoids the isolated-deinit back-deploy double-free that crashes app-hosted tests
    // (see SuggestionSettingsModel).
    nonisolated deinit {}

    /// Stamped onto Ghostype's synthetic insertion events so any tap can recognize them by identity.
    /// The consuming accept tap needs this: the inserter posts with `virtualKey: 0`, so if a user binds the accept key to keyCode 0 the accept
    /// tap would otherwise treat our own inserted text as accept-key presses and swallow the
    /// insertion. The value is an arbitrary sentinel; real events default this field to 0.
    static let syntheticEventUserData: Int64 = 0x436F_7461_6262_79

    /// Tags an event Ghostype is about to post so taps can ignore it by identity.
    func markSynthetic(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventUserData)
    }

    /// True when the event carries Ghostype's synthetic-insertion marker.
    func isSynthetic(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventUserData
    }
}
