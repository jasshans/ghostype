import Foundation

/// File overview:
/// Sanitizes auxiliary prompt context that Ghostype did not get from the focused text field itself.
///
/// Clipboard text and OCR text can contain terminal separators, Markdown fences, shell prompts,
/// ANSI color escapes, and other prompt-shaped symbols. Those tokens are not useful semantic
/// context for autocomplete, and small local models can copy them back as output. Keeping this as
/// a pure `Support/` helper makes the policy deterministic, shared, and easy to test.
nonisolated enum PromptContextSanitizer {
    private static let ansiEscapePattern = "\u{001B}\\[[0-?]*[ -/]*[@-~]"
    /// Compiled once: Foundation's string regex API recompiles the pattern on every call,
    /// and sanitize() runs per request on the main actor.
    private static let ansiEscapeRegex = try? NSRegularExpression(pattern: "\u{001B}\\[[0-?]*[ -/]*[@-~]")
    /// Compiled once: collapseInlineWhitespace runs once per line otherwise.
    private static let whitespaceRunRegex = try? NSRegularExpression(pattern: "\\s+")
    /// Regex replacement through the cached compiled pattern. Falls back to the string API
    /// only if a pattern ever failed to compile (impossible for these constants, but keeps
    /// the no-force-try convention used across Support/).
    private static func replacingMatches(
        of regex: NSRegularExpression?,
        patternFallback: String,
        in text: String,
        with template: String
    ) -> String {
        guard let regex else {
            return text.replacingOccurrences(of: patternFallback, with: template, options: .regularExpression)
        }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
    /// Letters, digits, whitespace, and the punctuation and currency signs facts are written with:
    /// a time (6:15), a price ($1,249.00), a date (2024-10-21), a code (WF-1000XM5), a contraction
    /// (don't), a URL, and CJK punctuation (、。「」). Only letters, digits, `@` and `.` used to pass,
    /// so a suggestion copied from the screen read "6 15 PM" and "don t".
    private static let allowedCharacters = CharacterSet.alphanumerics
        .union(.whitespacesAndNewlines)
        .union(.punctuationCharacters)
        .union(CharacterSet(charactersIn: "+$€£¥₹₩¢₽₺₪฿"))
        // Markup and terminal shapes a small model copies back as text: brackets and braces of
        // code and chat logs, backslashes, Markdown emphasis. Backticks, `<`, `>`, `|`, `=`, `~`
        // and box drawing are symbols, never in the sets above.
        .subtracting(CharacterSet(charactersIn: "[]{}\\*"))
    private static let replacementScalar = UnicodeScalar(" ")
    /// Divider runs ("-----", "....", "___") are layout, not text.
    private static let separatorRunPattern = "([^\\p{L}\\p{N}\\s])\\1{2,}"
    private static let separatorRunRegex = try? NSRegularExpression(pattern: separatorRunPattern)

    /// Returns prompt-safe context: prose and the punctuation it is written with, without terminal
    /// escapes, markup shapes, or divider runs.
    ///
    /// Disallowed scalars become spaces instead of being deleted, which preserves word boundaries
    /// (`a|b` becomes `a b`, not `ab`). The final line pass collapses repeated whitespace so stripped
    /// symbols cannot still dominate the prompt through spacing noise.
    static func sanitize(_ rawText: String, maxCharacters: Int? = nil) -> String {
        let withoutANSIEscapes = Self.replacingMatches(
            of: separatorRunRegex,
            patternFallback: separatorRunPattern,
            in: Self.replacingMatches(of: ansiEscapeRegex, patternFallback: ansiEscapePattern, in: rawText, with: " "),
            with: " "
        )

        let sanitizedScalars = withoutANSIEscapes.unicodeScalars.map { scalar in
            allowedCharacters.contains(scalar) ? scalar : replacementScalar
        }

        let sanitizedText = String(String.UnicodeScalarView(sanitizedScalars))
        let normalizedLines = sanitizedText
            .components(separatedBy: .newlines)
            .map { collapseInlineWhitespace(in: $0) }
            // A line of punctuation alone (what is left of a divider) says nothing.
            .filter { containsAlphanumericSignal($0) }

        let normalizedText = normalizedLines.joined(separator: "\n")
        let boundedText = maxCharacters.map {
            String(normalizedText.prefix($0))
        } ?? normalizedText

        return boundedText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Stricter sanitization for OCR text headed to the prompt excerpt.
    ///
    /// OCR adds a second failure mode beyond ordinary prompt injection: Vision can hallucinate
    /// short mixed-case blobs, random alphanumeric IDs, repeated glyphs, and numeric UI chrome.
    /// Those fragments are especially harmful for autocomplete because the model may copy them as
    /// the next token. The line pass below keeps real prose and technical terms, but drops a line
    /// when most of its original tokens score as OCR noise.
    static func sanitizeOCR(_ rawText: String, maxCharacters: Int? = nil) -> String {
        let baseSanitized = sanitize(rawText, maxCharacters: nil)
        let filteredLines = baseSanitized
            .components(separatedBy: .newlines)
            .compactMap { filterOCRNoiseLine($0) }

        let joined = filteredLines.joined(separator: "\n")
        let bounded = maxCharacters.map { String(joined.prefix($0)) } ?? joined
        return bounded.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts lowercased tokens of at least `minimumLength` characters, splitting on
    /// non-alphanumeric boundaries. Used by clipboard relevance and distillation logic.
    static func significantTokens(from text: String, minimumLength: Int = 3) -> Set<String> {
        let words = text.lowercased().components(separatedBy: .alphanumerics.inverted)
        return Set(words.filter { $0.count >= minimumLength })
    }

    static func containsAlphanumericSignal(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    /// Heuristic: does this look like a password, API token, or other credential?
    ///
    /// Conservative on purpose — it only flags single-token, high-entropy strings, so prose,
    /// URLs, emails, and code never match. Runs on the *raw* clipboard text: sanitization
    /// strips the symbols that mark a secret, so this must be checked before `sanitize(_:)`.
    ///
    /// A credential is a single token (no whitespace) of at least 8 characters drawn from
    /// at least three of the four character classes (lowercase, uppercase, digits, symbols).
    /// That catches `Tr0ub4dor&3`-style passwords and `sk-live`-style tokens while leaving
    /// `https://example.com/path` (two classes) and plain words alone.
    static func looksLikeCredential(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return false
        }
        let scalars = trimmed.unicodeScalars
        var classes = 0
        if scalars.contains(where: { CharacterSet.lowercaseLetters.contains($0) }) { classes += 1 }
        if scalars.contains(where: { CharacterSet.uppercaseLetters.contains($0) }) { classes += 1 }
        if scalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) { classes += 1 }
        if scalars.contains(where: { !CharacterSet.alphanumerics.contains($0) }) { classes += 1 }
        return classes >= 3
    }

    /// Common 1-2 character English words that should survive OCR noise filtering.
    private static let preservedShortWords: Set<String> = [
        "a", "i", "an", "am", "as", "at", "be", "by", "do", "go", "he",
        "if", "in", "is", "it", "me", "my", "no", "of", "on", "or", "so",
        "to", "up", "us", "we"
    ]

    /// Short technical words and acronyms that are semantically valuable even though generic OCR
    /// filters would treat them as too short or vowel-free.
    private static let preservedTechnicalTokens: Set<String> = [
        "ai", "api", "app", "apps", "ax", "bug", "bugs", "ci", "cmd", "css",
        "dom", "git", "gpu", "html", "http", "id", "ids", "io", "json", "llm",
        "ocr", "pdf", "pr", "prs", "qa", "sql", "ui", "url", "ux", "xpc"
    ]

    private static let commonAcronyms: Set<String> = [
        "AI", "API", "AX", "CI", "CPU", "CSS", "DOM", "GPU", "HTML", "HTTP",
        "ID", "IO", "JSON", "LLM", "OCR", "PDF", "PR", "QA", "SQL", "UI",
        "URL", "UX", "XPC"
    ]

    private static let knownWordSignals = [
        "accept", "app", "autocomplete", "button", "chat", "chrome", "class",
        "code", "cohamster", "context", "ghostype", "document", "email", "error", "field",
        "file", "fix", "function", "github", "google", "issue", "jira", "linear",
        "message", "model", "notion", "pane", "prompt", "pull", "request",
        "safari", "screen", "setting", "slack", "summary", "swift", "task",
        "test", "token", "user", "view", "xcode"
    ]

    private struct OCRTokenAssessment {
        let shouldKeep: Bool
        let isStrongSignal: Bool
    }

    /// Filters a single OCR line with deterministic token scoring, then drops the entire line if
    /// fewer than half its original tokens survived.
    private static func filterOCRNoiseLine(_ line: String) -> String? {
        let tokens = line.components(separatedBy: " ").filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }

        let assessedTokens = tokens.map { token in
            (token: token, assessment: assessOCRToken(token))
        }
        let kept = assessedTokens
            .filter(\.assessment.shouldKeep)
            .map(\.token)

        // If more than half the tokens were noise, the whole line is probably UI chrome.
        guard kept.count * 2 >= tokens.count else { return nil }
        guard assessedTokens.contains(where: { $0.assessment.shouldKeep && $0.assessment.isStrongSignal }) else {
            return nil
        }

        let result = kept.joined(separator: " ")
        return result.isEmpty ? nil : result
    }

    private static func assessOCRToken(_ token: String) -> OCRTokenAssessment {
        let lowercasedToken = token.lowercased()

        if token.allSatisfy(\.isNumber) {
            return OCRTokenAssessment(shouldKeep: false, isStrongSignal: false)
        }

        if isEmailLikeToken(token) || isFileOrDomainLikeToken(token) {
            return OCRTokenAssessment(shouldKeep: true, isStrongSignal: true)
        }

        if preservedTechnicalTokens.contains(lowercasedToken) || commonAcronyms.contains(token) {
            return OCRTokenAssessment(shouldKeep: true, isStrongSignal: true)
        }

        if isRepeatedGlyphJunk(token) {
            return OCRTokenAssessment(shouldKeep: false, isStrongSignal: false)
        }

        // Non-Latin scripts (CJK, Cyrillic, Greek, Arabic, Hebrew, Thai, ...) and accented Latin
        // (café, Zürich, naïve) carry real context but have no ASCII vowel and never match the
        // English word lists, so the Latin-tuned heuristics below would strip them to nothing and
        // leave non-English users with no visual context at all. Numbers and repeated-glyph junk
        // are already rejected above, so a token carrying genuine non-ASCII letters is real OCR
        // text: keep it as strong signal. (Splitting the Latin tail into its own helper also keeps
        // this function under the cyclomatic-complexity limit.)
        if containsNonASCIILetter(token) {
            return OCRTokenAssessment(shouldKeep: true, isStrongSignal: true)
        }

        return assessLatinToken(token, lowercased: lowercasedToken)
    }

    /// Scores an ASCII-only token. Reached only after `assessOCRToken` has handled numbers, emails,
    /// file/domain tokens, acronyms, repeated-glyph junk, and any token carrying non-ASCII letters.
    private static func assessLatinToken(_ token: String, lowercased lowercasedToken: String) -> OCRTokenAssessment {
        // A token this short can never be repeated-glyph junk (that needs >= 4 scalars), so the
        // earlier ordering relative to that check does not change the outcome.
        if token.count <= 2 {
            let shouldKeep = preservedShortWords.contains(lowercasedToken)
            return OCRTokenAssessment(shouldKeep: shouldKeep, isStrongSignal: false)
        }

        if containsLettersAndNumbers(token) {
            let hasKnownWord = containsKnownWordSignal(token)
            return OCRTokenAssessment(shouldKeep: hasKnownWord, isStrongSignal: hasKnownWord)
        }

        if isLikelyShortMixedCaseNoise(token) {
            return OCRTokenAssessment(shouldKeep: false, isStrongSignal: false)
        }

        let shouldKeep = hasWordSignal(token)
        return OCRTokenAssessment(shouldKeep: shouldKeep, isStrongSignal: shouldKeep)
    }

    /// True when the token carries a letter outside ASCII: CJK, Cyrillic, Greek, Arabic, Hebrew,
    /// Thai, Devanagari, accented Latin, and so on. ASCII letters stay on the Latin-tuned path.
    private static func containsNonASCIILetter(_ token: String) -> Bool {
        token.unicodeScalars.contains { scalar in
            scalar.value > 127 && CharacterSet.letters.contains(scalar)
        }
    }

    private static func isEmailLikeToken(_ token: String) -> Bool {
        let parts = token.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        return containsLetter(String(parts[0])) && isFileOrDomainLikeToken(String(parts[1]))
    }

    private static func isFileOrDomainLikeToken(_ token: String) -> Bool {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return false }
        return parts.contains { containsLetter(String($0)) }
    }

    private static func containsLettersAndNumbers(_ token: String) -> Bool {
        containsLetter(token) && token.contains(where: \.isNumber)
    }

    private static func containsLetter(_ token: String) -> Bool {
        token.contains(where: \.isLetter)
    }

    private static func containsKnownWordSignal(_ token: String) -> Bool {
        let lowercasedToken = token.lowercased()
        return knownWordSignals.contains { lowercasedToken.contains($0) }
    }

    private static func hasWordSignal(_ token: String) -> Bool {
        guard containsLetter(token) else { return false }
        let lowercasedToken = token.lowercased()
        if containsKnownWordSignal(lowercasedToken) {
            return true
        }

        return lowercasedToken.unicodeScalars.contains { scalar in
            CharacterSet(charactersIn: "aeiouy").contains(scalar)
        }
    }

    private static func isRepeatedGlyphJunk(_ token: String) -> Bool {
        let scalars = token.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        guard scalars.count >= 4 else { return false }

        var frequencies: [UnicodeScalar: Int] = [:]
        for scalar in scalars {
            frequencies[scalar, default: 0] += 1
        }

        let mostCommonCount = frequencies.values.max() ?? 0
        return mostCommonCount * 2 >= scalars.count
    }

    private static func isLikelyShortMixedCaseNoise(_ token: String) -> Bool {
        let letters = token.filter(\.isLetter)
        guard token.count <= 12, letters.count >= 4 else { return false }

        let uppercaseCount = letters.filter(\.isUppercase).count
        let lowercaseCount = letters.filter(\.isLowercase).count
        guard uppercaseCount > 0, lowercaseCount > 0 else { return false }

        if containsKnownWordSignal(token) {
            return false
        }

        // A single leading capital is normal prose ("Safari", "Ghostype"). Multiple capitals in
        // a short token without a known technical word is usually OCR garbage ("gLVWrt", "bDokE").
        let firstCharacterIsUppercase = letters.first?.isUppercase == true
        if firstCharacterIsUppercase && uppercaseCount == 1 {
            return false
        }

        return uppercaseCount >= 2 || !firstCharacterIsUppercase
    }

    private static func collapseInlineWhitespace(in line: String) -> String {
        let normalized = Self.replacingMatches(
            of: whitespaceRunRegex,
            patternFallback: "\\s+",
            in: line,
            with: " "
        )
        return normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
