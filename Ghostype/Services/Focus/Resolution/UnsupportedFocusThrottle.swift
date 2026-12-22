import Foundation

/// Remembers, briefly, that a Chromium focus holds no editable text, so the next captures skip the
/// deep descendant search that found nothing.
///
/// When Brave, Chrome or an Electron app focuses the page itself (a click on the page, a link,
/// scrolling with Space or the arrow keys), `FocusSnapshotResolver` searches every descendant of the
/// focused web area for an editable. On a real page that is hundreds of synchronous AX round trips
/// on the main thread: measured 2026-12-22 in Brave at a median 31 ms and up to 295 ms per capture,
/// repeated on every key press, while captures in real text fields took about 5 ms.
///
/// Keyed on the focused element and `FocusTracker`'s `focusChangeSequence`. Neither has to change
/// when a click moves typing into a field (Chromium and Electron can keep the same focused wrapper,
/// and the sequence only moves once a field resolves), so every mouse click also clears this memory.
/// The window is short because Chromium builds its accessibility tree lazily, and an editable can
/// appear under the same focused wrapper a moment later. Only slow misses are remembered; a cheap
/// miss costs nothing to repeat.
///
/// A reference type so the value-typed resolver can carry it across captures; owned by
/// `FocusSnapshotResolver`, which `FocusTracker` keeps for the app's lifetime.
@MainActor
final class UnsupportedFocusThrottle {
    /// How long a slow miss is reused while focus stays on the same element.
    static let interval: TimeInterval = 1.0
    /// Misses faster than this are not worth remembering.
    static let slowWalkSeconds: TimeInterval = 0.020

    private var key: Key?
    private var recordedAt: TimeInterval = 0
    private var reason = ""

    private struct Key: Equatable {
        let elementIdentifier: String
        let focusChangeSequence: UInt64
    }

    /// The reason recorded for this focus when a slow miss is still fresh; nil means search again.
    func cachedUnsupportedReason(elementIdentifier: String, focusChangeSequence: UInt64, now: TimeInterval) -> String? {
        guard key == Key(elementIdentifier: elementIdentifier, focusChangeSequence: focusChangeSequence),
              now - recordedAt < Self.interval else { return nil }
        return reason
    }

    /// Records a search result. Only a slow miss is kept; anything else clears the memory.
    func record(
        elementIdentifier: String,
        focusChangeSequence: UInt64,
        unsupportedReason: String?,
        searchSeconds: TimeInterval,
        now: TimeInterval
    ) {
        guard let unsupportedReason, searchSeconds >= Self.slowWalkSeconds else {
            key = nil
            return
        }
        key = Key(elementIdentifier: elementIdentifier, focusChangeSequence: focusChangeSequence)
        recordedAt = now
        reason = unsupportedReason
    }

    func invalidate() {
        key = nil
    }

    // Mirrors DeepGeometryWalkThrottle: keep deallocation off the back-deployment main-actor
    // executor shim, whose StopLookupScope double-frees on macOS 26.
    nonisolated deinit {}
}
