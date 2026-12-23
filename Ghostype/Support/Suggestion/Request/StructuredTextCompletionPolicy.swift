import Foundation

/// File overview:
/// Deterministic completion for structured text the user is part-way through typing:
/// URLs and hosts, email addresses, filenames, and section numbers.
///
/// Why this file exists:
/// A base model treats "example.co" as prose and happily invents the rest of a domain,
/// an email address, or a filename. Those tokens are not prose: the only trustworthy
/// completion is one the user has already produced (earlier in this document, in typing
/// history, in learned vocabulary, or visible on screen). This policy therefore never
/// generates structured text. It detects a structured token in progress, looks for that
/// exact token's completion in the evidence it is handed, and answers only when the
/// evidence clears a deliberate bar. Below the bar it returns nil and the normal model
/// path runs, so a refusal costs nothing but the opportunity.
///
/// Ownership and data flow:
/// The coordinator's deterministic wrapper (`TypingHistoryPhraseEngine`) builds an
/// `Input` from the already-assembled `SuggestionRequest` and asks for a completion
/// before the typing-history fast path. The policy owns no state, reads no settings, and
/// collects nothing: every evidence string it sees was already gathered for the prompt
/// under the existing local-only, opt-in rules. It lives for one call.
///
/// Invariants:
/// - The completion is always the exact remainder of a token found verbatim in the
///   evidence (or, for section numbers, the next number in the document's own
///   sequence, rendered in the document's own style). Punctuation and casing are
///   preserved character for character; the typed part is never rewritten.
/// - Ambiguity refuses: two equally supported candidates, a mid-token caret, a secure
///   field, or thin evidence all return nil rather than guessing.
nonisolated enum StructuredTextCompletionPolicy {
    /// Which structured shape fired. Carried for logging and tests; the completion
    /// text itself is the same remainder shape for every kind.
    enum Kind: Equatable {
        case url
        case email
        case filename
        case sectionNumber
    }

    /// The text to insert at the caret. It never carries a leading space: a structured
    /// token is completed in place, so spacing is exact by construction.
    struct Completion: Equatable {
        let kind: Kind
        let text: String
    }

    /// Everything the policy may look at. `evidence` is caller-assembled context the
    /// user already opted into (history examples, learned vocabulary, screen excerpt);
    /// the document text before the caret is searched as evidence too, because a URL
    /// mentioned earlier in the same field is the strongest signal there is.
    struct Input {
        let precedingText: String
        let trailingText: String
        let evidence: [String]
        let isSecure: Bool
    }

    /// Longest remainder we will offer. A structured token longer than this is a pasted
    /// blob, not something the user is typing, and a huge ghost would paint over the field.
    private static let maxCompletionCharacters = 80

    static func completion(for input: Input) -> Completion? {
        // Secure fields never reach generation at all (the availability evaluator blocks
        // them), but this policy is the last boundary before a deterministic answer is
        // painted, so it re-checks rather than trusting the caller.
        guard !input.isSecure else { return nil }
        // A caret with structured characters after it is mid-token: completing here
        // would duplicate the tail the user already typed.
        guard !trailingTextContinuesToken(input.trailingText) else { return nil }

        if let section = sectionNumberCompletion(precedingText: input.precedingText) {
            return section
        }
        guard let token = structuredToken(in: input.precedingText),
              let kind = kind(of: token) else { return nil }
        return evidenceCompletion(token: token, kind: kind, input: input)
            ?? genericExtensionCompletion(token: token, kind: kind, input: input)
    }

    // MARK: - Token detection

    /// Characters that can appear inside a structured token. Anything else (comma,
    /// quote, bracket, whitespace) ends the token, which is what keeps prose words
    /// with trailing punctuation out of this policy.
    private static let tokenPunctuation: Set<Character> = [".", "-", "_", "~", "/", "%", "@", ":", "?", "&", "=", "#", "+"]

    private static func isTokenCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || tokenPunctuation.contains(character)
    }

    private static func trailingTextContinuesToken(_ trailingText: String) -> Bool {
        guard let first = trailingText.first else { return false }
        return isTokenCharacter(first)
    }

    /// The structured token ending at the caret, or nil when the caret is not inside
    /// one. Leading prose openers are stripped the same way `CaretWordContext` strips
    /// them, so "(example.co" and "see example.co" behave alike.
    private static func structuredToken(in precedingText: String) -> String? {
        let raw = String(precedingText.reversed().prefix(while: { !$0.isWhitespace }).reversed())
        let token = String(raw.drop(while: { "(\"'“‘«‹<[{".contains($0) }))
        guard token.count >= 3, token.allSatisfy(isTokenCharacter) else { return nil }
        // A plain word is the model's job. Structured means the token carries
        // at least one structural character.
        guard token.contains(where: { "@./".contains($0) }) else { return nil }
        return token
    }

    private static func kind(of token: String) -> Kind? {
        if token.contains("@") {
            return isEmailShaped(token) ? .email : nil
        }
        if token.contains("://") || token.lowercased().hasPrefix("www.") {
            return .url
        }
        if token.contains("/") {
            // A path whose last component carries an extension reads as a filename;
            // anything else with slashes reads as a URL path. The distinction only
            // labels the answer; the evidence bar is identical either way.
            let lastComponent = token.split(separator: "/").last.map(String.init) ?? token
            return extensionPart(of: lastComponent) != nil ? .filename : .url
        }
        guard let ext = extensionPart(of: token) else { return nil }
        // A dotted token whose last label is, or is becoming, a known file extension
        // is a filename ("report.pd" is on its way to .pdf); a dotted token with a
        // letter-only last label is a host being typed. The prefix rule needs two
        // characters so "example.c" still reads as a host, not a .css file.
        let lowerExt = ext.lowercased()
        if knownExtensions.contains(lowerExt)
            || (ext.count >= 2 && knownExtensions.contains(where: { $0.hasPrefix(lowerExt) }))
            || ext.contains(where: \.isNumber) {
            return .filename
        }
        return ext.allSatisfy(\.isLetter) ? .url : .filename
    }

    /// The part after the last dot, when it could be an extension or TLD label:
    /// 1-10 alphanumeric characters with a non-empty stem before the dot.
    private static func extensionPart(of token: String) -> String? {
        guard let dot = token.lastIndex(of: "."), dot > token.startIndex else { return nil }
        let ext = String(token[token.index(after: dot)...])
        guard (1...10).contains(ext.count), ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return ext
    }

    private static func isEmailShaped(_ token: String) -> Bool {
        let parts = token.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let local = parts[0]
        let domain = parts[1]
        guard !local.isEmpty, !local.hasPrefix("."), !local.hasSuffix("."),
              local.allSatisfy({ $0.isLetter || $0.isNumber || "._%+-".contains($0) }) else { return false }
        // The domain may still be empty ("name@") or partial; what is typed so far
        // must at least be domain-shaped, with no empty labels.
        guard !domain.hasPrefix("."), !domain.contains(".."),
              domain.allSatisfy({ $0.isLetter || $0.isNumber || ".-".contains($0) }) else { return false }
        return true
    }

    // MARK: - Evidence completion

    /// Finds the typed token's completion among tokens the user has already produced.
    ///
    /// The bar, deliberately: the best candidate must appear at least twice, or once
    /// with a typed prefix of 6+ characters and no rival candidate at all. A single
    /// sighting behind a short prefix is how an invented domain slips in, so it refuses.
    /// A tie at the top refuses too: picking between two equally used domains is a guess.
    private static func evidenceCompletion(token: String, kind: Kind, input: Input) -> Completion? {
        let candidates = candidateCounts(token: token, kind: kind, input: input)
        guard let best = candidates.max(by: { ($0.count, $1.token) < ($1.count, $0.token) }) else { return nil }
        let rivals = candidates.filter { $0.token != best.token }
        let runnerUp = rivals.map(\.count).max() ?? 0
        let clearsBar = (best.count >= 2 && best.count > runnerUp)
            || (best.count == 1 && rivals.isEmpty && token.count >= 6)
        guard clearsBar else { return nil }
        let remainder = String(best.token.dropFirst(token.count))
        guard !remainder.isEmpty, remainder.count <= maxCompletionCharacters else { return nil }
        return Completion(kind: kind, text: remainder)
    }

    /// Counts evidence tokens that extend the typed token. The document before the
    /// caret counts as evidence (minus the token being typed); each occurrence counts,
    /// because repetition is exactly the signal the bar above reads.
    private static func candidateCounts(
        token: String, kind: Kind, input: Input
    ) -> [(token: String, count: Int)] {
        let document = String(input.precedingText.dropLast(token.count))
        var counts: [String: Int] = [:]
        for source in [document] + input.evidence {
            for candidate in structuredTokens(in: source)
            where candidate.count > token.count
                && candidate.lowercased().hasPrefix(token.lowercased())
                && kindsMatch(typed: kind, candidate: Self.kind(of: candidate)) {
                counts[candidate, default: 0] += 1
            }
        }
        return counts.map { (token: $0.key, count: $0.value) }
    }

    /// Whether an evidence token may complete the typed one. Email is strict (only an
    /// email completes an email), but URL and filename cross-match: the typed fragment
    /// often cannot tell them apart yet ("~/Docu" on its way to a path, "report.pd"
    /// before the extension lands), and the evidence token itself settles the question.
    private static func kindsMatch(typed: Kind, candidate: Kind?) -> Bool {
        guard let candidate else { return false }
        if typed == .email || candidate == .email { return typed == candidate }
        return true
    }

    /// Every structured-shaped token in a text, with surrounding prose punctuation
    /// stripped. Sentence-final periods come off here ("see example.com." yields
    /// "example.com"), which is what lets a mentioned URL complete a later typing of it.
    private static func structuredTokens(in text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            var token = String(raw.drop(while: { "(\"'“‘«‹<[{".contains($0) }))
            while let last = token.last, ".,;:!?\"'”’)]}>".contains(last) {
                token.removeLast()
            }
            guard token.count >= 3, token.allSatisfy(isTokenCharacter),
                  token.contains(where: { "@./".contains($0) }) else { return nil }
            return token
        }
    }

    // MARK: - Generic filename extension

    /// Extensions common enough that completing one is formatting help, not invention.
    /// Short real extensions (doc, xls, ppt, htm) are listed on purpose: they make a
    /// typed "doc" ambiguous against "docx", and ambiguity refuses below.
    private static let knownExtensions: Set<String> = [
        "pdf", "png", "jpg", "jpeg", "gif", "svg", "webp", "heic", "mov", "mp4", "mp3",
        "wav", "zip", "dmg", "pkg", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv",
        "json", "yaml", "yml", "toml", "swift", "md", "txt", "htm", "html", "css", "js",
        "ts", "py", "rs", "go", "sh", "log", "sql", "db", "sqlite"
    ]

    /// The one completion allowed without evidence: finishing a filename extension
    /// the user has almost typed. It fires only when no evidence candidate exists at
    /// all (evidence that was merely thin still outranks a generic guess), the typed
    /// extension prefix matches exactly one known extension, and the stem is file-like
    /// (carries a digit, hyphen, or underscore) so prose like "hello.pd" stays prose.
    private static func genericExtensionCompletion(token: String, kind: Kind, input: Input) -> Completion? {
        guard kind == .filename, let ext = extensionPart(of: token), ext.count >= 2,
              // An already-complete extension ("letter-1.doc") is the user's choice,
              // not a fragment to extend into ".docx".
              !knownExtensions.contains(ext.lowercased()) else { return nil }
        guard candidateCounts(token: token, kind: kind, input: input).isEmpty else { return nil }
        let stem = String(token.dropLast(ext.count + 1))
        guard stem.contains(where: { $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        let matches = knownExtensions.filter { $0.hasPrefix(ext.lowercased()) && $0.count > ext.count }
        guard matches.count == 1, let match = matches.first else { return nil }
        return Completion(kind: .filename, text: String(match.dropFirst(ext.count)))
    }

    // MARK: - Section numbers

    /// One numbered heading found in the document: its components ("2.3" -> [2, 3])
    /// and the terminator style it used (".", ")", or "" for bare).
    private struct Heading {
        let components: [Int]
        let terminator: String
    }

    /// Completes the next section number in the document's own sequence.
    ///
    /// The document is the evidence: prior headings establish both the numbering and
    /// its formatting, and the typed fragment must be a strict prefix of the number
    /// that sequence predicts next (next sibling, first child when the document
    /// already nests, or a dedent to an ancestor's next sibling). Anything else,
    /// including a number typed mid-line (a reference, not a heading), refuses.
    private static func sectionNumberCompletion(precedingText: String) -> Completion? {
        let lines = precedingText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let currentLine = lines.last,
              let typed = typedSectionFragment(currentLine) else { return nil }
        let headings = lines.dropLast().compactMap(parseHeading)
        guard let last = headings.last else { return nil }

        // Nested headings in dot style are written bare ("2.1 Title"), so the style
        // is the document's, taken from the most recent heading that carries one.
        let style = headings.last(where: { !$0.terminator.isEmpty })?.terminator ?? ""
        let expected = expectedNextNumbers(after: last, headings: headings)
            .map { render($0, terminator: style) }
        guard let match = expected.first(where: { $0.hasPrefix(typed) && $0.count > typed.count }) else {
            return nil
        }
        // One prior heading establishes style but not sequence: with a single prior,
        // only a terminator completion is allowed (the user typed the full expected
        // number and just lacks its dot). Predicting the number itself needs the
        // sequence two headings establish.
        let typedNumber = typed.filter { $0.isNumber || $0 == "." }
        // Compare numbers, not renderings: in dot style the match's trailing dot is
        // the terminator, so it comes off before the digit/dot filter runs.
        let matchNumber = (style.isEmpty ? match : String(match.dropLast(style.count)))
            .filter { $0.isNumber || $0 == "." }
        guard headings.count >= 2 || typedNumber == matchNumber else { return nil }
        return Completion(kind: .sectionNumber, text: String(match.dropFirst(typed.count)))
    }

    /// The fragment being typed on the current line when it could be a section number:
    /// optional indent, optional Markdown hashes, then digits/dots with an optional
    /// terminator, and nothing else. At least one digit is required; completing a
    /// number from an empty line would be putting words in the user's mouth.
    private static func typedSectionFragment(_ line: String) -> String? {
        var rest = Substring(line.drop(while: { $0 == " " || $0 == "\t" }))
        if rest.hasPrefix("#") {
            rest = rest.drop(while: { $0 == "#" })
            guard rest.first == " " else { return nil }
            rest = rest.drop(while: { $0 == " " })
        }
        let fragment = String(rest)
        guard fragment.contains(where: isASCIIDigit),
              fragment.allSatisfy({ isASCIIDigit($0) || $0 == "." || $0 == ")" }),
              parseComponents(fragment) != nil else { return nil }
        return fragment
    }

    /// Parses a prior line as a numbered heading: optional indent and Markdown hashes,
    /// a dotted number, an optional terminator, whitespace, then title text. The title
    /// requirement is what separates a heading from a lone number in a list of figures;
    /// its language is irrelevant, so Romanian and German headings parse the same way.
    private static func parseHeading(_ line: String) -> Heading? {
        var rest = Substring(line.drop(while: { $0 == " " || $0 == "\t" }))
        if rest.hasPrefix("#") {
            rest = rest.drop(while: { $0 == "#" })
            guard rest.first == " " else { return nil }
            rest = rest.drop(while: { $0 == " " })
        }
        var numberText = String(rest.prefix(while: { isASCIIDigit($0) || $0 == "." }))
        rest = rest.dropFirst(numberText.count)
        var terminator = ""
        // The greedy scan above eats a trailing dot that is really the terminator
        // ("2.3. Title" is components [2, 3] in dot style, not a third empty level).
        if numberText.hasSuffix(".") {
            terminator = "."
            numberText.removeLast()
        } else if let first = rest.first, first == ")" {
            terminator = ")"
            rest = rest.dropFirst()
        }
        guard let components = parseComponents(numberText) else { return nil }
        guard rest.first?.isWhitespace == true,
              rest.drop(while: \.isWhitespace).first?.isLetter == true else { return nil }
        return Heading(components: components, terminator: terminator)
    }

    /// "2.3" -> [2, 3]; rejects empty components ("2..3", ".3", "2." as a bare number
    /// is handled by the terminator logic, so a trailing dot here means the fragment
    /// already carries its terminator and the components are what precedes it).
    private static func parseComponents(_ text: String) -> [Int]? {
        var body = text
        if body.hasSuffix(".") || body.hasSuffix(")") { body.removeLast() }
        guard !body.isEmpty else { return nil }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(isASCIIDigit) }) else { return nil }
        let components = parts.compactMap { Int($0) }
        return components.count == parts.count ? components : nil
    }

    /// The numbers the document's sequence predicts next, most likely first: the last
    /// heading's next sibling, its first child (only when the document already nests
    /// deeper than the last heading, so a flat document never sprouts subsections),
    /// then each ancestor's next sibling for a dedent.
    private static func expectedNextNumbers(after last: Heading, headings: [Heading]) -> [[Int]] {
        var expected: [[Int]] = []
        var sibling = last.components
        sibling[sibling.count - 1] += 1
        expected.append(sibling)
        if headings.contains(where: { $0.components.count > last.components.count }) {
            expected.append(last.components + [1])
        }
        for depth in stride(from: last.components.count - 1, through: 1, by: -1) {
            var ancestor = Array(last.components.prefix(depth))
            ancestor[depth - 1] += 1
            expected.append(ancestor)
        }
        return expected
    }

    private static func render(_ components: [Int], terminator: String) -> String {
        components.map(String.init).joined(separator: ".") + terminator
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character.unicodeScalars.count == 1
            && character.unicodeScalars.first.map { (48...57).contains($0.value) } == true
    }
}
