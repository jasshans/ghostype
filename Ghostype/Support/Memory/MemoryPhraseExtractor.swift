import CryptoKit
import Foundation

/// File overview:
/// Pure phrase extraction and ranking for suggestion memory.
///
/// The learning model is deliberately simple and inspectable: from every accepted or rejected
/// suggestion chunk, extract normalized word n-grams (1–3 words); count accepts and rejects per
/// phrase; rank by net evidence decayed with recency. No embeddings, no model calls — the whole
/// thing is deterministic, testable without a database, and cheap enough to run on every keystroke
/// batch. The vocabulary that reaches prompts is the top of this ranking (see
/// `MemoryContextProvider`).
enum MemoryPhraseExtractor {
    /// Maximum words per learned phrase; longer spans are sentences, not vocabulary.
    static let maxWordsPerPhrase = 3
    /// Phrases longer than this are dropped: they bloat the prompt without teaching wording.
    static let maxPhraseCharacters = 64
    /// Cap on phrases extracted from a single event, bounding write amplification for long
    /// accepted texts.
    static let maxPhrasesPerEvent = 24
    /// Single words must carry signal: at least this many characters and contain a letter, so
    /// "the", "and", "2026" never become vocabulary.
    static let minSingleWordCharacters = 4

    /// Splits text into normalized candidate phrases: word n-grams for n in 1...3, lowercased with
    /// collapsed whitespace and edge punctuation trimmed, so "Hello," and "hello" accumulate as one
    /// phrase. Deduplicated within the event. Order is deterministic: all unigrams, then bigrams,
    /// then trigrams.
    ///
    /// When an event offers more candidates than the per-event cap, the cap is shared across
    /// phrase lengths and spread across the whole text (see `cappedSelection`). Filling the cap
    /// in emission order instead would spend it entirely on unigrams for any long typed chunk,
    /// so the multiword phrases — the most specific, most reusable wording — would never be
    /// learned from exactly the long-form writing that contains them.
    static func phrases(from text: String) -> [String] {
        let words = text
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return [] }

        var seen = Set<String>()
        var groups: [[String]] = []
        for length in 1...maxWordsPerPhrase {
            var group: [String] = []
            if words.count >= length {
                for start in 0...(words.count - length) {
                    let phrase = words[start..<(start + length)].joined(separator: " ")
                    guard phrase.count <= maxPhraseCharacters else { continue }
                    if length == 1, !isSignalWord(phrase) { continue }
                    if seen.insert(phrase).inserted {
                        group.append(phrase)
                    }
                }
            }
            groups.append(group)
        }
        return cappedSelection(from: groups)
    }

    /// Applies `maxPhrasesPerEvent` without starving any phrase length or the tail of the text.
    ///
    /// Each length first gets an equal share of the cap, picked evenly across its candidates so
    /// a long chunk teaches wording from its end as well as its start. Slots a short group
    /// cannot use are then filled from the leftovers, longest phrases first, because a trigram
    /// carries more of the writer's voice than another common unigram. Texts under the cap are
    /// returned untouched, in the historical unigram/bigram/trigram order.
    private static func cappedSelection(from groups: [[String]]) -> [String] {
        let total = groups.reduce(0) { $0 + $1.count }
        guard total > maxPhrasesPerEvent else { return groups.flatMap { $0 } }

        let share = maxPhrasesPerEvent / maxWordsPerPhrase
        var pickedIndices: [Set<Int>] = groups.map { group in
            Set(evenlySpacedIndices(count: group.count, picks: min(share, group.count)))
        }
        var remaining = maxPhrasesPerEvent - pickedIndices.reduce(0) { $0 + $1.count }
        // Fill unused slots longest-first; index order keeps the fill deterministic.
        for groupIndex in groups.indices.reversed() where remaining > 0 {
            for candidateIndex in groups[groupIndex].indices where remaining > 0 {
                if pickedIndices[groupIndex].insert(candidateIndex).inserted {
                    remaining -= 1
                }
            }
        }
        return groups.indices.flatMap { groupIndex in
            pickedIndices[groupIndex].sorted().map { groups[groupIndex][$0] }
        }
    }

    /// `picks` indices spread evenly over `0..<count`, centered in their slots so the last
    /// pick reaches toward the tail instead of stopping a full stride short of it.
    private static func evenlySpacedIndices(count: Int, picks: Int) -> [Int] {
        guard picks > 0, count > 0 else { return [] }
        guard picks < count else { return Array(0..<count) }
        return (0..<picks).map { ((2 * $0 + 1) * count) / (2 * picks) }
    }

    /// Ranks a phrase: evidence for minus evidence against, decayed by recency with a ~30-day
    /// half-life, so wording you stopped using fades instead of haunting prompts forever.
    /// A phrase with no net positive evidence scores 0 and never reaches the vocabulary.
    ///
    /// Why the weights: an accept is the strongest signal (you chose this wording when offered
    /// it). Typed text is genuine but high-volume — half weight keeps a phrase you type daily
    /// above one you accepted twice, without letting boilerplate drown everything. A soft
    /// reject (typed over) is weak negative evidence — half weight, so ignoring a suggestion
    /// a few times doesn't erase a phrase you demonstrably use.
    static let typedEvidenceWeight = 0.5
    static let softRejectEvidenceWeight = 0.5

    static func score(
        acceptCount: Int,
        typedCount: Int = 0,
        rejectCount: Int,
        softRejectCount: Int = 0,
        lastUsed: Date,
        now: Date = Date()
    ) -> Double {
        let net = Double(acceptCount)
            + Double(typedCount) * typedEvidenceWeight
            - Double(rejectCount)
            - Double(softRejectCount) * softRejectEvidenceWeight
        guard net > 0 else { return 0 }
        let days = max(0, now.timeIntervalSince(lastUsed) / 86_400)
        return net * pow(0.5, days / 30.0)
    }

    /// Stable primary key for `phrase_stats`: HMAC-SHA256 of the normalized phrase under a
    /// per-database random salt, hex-encoded. The salt makes every database's hashes unique,
    /// so a precomputed dictionary of common phrases cannot confirm whether this user types
    /// a given phrase. The hash (not the phrase) is the lookup key so indexing never touches
    /// plaintext; the encrypted phrase column carries the display form.
    static func phraseHash(_ phrase: String, salt: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(phrase.utf8), using: SymmetricKey(data: salt))
        // Lookup table instead of String(format:) per byte: 32 format-string parses and
        // allocations per hash otherwise, and this runs per phrase per event.
        return mac.reduce(into: "") { $0 += hexTable[Int($1)] }
    }

    /// Precomputed "%02x" for every byte value.
    private static let hexTable: [String] = (0...255).map { String(format: "%02x", $0) }

    private static func isSignalWord(_ word: String) -> Bool {
        word.count >= minSingleWordCharacters
            && word.rangeOfCharacter(from: .letters) != nil
    }
}
