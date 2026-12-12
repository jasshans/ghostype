import Foundation

/// File overview:
/// A pure, cheap estimate of how many model tokens a string occupies, used to budget the base-model
/// prompt more faithfully than a flat character count without paying for a real tokenizer on the
/// main-actor prompt path.
///
/// It is intentionally an approximation: Latin words use a word-aware heuristic, while CJK
/// characters count individually because long Japanese or Chinese runs have no spaces. The native
/// tokenizer still enforces the hard model limit; this estimate only allocates prompt sections.
nonisolated enum TokenCountEstimator {
    static func estimate(_ text: String) -> Int {
        var total = 0
        var wordUTF8Count = 0

        func flushWord() {
            guard wordUTF8Count > 0 else { return }
            total += max(1, Int((Double(wordUTF8Count) / 4.0).rounded()))
            wordUTF8Count = 0
        }

        for character in text {
            if character.isWhitespace || character.isPunctuation {
                flushWord()
            } else if character.unicodeScalars.first?.isASCII == true {
                wordUTF8Count += character.utf8.count
            } else if character.unicodeScalars.contains(where: isCJKScalar) {
                flushWord()
                total += 1
            } else {
                // UTF-8 bytes modestly account for accented Latin letters without treating each
                // diacritic as a separate token.
                wordUTF8Count += character.utf8.count
            }
        }
        flushWord()
        return total
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return (0x3400...0x4DBF).contains(value)
            || (0x4E00...0x9FFF).contains(value)
            || (0xF900...0xFAFF).contains(value)
            || (0x20000...0x2FA1F).contains(value)
            || (0x3040...0x30FF).contains(value)
            || (0x31F0...0x31FF).contains(value)
            || (0xFF66...0xFF9D).contains(value)
            || (0xAC00...0xD7AF).contains(value)
            || (0x1100...0x11FF).contains(value)
            || (0x3130...0x318F).contains(value)
            || (0xA960...0xA97F).contains(value)
            || (0xD7B0...0xD7FF).contains(value)
    }
}

/// Keeps the stable prompt preface at position zero when an unusually large prompt must be cut.
/// The caret text is trimmed in chunks, so ordinary keystrokes reuse its retained token prefix.
nonisolated enum PromptTokenWindow {
    static func caretPrefixStartIndex(
        tokens: [Int32],
        prefaceByteCount: Int,
        piece: (Int32) -> [UInt8]
    ) -> Int? {
        guard prefaceByteCount >= 0 else { return nil }
        var byteOffset = 0

        for (index, token) in tokens.enumerated() {
            let pieceCount = piece(token).count
            if byteOffset >= prefaceByteCount, pieceCount > 0 {
                return index
            }
            let nextOffset = byteOffset + pieceCount
            if byteOffset < prefaceByteCount, nextOffset > prefaceByteCount {
                // Keep a token that straddles the boundary with the changing caret text.
                return index
            }
            byteOffset = nextOffset
            if byteOffset == prefaceByteCount {
                return index + 1
            }
        }

        return byteOffset == prefaceByteCount ? tokens.count : nil
    }

    static func trim(
        _ tokens: [Int32],
        maximumCount: Int,
        caretPrefixStartIndex: Int?,
        chunkSize: Int = 128
    ) -> [Int32] {
        guard maximumCount > 0, tokens.count > maximumCount else { return tokens }
        guard let start = caretPrefixStartIndex,
              start >= 0, start < tokens.count,
              chunkSize > 0,
              start < maximumCount else {
            return Array(tokens.suffix(maximumCount))
        }

        let excess = tokens.count - maximumCount
        let caretTokenCount = tokens.count - start
        let roundedDrop = ((excess + chunkSize - 1) / chunkSize) * chunkSize
        let dropCount = min(roundedDrop, caretTokenCount - 1)
        guard dropCount >= excess else {
            // If the preface leaves no room for chunked trimming, enforce the hard context limit.
            return Array(tokens.suffix(maximumCount))
        }

        return Array(tokens[..<start]) + Array(tokens[(start + dropCount)...])
    }
}
