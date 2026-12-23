import Foundation

/// File overview:
/// Pure character-budget allocator for the base-model prompt.
///
/// Why this exists:
/// Once the base prompt carries optional context (a glossary, clipboard, screen OCR, the text after
/// the caret), an unbounded concatenation can crowd out the one thing that actually matters, the
/// caret text the model must continue, or blow the model's context window. This allocator lets each
/// section declare a priority and a min/max character budget; `allocate` fills sections
/// highest-priority-first within a total budget and truncates each to fit, so the caret text (given
/// the top priority and a guaranteed minimum) is never starved by a noisy screen capture.
///
/// Character-based, not tokenizer-based, on purpose: it keeps this layer pure and deterministic for
/// tests and free of a runtime dependency. It is a safe approximation (roughly 4 chars per token)
/// and can be swapped for a real token count later without changing the section contract.
struct PromptSection: Equatable, Sendable {
    /// Which end of the content to keep when it must be shortened. `beforeCursor` keeps its END
    /// (the text nearest the caret); `afterCursor` keeps its START (the text nearest the caret).
    enum Truncation: Equatable, Sendable {
        case preserveStart
        case preserveEnd
        /// A heading followed by entries, one per line. Entries are kept whole from the start, so a
        /// cut never ends inside a quote; a heading with no entry left is dropped.
        case wholeLines
        /// Reading-order text whose last lines matter most (the newest messages): whole lines are
        /// dropped from the start. `label` stays in front of what is left.
        case lastLines(label: String)
    }

    let name: String
    var content: String
    /// Higher priority is filled (and kept) first when the budget is tight.
    let priority: Int
    /// If the remaining budget can't fit at least this many characters, the section is dropped
    /// rather than included as a uselessly-tiny fragment. Use 0 to mean "include whatever fits".
    let minChars: Int
    let maxChars: Int
    let truncation: Truncation
    /// Live editor text must retain its exact caret boundary. Reference notes normally trim their
    /// edges, but opting in keeps spaces and newlines meaningful and counts them against the budget.
    var preservesWhitespace = false
}

enum PromptSectionBudget {
    /// Fills sections by priority (descending, ties broken by original order for determinism) within
    /// `totalChars`. Each section is capped at `min(maxChars, contentLength, remainingBudget)`, gets
    /// dropped if that is below its `minChars`, and gets dropped if it becomes empty. Edge whitespace
    /// is trimmed unless the section explicitly preserves it. Surviving sections are returned in
    /// their ORIGINAL order so the caller keeps control of render order
    /// independently of fill priority.
    static func allocate(_ sections: [PromptSection], totalChars: Int) -> [PromptSection] {
        var remaining = max(0, totalChars)

        let fillOrder = sections.enumerated().sorted { lhs, rhs in
            lhs.element.priority == rhs.element.priority
                ? lhs.offset < rhs.offset
                : lhs.element.priority > rhs.element.priority
        }

        var kept: [Int: PromptSection] = [:]
        for (index, section) in fillOrder {
            guard remaining > 0 else { break }
            let cap = min(section.maxChars, section.content.count, remaining)
            if cap < section.minChars {
                continue
            }
            let truncated = allocatedContent(for: section, characterCap: cap)
            guard !truncated.isEmpty else {
                continue
            }
            var copy = section
            copy.content = truncated
            kept[index] = copy
            remaining -= truncated.count
        }

        return sections.indices.compactMap { kept[$0] }
    }

