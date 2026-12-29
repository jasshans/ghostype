import Foundation

/// File overview:
/// Pure decision rule for the typo gate that runs before each prediction. Extracted from
/// `SuggestionCoordinator` so the "suppress vs correct vs proceed" logic is unit-testable without
/// `NSSpellChecker` or a live AX snapshot: the coordinator passes the spell-check behaviors in as
/// closures, and tests pass deterministic stubs.
nonisolated enum TypoGateDecision: Equatable {
    /// No correction to offer for the current word. Proceed with a normal continuation.
    case proceed
    /// The just-finished word looks misspelled and a correction is available. Offer it as a
    /// replace-the-word suggestion the user accepts with Tab; `word` is the typo to replace and the
    /// accept path recomputes the edit from live text.
    case offerCorrection(word: String, correctedWord: String)
}

enum TypoGate {
    /// The user settings that shape the gate decision.
    struct Settings {
        let offerTypoCorrections: Bool
    }

    /// Resolves the gate decision for the trailing word of `precedingText`.
    ///
    /// A correction is only ever offered, never applied: Ghostype does not change the user's text
    /// without Tab. A flagged word with no correction (a name, a word in another language) no longer
    /// hides predictions either; it proceeds like any other word. `isTypo` and `bestCorrection` are
    /// injected so this stays pure: in production they wrap `CurrentWordSpellChecker`; in tests they
    /// are stubs. Before a delimiter nothing is eligible: a partial word reaches the engine unchanged.
    static func resolve(
        precedingText: String,
        settings: Settings,
        isTypo: (String) -> Bool,
        bestCorrection: (String) -> String?
    ) -> TypoGateDecision {
        // Tolerates one trailing space so a just-finished word keeps its green correction offer.
        guard settings.offerTypoCorrections,
              let current = CaretWordContext.committedWord(in: precedingText),
              isTypo(current.word),
              let corrected = bestCorrection(current.word) else {
            return .proceed
        }
        return .offerCorrection(word: current.word, correctedWord: corrected)
    }

    /// Whether the finished `word` before the caret is probably a name: it has a capital inside a
    /// sentence, or it is written with a capital elsewhere in `otherText`. German writes every noun
    /// with a capital, so there only the second sign counts.
    /// shortcut: a capitalised typo inside a sentence ("on Teusday") is taken for a name too; tell them
    /// apart with a list of names if people miss that correction.
    static func looksLikeName(_ word: String, precedingText: String, otherText: String, isGerman: Bool) -> Bool {
        let before = precedingText.range(of: word, options: .backwards).map { precedingText[..<$0.lowerBound] } ?? ""
        let sentence = before.reversed().drop { $0 == " " || $0 == "\u{00A0}" }
        if !isGerman, word.first?.isUppercase == true, let last = sentence.first,
           last.isLetter || last.isNumber || last == "," || last == ".",
           !SentenceBoundaryClassifier.endsSentence(String(before)) {
            return true
        }
        return "\(before) \(otherText)".split { !$0.isLetter }.contains {
            $0.first?.isUppercase == true && TypoCaseTransfer.sameLetters(String($0).lowercased(), word.lowercased())
        }
    }
}
