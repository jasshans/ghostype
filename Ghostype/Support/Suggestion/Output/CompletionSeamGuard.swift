import Foundation

/// Post-generation guard for visible output failures: junk punctuation runs ("....", "$$$$"),
/// mid-word splices that misspell the joined word ("gre" + "atful"), and correctable misspellings
/// in the first generated word. Showing nothing beats presenting any of these as an insertion.
///
/// The guards separate malformed text from uncertain but potentially useful vocabulary:
///
/// - **Junk run**: a run of four or more identical punctuation/symbol characters inside the
///   completion, unless the run merely extends an identical run the user already has at the caret
///   (continuing an existing `----` divider is legitimate).
/// - **Seam misspelling**: in the mid-word case (caret inside a word, completion starts with word
///   characters), actionable misspellings of the joined word are rejected; unknown vocabulary stays eligible.
/// - **Leading-word misspelling**: when the completion starts a new word, the first generated word
///   is checked only when the caller can both identify it as a typo and offer a correction. This is
///   deliberately narrower than dictionary membership so names, jargon, and model vocabulary still
///   pass through when the native checker has no actionable fix.
///
/// Capitalized and unknown joins can remain visible as word endings without endorsing a whole
/// phrase. Code-like tokens and scripts without space-delimited words retain their normal path.
/// The same presentation decision runs for streamed, final, and cached candidates.
nonisolated enum CompletionSeamGuard {
    /// One explicit spelling result keeps callers from supplying contradictory combinations such
    /// as "typo without a correction callback". The guard only needs to distinguish actionable
    /// typos from unknown-but-uncorrectable vocabulary at a leading-word boundary.
    enum SpellingAssessment: Equatable {
        case known
        case uncorrectableTypo
        case correctableTypo
    }

    enum Verdict: Equatable {
        case allow
        case junkPunctuationRun
        case seamMisspelling(word: String)
        case leadingWordMisspelling(word: String)
        case abandonedWord(word: String)
        case inventedNumber
    }

    /// Streaming must not expose the first generated word until it is complete enough to assess —
    /// with one exception: a streamed word that is already a known dictionary word shows now
    /// instead of waiting a decode step (~15-20 ms) to prove it ended. That means the spelling
    /// lookup now runs per streamed token; it mostly self-limits (a prefix like `ecrir` is not
    /// `.known`), and only a known word is ever shown early — nothing is suppressed on a prefix.
    /// The coordinator memoizes spelling by the exact assembled word, not a blanket permission
    /// for all later partials. Changed letters must be assessed again.
    enum StreamedLeadingWordVerdict: Equatable {
        case wait
        case allow
        case suppress
    }

    /// Identical punctuation/symbol characters in a row that count as junk when freshly introduced.
    private static let junkRunLength = 4

    /// Joined seam words shorter than this are too ambiguous to judge ("a" + "t").
    private static let minimumSeamWordLength = 4

    /// The spelling assessment is injected so the pure rule stays testable and the caller picks the
    /// backend. A single result describes the whole invariant: mid-word seams reject actionable typos,
    /// while newly generated words reject only correctable typos.
    private static func basicVerdict(
        precedingText: String,
        completion: String,
        spellingAssessment: (String) -> SpellingAssessment
    ) -> Verdict {
        if introducesJunkPunctuationRun(precedingText: precedingText, completion: completion) {
            return .junkPunctuationRun
        }

        if let seamWord = misspellingCandidateSeamWord(
            precedingText: precedingText,
            completion: completion
        ), spellingAssessment(seamWord) == .correctableTypo {
            return .seamMisspelling(word: seamWord)
        }

        if case let .candidate(leadingWord, _) = leadingWordProbe(
            precedingText: precedingText,
            completion: completion
        ), spellingAssessment(leadingWord) == .correctableTypo {
            return .leadingWordMisspelling(word: leadingWord)
        }

        return .allow
    }

    /// Leading-word half of the streaming guard. Incomplete first words remain buffered; testing a
    /// prefix such as `ecr` would create false positives and repeating the lookup on every token
    /// would put an AppKit/XPC call on the hot streaming path.
    static func streamedLeadingWordVerdict(
        precedingText: String,
        completion: String,
        spellingAssessment: (String) -> SpellingAssessment
    ) -> StreamedLeadingWordVerdict {
        switch presentation(precedingText: precedingText, completion: completion,
                            isFinal: false, spellingAssessment: spellingAssessment) {
        case .wait: return .wait
        case .suppress: return .suppress
        case .show: return .allow
        }
    }

    /// One decision is consumed by the streaming, final, and cached-result paths. `wordOnly`
    /// records conservative lexical evidence, not a calibrated model probability: an unknown
    /// joined word can offer its ending without endorsing the following phrase.
    enum PresentationDecision: Equatable {
        case wait
        case suppress(Verdict)
        case show(text: String, wordOnly: Bool)
    }

    static func verdict(
        precedingText: String, completion: String,
        spellingAssessment: (String) -> SpellingAssessment
    ) -> Verdict {
        switch presentation(precedingText: precedingText, completion: completion,
                            isFinal: true, spellingAssessment: spellingAssessment) {
        case let .suppress(reason): return reason
        case .show, .wait: return .allow
        }
    }

    /// `repairsMissingSpace` is for engines that lose the space before a new word. A base model writes
    /// its own spaces, and there the repair cut `diss` + `apear` into two words.
    static func presentation(
        precedingText: String, completion: String, isFinal: Bool, repairsMissingSpace: Bool = true, seenText: String = "",
        spellingAssessment: (String) -> SpellingAssessment
    ) -> PresentationDecision {
        if let reason = contentSuppression(precedingText: precedingText, completion: completion, seenText: seenText) {
            return .suppress(reason)
        }
        guard !completion.isEmpty else { return .wait }
        let prefix = CaretWordContext.unfinishedWord(in: precedingText)
        if let prefix, let joined = joinedPresentation(prefix: prefix, completion: completion, isFinal: isFinal,
                                                      repairsMissingSpace: repairsMissingSpace, spellingAssessment: spellingAssessment) {
            return joined
        }
        // A generated boundary cannot silently abandon a fragment. Repeating that fragment as
        // the beginning of a longer new word catches `roo` + ` room`, even when a dictionary
        // happens to recognize `roo`. A known completed word such as `car` may still start a phrase.
        if let prefix, completion.first?.isWhitespace == true {
            let firstWord = String(completion.drop(while: { $0.isWhitespace }).prefix(while: { $0.isLetter }))
            let repeatsFragment = firstWord.count > prefix.count
                && firstWord.lowercased().hasPrefix(prefix.lowercased())
            if repeatsFragment || spellingAssessment(prefix) == .correctableTypo {
                return .suppress(.abandonedWord(word: prefix))
            }
        }
        if !isFinal {
            switch leadingWordProbe(precedingText: precedingText, completion: completion) {
            case .incomplete: return .wait
            case let .candidate(word, isComplete: false):
                // Same early show as a mid-word ending: a first word that is already a known
                // dictionary word need not wait a decode step to prove it ended. A trailing
                // apostrophe or hyphen (`does'`) may still join more letters, so it keeps waiting,
                // and only a known word is ever shown early; nothing is suppressed on a prefix.
                guard !CaretWordContext.isConnector(completion.last ?? " "),
                      word.count >= minimumSeamWordLength, spellingAssessment(word) == .known else { return .wait }
            case .notApplicable, .candidate: break
            }
        }
        let result = basicVerdict(precedingText: precedingText, completion: completion,
                                  spellingAssessment: spellingAssessment)
        return result == .allow ? .show(text: completion, wordOnly: false) : .suppress(result)
    }

    /// Examines only the lexical token touching the caret. Nil delegates code-like tokens to
    /// the ordinary continuation path; `.wait` means a natural-language word is still arriving.
    private static func joinedPresentation(
        prefix: String, completion: String, isFinal: Bool, repairsMissingSpace: Bool,
        spellingAssessment: (String) -> SpellingAssessment
    ) -> PresentationDecision? {
        guard let first = completion.first, first.isLetter || CaretWordContext.isConnector(first) else { return nil }
        let ending = completion.prefix(while: { $0.isLetter || CaretWordContext.isConnector($0) })
        let following = completion.dropFirst(ending.count).first
        guard following?.isNumber != true, following != "_" else { return nil }
        if !isFinal && (ending.count == completion.count || ending.last.map(CaretWordContext.isConnector) == true) {
            // The word may still be arriving. Waiting for the next token to prove it ended costs a
            // whole decode step (~15-20 ms) before anything is visible, so a stream whose word is
            // already a known dictionary word shows now; a longer word it turns into later
            // (`Monday` -> `Mondays`) only extends the ghost. Fragments and connector endings wait.
            guard ending.count == completion.count, !CaretWordContext.isConnector(ending.last ?? " "),
                  (prefix + ending).count >= minimumSeamWordLength,
                  spellingAssessment(prefix + ending) == .known else { return .wait }
        }
        let word = prefix + ending
        let assessment = spellingAssessment(word)
        if word.first?.isLowercase == true, word.count >= minimumSeamWordLength, assessment == .correctableTypo {
            // Instruction-tuned models sometimes omit the separator after a complete word:
            // `up` + `and ...` became `upand` and hid an otherwise useful prediction. Repair only
            // whole words that are BOTH known independently and whose join is a confirmed typo.
            // Valid joins (`car` + `pet`), unknown vocabulary, and contraction fragments keep
            // their original semantics. The streaming boundary check above ensures `an` cannot
            // authorize a space before the model finishes generating `and`.
            if repairsMissingSpace, isWholeWord(prefix), isWholeWord(ending),
               spellingAssessment(prefix) == .known,
               spellingAssessment(String(ending)) == .known {
                return .show(text: " " + completion, wordOnly: false)
            }
            return .suppress(.seamMisspelling(word: word))
        }
        // Judge the complete joined word, not how many letters the writer has typed. Once `b`
        // + `uild` is a credible word, throwing away ` a spaceship` forces another generation
        // after acceptance and makes the same phrase behave differently at `b`, `bu`, and `bui`.
        // Unknown names and vocabulary still get the conservative ending-only presentation.
        let wordOnly = assessment != .known
        return .show(text: wordOnly ? String(ending) : completion, wordOnly: wordOnly)
    }

    /// A word that separator repair may stand on its own: letters, optionally joined by internal
    /// apostrophes or hyphens. Contractions are common sentence openers (`that` + `we've ...`
    /// arrived from Apple Intelligence with no space), but a connector at either edge (`'t`,
    /// `don'`) marks a fragment of the word being spelled, so `don` + `'t` is never split.
    private static func isWholeWord<S: StringProtocol>(_ token: S) -> Bool {
        guard token.first?.isLetter == true, token.last?.isLetter == true else { return false }
        return token.allSatisfy { $0.isLetter || CaretWordContext.isConnector($0) }
    }

    // MARK: - Junk punctuation runs

    private static func introducesJunkPunctuationRun(
        precedingText: String,
        completion: String
    ) -> Bool {
        var runCharacter: Character?
        var runLength = 0
        var runStartsAtCompletionStart = false
        var index = 0

        for character in completion {
            if character == runCharacter {
                runLength += 1
            } else {
                runCharacter = character
                runLength = 1
                runStartsAtCompletionStart = index == 0
            }
            index += 1

            guard runLength >= junkRunLength,
                  let current = runCharacter,
                  current.isPunctuation || current.isSymbol
            else { continue }

            // A run flush against the seam that continues a run of the same character the user
            // already has at the caret is an existing divider being extended, not fresh junk.
            // It must be a real preceding run (two or more): a sentence that merely ends in "."
            // must not exempt "...." from the completion.
            if runStartsAtCompletionStart, trailingRunLength(of: precedingText, character: current) >= 2 {
                continue
            }
            return true
        }
        return false
    }

    // MARK: - Seam misspellings

    /// The joined word across the caret seam when the mid-word rule applies, or nil when any of
    /// the narrowing conditions exempt it.
    private static func misspellingCandidateSeamWord(
        precedingText: String,
        completion: String
    ) -> String? {
        guard let lastBefore = precedingText.last, lastBefore.isLetter,
              let firstAfter = completion.first, firstAfter.isLetter
        else { return nil }

        let head = trailingLetterRun(of: precedingText)
        let tail = leadingLetterRun(of: completion)
        let seamWord = head + tail

        guard seamWord.count >= minimumSeamWordLength else { return nil }
        // Capitalized joins are usually names or brands the dictionary cannot know.
        guard let firstCharacter = seamWord.first, firstCharacter.isLowercase else { return nil }
        guard !containsCJK(seamWord) else { return nil }
        return seamWord
    }

    private enum LeadingWordProbe {
        case notApplicable
        case incomplete
        case candidate(word: String, isComplete: Bool)
    }

    /// Finds the first lexical word after boundary whitespace or punctuation. Apostrophes and
    /// hyphens between letters remain part of the word (`doesn't`, `state-of-the-art`) so the spell
    /// checker sees the same natural-language token the user sees.
    private static func leadingWordProbe(
        precedingText: String,
        completion: String
    ) -> LeadingWordProbe {
        guard !completion.isEmpty else {
            return .incomplete
        }

        guard let wordStart = completion.firstIndex(where: { $0.isLetter }) else {
            // Whitespace and opening punctuation may arrive before the first streamed word. Digits
            // make the token code/version-like, so the conservative spelling rule does not apply.
            return completion.allSatisfy({ $0.isWhitespace || $0.isPunctuation || $0.isSymbol })
                ? .incomplete
                : .notApplicable
        }

        let boundaryPrefix = completion[..<wordStart]
        guard !boundaryPrefix.contains(where: { $0.isNumber }) else {
            return .notApplicable
        }

        // A digit anywhere in the same whitespace-delimited token makes it code/version-like. Scan
        // the whole token before extracting its leading letter run so `ecrir2` is not misread as the
        // correctable natural-language word `ecrir`.
        let tokenEnd = completion[wordStart...].firstIndex(where: { $0.isWhitespace })
            ?? completion.endIndex
        guard !completion[wordStart..<tokenEnd].contains(where: { $0.isNumber }) else {
            return .notApplicable
        }

        // A bare apostrophe or hyphen can continue the word before the caret (`don` + `'t`). Any
        // other prefix character establishes a real boundary before the generated word.
        if precedingText.last?.isLetter == true,
           boundaryPrefix.allSatisfy({ isWordConnector($0) }) {
            return .notApplicable
        }

        var wordEnd = wordStart
        var endsInDanglingConnector = false
        while wordEnd < completion.endIndex {
            let character = completion[wordEnd]
            if character.isLetter {
                wordEnd = completion.index(after: wordEnd)
                continue
            }
            let next = completion.index(after: wordEnd)
            if isWordConnector(character), next < completion.endIndex,
               completion[next].isLetter {
                wordEnd = next
                continue
            }
            endsInDanglingConnector = isWordConnector(character)
                && next == completion.endIndex
            break
        }

        let word = String(completion[wordStart..<wordEnd])
        let letters = word.filter(\.isLetter)
        let isComplete = wordEnd < completion.endIndex && !endsInDanglingConnector
        guard letters.first?.isLowercase == true,
              !letters.dropFirst().contains(where: { $0.isUppercase }),
              !containsCJK(word) else {
            return .notApplicable
        }
        guard letters.count >= minimumSeamWordLength else {
            return isComplete ? .notApplicable : .incomplete
        }
        return .candidate(word: word, isComplete: isComplete)
    }

    /// Apostrophes and hyphens bind adjacent letter runs into one natural-language token.
    private static func isWordConnector(_ character: Character) -> Bool {
        character == "'" || character == "’" || character == "-"
    }

    private static func trailingRunLength(of text: String, character: Character) -> Int {
        text.reversed().prefix(while: { $0 == character }).count
    }

    private static func trailingLetterRun(of text: String) -> String {
        String(text.reversed().prefix(while: { $0.isLetter }).reversed())
    }

    private static func leadingLetterRun(of text: String) -> String {
        String(text.prefix(while: { $0.isLetter }))
    }

    /// Han, kana, and Hangul ranges; CJK has no space-delimited words, so a "seam word" is not a
    /// meaningful unit there and the spelling dictionaries do not cover these scripts. The
    /// 0x2E80-0x9FFF block already spans the kana ranges, so they are not listed separately.
    private static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF65...0xFF9F:
                return true
            default:
                return false
            }
        }
    }

    /// Suppressions that depend only on the text, never on spelling: junk runs and invented numbers.
    private static func contentSuppression(precedingText: String, completion: String, seenText: String) -> Verdict? {
        if introducesJunkPunctuationRun(precedingText: precedingText, completion: completion) {
            return .junkPunctuationRun
        }
        if introducesInventedNumber(precedingText: precedingText, completion: completion, seenText: seenText) {
            return .inventedNumber
        }
        return nil
    }

    /// Digits in one phone-number-like run (spaces, dashes, dots, parentheses and `+` may separate
    /// them) at which a number counts as specific enough that a guess would mislead.
    static let inventedNumberDigitThreshold = 7

    /// A model cannot know the writer's phone or account numbers. A long digit run in the completion
    /// is suppressed unless the same digits already appear in what the writer typed or has on screen; short numbers
    /// (years, times, prices) and numeric dates stay eligible. Runs that begin before the caret count as one number,
    /// so finishing "+44 7700" with "900 123" is judged as the whole run.
    static func introducesInventedNumber(precedingText: String, completion: String, seenText: String = "") -> Bool {
        let tailRun = trailingNumberRun(in: precedingText)
        let typedDigits = String(precedingText.filter(\.isASCIIDigit))
        for run in numberRuns(in: completion, carried: tailRun) {
            let digits = run.filter(\.isASCIIDigit)
            guard digits.count >= inventedNumberDigitThreshold else { continue }
            if !typedDigits.contains(digits), !isDateOrAmount(run), !seenText.filter(\.isASCIIDigit).contains(digits) { return true }
        }
        return false
    }

    /// Judges the whole run, so a phone number that merely contains a date-like part still counts.
    private static func isDateOrAmount(_ run: String) -> Bool {
        let day = "(0?[1-9]|[12][0-9]|3[01])", month = "(0?[1-9]|1[0-2])", year = "(19|20)[0-9]{2}"
        let date = "(\(day)\\.\(month)\\.\(year)|\(day)-\(month)-\(year)|\(year)\\.\(month)\\.\(day)|\(year)-\(month)-\(day))"
        let hour = "([01]?[0-9]|2[0-3])"
        // Whole thousands and hundreds only: "722.123.456" and "555-1234" are phone numbers.
        let amount = "[1-9][0-9]{0,2}([. \u{00A0}][0-9]{3})*[. \u{00A0}]000"
        return [
            "\(date)( \(hour))?", "\(day)(\\.\(month))?-\(date)", "\(year) ?- ?\(year)", "\(amount)(-\(amount))?",
            "[1-9][0-9]?00-[1-9][0-9]?00", "\(hour)\\.[0-5][0-9]-\(hour)\\.[0-5][0-9]"
        ].contains { run.range(of: "^(\($0))$", options: .regularExpression) != nil }
    }

    private static func isNumberSeparator(_ character: Character) -> Bool {
        character == " " || character == "-" || character == "." || character == "("
            || character == ")" || character == "+" || character == "\u{00A0}"
    }

    /// The number touching the caret from its first digit on, separators included; empty when the
    /// text does not end in one.
    private static func trailingNumberRun(in text: String) -> String {
        let tail = text.reversed().prefix(while: { $0.isASCIIDigit || isNumberSeparator($0) }).reversed()
        return String(tail.drop(while: { !$0.isASCIIDigit }))
    }

    /// The text of each number-like run in `completion`, with the first run joined to the open
    /// number before the caret.
    private static func numberRuns(in completion: String, carried: String) -> [String] {
        var runs: [String] = []
        var current = carried
        var pendingSeparators = ""
        for character in completion {
            if character.isASCIIDigit {
                current += pendingSeparators + String(character)
                pendingSeparators = ""
            } else if isNumberSeparator(character), !current.isEmpty, pendingSeparators.count < 2 {
                pendingSeparators.append(character)
            } else {
                if !current.isEmpty { runs.append(current) }
                current = ""
                pendingSeparators = ""
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
