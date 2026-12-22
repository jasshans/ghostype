import Foundation

/// Extracts only the clipboard lines that share meaningful tokens with the user's current
/// prefix text. Short clipboard content passes through unchanged; longer content is filtered
/// to the lines most likely to help the autocomplete model.
enum ClipboardContentDistiller {
    private static let compactLineThreshold = 3
    private static let headFallbackCharacters = 300

    /// Returns a distilled version of `clipboard` containing only lines relevant to `prefixText`.
    ///
    /// - Clipboard with ≤3 lines or empty `prefixText` is returned as-is.
    /// - Longer clipboard keeps only lines whose tokens overlap with `prefixText`.
    /// - If no individual line overlaps, the first 300 characters are returned as a head fallback.
    static func distill(clipboard: String, prefixText: String) -> String {
        let lines = clipboard.components(separatedBy: .newlines)
        // The caller passes raw text: blank and divider lines, which sanitizing drops, do not count.
        guard lines.filter(PromptContextSanitizer.containsAlphanumericSignal).count > compactLineThreshold else {
            return clipboard
        }

        let prefixTokens = PromptContextSanitizer.significantTokens(from: prefixText)
        guard !prefixTokens.isEmpty else { return clipboard }

        let relevantLines = lines.filter { line in
            let lineTokens = PromptContextSanitizer.significantTokens(from: line)
            return !lineTokens.isDisjoint(with: prefixTokens)
        }

        if relevantLines.isEmpty {
            return String(clipboard.prefix(headFallbackCharacters))
        }

        return relevantLines.joined(separator: "\n")
    }

    /// `distilled` plus the lines of `clipboard` that have become relevant since. Existing lines stay
    /// in place, and the word being typed does not count yet ("the" may become "Theo"), so the prompt
    /// only changes when a line is really added.
    static func addingRelevantLines(of clipboard: String, to distilled: String, prefixText: String) -> String {
        guard distilled != clipboard else { return distilled }
        let finishedWords = String(prefixText.reversed().drop(while: { $0.isLetter || $0.isNumber }).reversed())
        let prefixTokens = PromptContextSanitizer.significantTokens(from: finishedWords)
        let present = Set(distilled.components(separatedBy: .newlines))
        let added = clipboard.components(separatedBy: .newlines).filter { line in
            !present.contains(line)
                && !PromptContextSanitizer.significantTokens(from: line).isDisjoint(with: prefixTokens)
        }
        return ([distilled] + added).joined(separator: "\n")
    }
}