    /// Token-aware variant of `allocate`: the budget and remaining are counted in *estimated tokens*
    /// (via `estimate`) instead of characters, so a base model's real context window is respected more
    /// faithfully than a flat chars-per-token ratio — which matters most for code or non-Latin text,
    /// where that ratio is far from four. Each section's intrinsic `minChars`/`maxChars` still bound
    /// the content itself; the per-section token cap is converted to a character cap, so the
    /// character-based `truncate` is reused as is.
    ///
    /// The caret prefix is cut in steps, because the runtime re-reads everything after the first
    /// changed byte: a cut that followed each key exactly would move the whole kept text every time.
    static func allocate(
        _ sections: [PromptSection],
        totalTokens: Int,
        estimate: (String) -> Int
    ) -> [PromptSection] {
        var remainingTokens = max(0, totalTokens)

        let fillOrder = sections.enumerated().sorted { lhs, rhs in
            lhs.element.priority == rhs.element.priority
                ? lhs.offset < rhs.offset
                : lhs.element.priority > rhs.element.priority
        }

        var kept: [Int: PromptSection] = [:]
        for (index, original) in fillOrder {
            guard remainingTokens > 0 else { break }
            let section = original.truncation == .preserveEnd
                ? droppingLeadingSteps(of: original, tokens: remainingTokens, estimate: estimate)
                : original
            let fullCap = min(section.maxChars, section.content.count)
            let isCut = estimate(truncate(section.content, toChars: fullCap, mode: section.truncation)) > remainingTokens
            let cap = isCut
                ? characterCap(for: section, atMost: fullCap, tokens: remainingTokens, estimate: estimate)
                : fullCap
            if cap < section.minChars {
                continue
            }
            let truncated = allocatedContent(for: section, characterCap: cap)
            guard !truncated.isEmpty else {
                continue
            }
            var copy = section
            copy.content = truncated
            kept[index] = copy
            remainingTokens -= estimate(truncated)
        }

        return sections.indices.compactMap { kept[$0] }
    }

    /// The most characters, up to `limit`, whose estimate stays within `tokens`. Approached from
    /// above by the slice's own density, so it can stop a little short but never goes over.
    private static func characterCap(
        for section: PromptSection, atMost limit: Int, tokens: Int, estimate: (String) -> Int
    ) -> Int {
        var cap = limit
        while cap > 0 {
            let cost = estimate(truncate(section.content, toChars: cap, mode: section.truncation))
            guard cost > max(0, tokens) else { return cap }
            cap = min(cap - 1, cap * max(0, tokens) / cost)
        }
        return 0
    }

    /// Shortens text that is kept by its end in whole steps, so its start stays put while text is
    /// appended. Half the budget in characters leaves room even where every character is a token.
    private static func droppingLeadingSteps(
        of section: PromptSection, tokens: Int, estimate: (String) -> Int
    ) -> PromptSection {
        let step = max(1, tokens / 2)
        var section = section
        while section.content.count > step, estimate(section.content) > tokens {
            section.content.removeFirst(step)
        }
        return section
    }

    private static func allocatedContent(for section: PromptSection, characterCap: Int) -> String {
        let text = truncate(section.content, toChars: characterCap, mode: section.truncation)
        return section.preservesWhitespace ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Truncates `text` to at most `chars`, keeping the start or the end per `mode`. Returns the
    /// input unchanged when it already fits, and the empty string when `chars <= 0`.
    static func truncate(_ text: String, toChars chars: Int, mode: PromptSection.Truncation) -> String {
        guard chars > 0 else { return "" }
        guard text.count > chars else { return text }
        switch mode {
        case .preserveStart:
            return String(text.prefix(chars))
        case .preserveEnd:
            return String(text.suffix(chars))
        case .wholeLines:
            // One character more, so an entry that ends exactly at the limit counts as whole.
            let fits = text.prefix(chars + 1)
            guard let end = fits.lastIndex(of: "\n"), fits[..<end].contains("\n") else { return "" }
            return String(fits[..<end])
        case .lastLines(let label):
            let room = chars - label.count
            guard room > 0 else { return "" }
            // One character more, so a line that starts exactly at the limit counts as whole.
            let kept = text.dropFirst(label.count).suffix(room + 1)
            let whole = kept.firstIndex(of: "\n").map { kept[kept.index(after: $0)...] } ?? kept.suffix(room)
            return whole.isEmpty ? "" : label + whole
        }
    }
}
