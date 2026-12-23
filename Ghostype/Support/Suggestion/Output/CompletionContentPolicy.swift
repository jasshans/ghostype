import Foundation

/// File overview:
/// Content rules for a normalized completion that no font, geometry, or model setting can fix:
/// shapes the eval showed are wrong essentially every time they appear.
///
/// - No word content ("," ":" "." "…"): the model wanted to attach punctuation to the previous
///   word or end a sentence the user is still writing. Six eval cases, all wrong.
/// - Closing punctuation right after the user typed a space ("Best " → ", regards"): accepting
///   would produce "Best ," and the rest is guesswork.
/// - Scaffolding: forum/chat UI residue ("[User 0001]", "12:03 PM · 1 min read · Reply"), stray
///   HTML in prose, and the model talking back about the prompt ("I'm not sure what you mean by…").
/// - Repetition: a short word sequence looping back to back (". Hi S. Hi S. Hi S."), or a few
///   characters looping in text written without spaces ("夜は夜は夜は"), is the model stuck, not a
///   continuation. Measured live on a small base model mid-word: it happens on short
///   partial words with thin context.
/// - Copying: the completion restarts the words the user just wrote (". Hi Sarah, thanks for s"
///   right after "Hi Sarah, thanks for s") or starts a sentence of the text over. Once a second
///   sentence in a row follows the earlier text, the passage is being written out again and copying is
///   right (measured live in a note holding the same paragraph twice, a rule without that exception
///   threw away 168 of 179 completions).
enum CompletionContentPolicy {
    enum Rejection: Equatable {
        case noWordContent
        case punctuationAfterSpace
        case scaffolding
        case repetitiveContent
        case copiesPrecedingText
    }

    /// Words of the text before the caret a completion must repeat to count as copying; shorter
    /// overlaps are ordinary phrasing.
    static let copiedRunWords = 4
    /// Characters before the caret the copied run is taken from.
    static let copySearchWindow = 120
    /// Characters before the caret searched for a sentence the completion starts over.
    static let sentenceSearchWindow = 2000
    /// Words of an earlier sentence that count as a copy when other words come first ("Yes, …").
    static let embeddedCopyWords = 6

    /// Punctuation that closes or continues the previous word and never starts a new one.
    private static let closingPunctuation: Set<Character> = [",", ".", ";", ":", "!", "?", "…"]

    /// Whole words only ("as an airline pilot" is prose), and only a bare "I can't help (with that)" is a refusal.
    private static let metaPhrasePattern = "(^| )("
        + "i'm not sure what you mean|i am not sure what you mean|as a language model|i don't understand the question"
        + #"|as an ai(?=$|[,.]| i )|as an ai (language )?model|as an ai assistant(?=$|[,.])"#
        + #"|i (cannot|can't) help( you)?( with (that|this)( request)?)?(?=$|[,.!;])"#
        + #")(?![\p{L}\p{N}])"#

    static func rejection(for completion: String, precedingText: String) -> Rejection? {
        if !hasWordContent(completion) {
            return .noWordContent
        }
        if startsWithClosingPunctuationAfterSpace(completion, precedingText: precedingText) {
            return .punctuationAfterSpace
        }
        if looksLikeScaffolding(completion, precedingText: precedingText) {
            return .scaffolding
        }
        if isRepetitive(completion) {
            return .repetitiveContent
        }
        if copiesPrecedingText(completion, precedingText: precedingText)
            || restartsSentence(completion, precedingText: precedingText) {
            return .copiesPrecedingText
        }
        return nil
    }

    /// True when a sequence of one to three words repeats itself three or more times in a row, or a
    /// run written without spaces loops on a few characters (see `repeatsCharacterUnit`).
    static func isRepetitive(_ completion: String) -> Bool {
        let words = completion.split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        if words.contains(where: { repeatsCharacterUnit(Array($0)) }) {
            return true
        }
        for period in 1...3 where words.count >= period * 3 {
            var run = 0
            for index in period..<words.count {
                run = words[index] == words[index - period] ? run + 1 : 0
                if run >= period * 2 {
                    return true
                }
            }
        }
        return false
    }

    /// Japanese and Chinese are written without spaces, so a whole clause is one "word" above and a
    /// loop ("夜は夜は夜は…", "李四，李四，李四…", measured on Bonsai 2B) is invisible to the word rule. This
    /// finds a unit of 2–24 characters, carrying a letter, repeated three times back to back. The
    /// letter requirement keeps "10.10.10.10" and similar numbers out; English words that trip it
    /// ("hahaha") are loops anyway.
    static func repeatsCharacterUnit(_ characters: [Character]) -> Bool {
        let longestUnit = min(24, characters.count / 3)
        guard longestUnit >= 2 else { return false }
        for period in 2...longestUnit {
            var run = 0
            for index in period..<characters.count {
                run = characters[index] == characters[index - period] ? run + 1 : 0
                if run >= period * 2, characters[(index - period + 1)...index].contains(where: \.isLetter) {
                    return true
                }
            }
        }
        return false
    }

