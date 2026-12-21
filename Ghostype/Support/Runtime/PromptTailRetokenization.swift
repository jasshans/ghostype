import Foundation

/// File overview:
/// Decides how much of the previous prompt's tokenization a new prompt can keep, so a keystroke
/// retokenizes only the changed tail instead of the whole prompt.
///
/// The prompt's preface is kept byte-stable across keystrokes (`PromptHeadBurstCache`, the pinned
/// clipboard and screen sections), so only the caret text at the end usually changes. Tokenizers
/// can merge across any byte, though, so the cut must sit where the old tokenization already had a
/// boundary and where nothing after it can merge backwards: right after a line break, before a
/// non-whitespace byte that is unchanged in both prompts (runs of line breaks and indentation are
/// single tokens in many vocabularies, so a cut inside one is refused).
///
/// Pure and native-free: `LlamaRuntimeCore` supplies the token piece lengths and runs the tail
/// tokenization; a debug build cross-checks every reuse against a full tokenization.
nonisolated enum PromptTailRetokenization {
    struct Plan: Equatable {
        /// Tokens of the previous prompt kept as is (including any leading BOS).
        let keptTokenCount: Int
        /// The byte offset in the new prompt where tokenization restarts.
        let tailStartByte: Int
    }

    /// Returns nil when no safe cut exists; the caller then tokenizes the whole prompt.
    /// `leadingSpecialTokens` is how many tokens the tokenizer prepends (BOS) and have no bytes.
    static func plan(
        previousBytes: [UInt8],
        previousTokens: [Int32],
        newBytes: [UInt8],
        leadingSpecialTokens: Int,
        pieceLength: (Int32) -> Int
    ) -> Plan? {
        var diff = 0
        let limit = min(previousBytes.count, newBytes.count)
        while diff < limit, previousBytes[diff] == newBytes[diff] { diff += 1 }
        guard let cut = safeCut(in: newBytes, before: diff) else { return nil }

        var consumed = 0
        var kept = leadingSpecialTokens
        while kept < previousTokens.count, consumed < cut {
            let length = pieceLength(previousTokens[kept])
            // A byte-less (special) token in the head would make the byte count lie.
            guard length > 0 else { return nil }
            consumed += length
            kept += 1
        }
        guard consumed == cut, kept > leadingSpecialTokens else { return nil }
        return Plan(keptTokenCount: kept, tailStartByte: cut)
    }

    /// The last offset `c < diff` right after a line break whose byte is not whitespace. `c < diff`
    /// keeps that byte identical in both prompts, so the old boundary there still applies.
    private static func safeCut(in bytes: [UInt8], before diff: Int) -> Int? {
        var cut = min(diff, bytes.count) - 1
        while cut > 0 {
            if bytes[cut - 1] == newline, !isWhitespace(bytes[cut]) { return cut }
            cut -= 1
        }
        return nil
    }

    private static let newline = UInt8(ascii: "\n")

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: " ") || byte == newline || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
    }
}
