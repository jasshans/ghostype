import Foundation

/// Compares two captures of the text before the caret when the later one may be a window.
///
/// Focus capture keeps a fixed number of UTF-16 units before the caret
/// (`FocusedInputSnapshot.textWindowUTF16`), so in a longer document every typed character pushes
/// one off the front. The later capture then no longer starts with the earlier one, although
/// nothing but the typed text changed.
nonisolated enum SlidingTextWindow {
    /// Room beyond the expected text: capture rounds the window out to whole characters.
    private static let slack = 8

    /// What `live` adds after `base`, or nil when it is not `base` plus appended text. The front of
    /// `base` may be missing only when `live` fills the window, and only by about as much as was
    /// appended, so an edit earlier in the text still reads as a different document.
    static func appendedText(live: String, base: String, maximumAppendedUTF16: Int) -> Substring? {
        if live.hasPrefix(base) { return live.dropFirst(base.count) }
        guard live.utf16.count >= FocusedInputSnapshot.textWindowUTF16 else { return nil }
        var kept = base.dropFirst()
        for _ in 0..<(maximumAppendedUTF16 + slack) {
            guard !kept.isEmpty else { return nil }
            if live.hasPrefix(kept) { return live.dropFirst(kept.count) }
            kept = kept.dropFirst()
        }
        return nil
    }
}