    /// True when the completion contains the last `copiedRunWords` words before the caret in
    /// order: the model went back and repeated what was just written instead of continuing it.
    /// Punctuation and case are ignored so "s." matches "s"; four words are enough that ordinary
    /// shared phrasing ("thanks for the") never trips it.
    static func copiesPrecedingText(_ completion: String, precedingText: String) -> Bool {
        let words = contentWords(completion)
        let recent = contentWords(String(precedingText.suffix(copySearchWindow)))
        let run = copiedRunWords
        guard words.count >= run, recent.count >= run else { return false }
        let tail = recent.suffix(run).joined(separator: " ")
        for start in 0...(words.count - run) where words[start..<start + run].joined(separator: " ") == tail {
            return true
        }
        return false
    }

    /// True when the sentence being written, completion included, copies an earlier one word for word
    /// from its start. The rule above misses that: a suggestion is shorter than most sentences, so
    /// accepting word after word wrote the same sentence forever.
    ///
    /// The one exception is a passage being written out a second time: the words before this sentence
    /// already followed the earlier one. A third time in a row is a loop again.
    static func restartsSentence(
        _ completion: String, precedingText: String, minimumWords: Int = copiedRunWords, isStillWritten: Bool = false
    ) -> Bool {
        let text = String(precedingText.suffix(sentenceSearchWindow))
        var earlier: [String] = []
        var starts: [Int] = []
        var sentence = text.startIndex
        for index in text.indices where endsSentence(in: text, at: index) {
            let words = contentWords(String(text[sentence...index]))
            if !words.isEmpty { starts.append(earlier.count) }
            earlier += words
            sentence = text.index(after: index)
        }
        let typed = String(text[sentence...])
        let copy = contentWords(typed + completion)
        let all = earlier + copy
        // "I" and "I'" may still become the "I'm" of an earlier sentence.
        let openWord = isStillWritten && completion.last?.isWhitespace == false ? copy.last : nil
        func copies(from offset: Int, _ start: Int) -> Bool {
            let words = copy[offset...], original = all[start...].prefix(words.count)
            guard let openWord else { return words.elementsEqual(original) }
            return words.dropLast().elementsEqual(original.dropLast()) && original.last?.hasPrefix(openWord) == true
        }
        return starts.contains { start in
            if copy.count > embeddedCopyWords,
               (1...copy.count - embeddedCopyWords).contains(where: { copies(from: $0, start) }) { return true }
            guard copy.count >= minimumWords, copies(from: 0, start) else { return false }
            let retyped = zip(earlier.reversed(), earlier[..<start].reversed()).prefix { $0 == $1 }.count
            return retyped < copiedRunWords || retyped >= earlier.count - start
        }
    }

    /// The same from the first word on, for words still being generated: they wait until it is clear
    /// that they say something new, instead of showing up and vanishing at the fourth word.
    static func mayRestartSentence(_ partial: String, for request: SuggestionRequest) -> Bool {
        restartsSentence(partial, precedingText: request.context.precedingText, minimumWords: 1, isStillWritten: true)
    }

    private static func endsSentence(in text: String, at index: String.Index) -> Bool {
        let character = text[index]
        if "-–".contains(character) {
            // " - " joins two clauses; "4-7" and "well-known" do not.
            return index > text.startIndex && text[text.index(before: index)].isWhitespace
        }
        return character.isNewline || "!?:;…—".contains(character) || character.isCJKSentenceTerminator
            || (character == "." && SentenceBoundaryClassifier.isTerminalPeriod(in: text, at: index))
    }

    private static func contentWords(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" })
            .map(String.init)
    }

    static func hasWordContent(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    static func startsWithClosingPunctuationAfterSpace(_ completion: String, precedingText: String) -> Bool {
        guard let last = precedingText.last, last == " " || last == "\t" else { return false }
        guard let first = completion.first else { return false }
        return closingPunctuation.contains(first)
    }

    static func looksLikeScaffolding(_ completion: String, precedingText: String) -> Bool {
        let trimmed = completion.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        // "[User 0001]", "[quote]", "[/b]" and similar bracketed markers opening the completion.
        if trimmed.range(of: #"^\[/?[A-Za-z][A-Za-z0-9 _-]{0,24}\]"#, options: .regularExpression) != nil {
            return true
        }
        // Social/forum UI chrome: several " · " separators in one line.
        if trimmed.components(separatedBy: " · ").count >= 3 {
            return true
        }
        // HTML tags in a field whose own text carries none.
        if trimmed.range(of: #"</?[a-zA-Z][a-zA-Z0-9]*(\s[^<>]*)?>"#, options: .regularExpression) != nil,
           !precedingText.contains("<") {
            return true
        }
        return lowered.range(of: metaPhrasePattern, options: .regularExpression) != nil
    }
}
