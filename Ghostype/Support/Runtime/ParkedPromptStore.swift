import Foundation

/// File overview:
/// The "Remember recent fields" pool: KV snapshots of prompts the user typed into recently, kept
/// so switching back to a field resumes warm instead of re-reading its whole prompt.
///
/// `LlamaRuntimeCore` owns one live native sequence. When it would throw that sequence away (a
/// field change, or a prompt that shares nothing with it), it parks a host copy here first. A
/// later prompt is matched by its token prefix alone: KV contents are a pure function of the
/// tokens and their positions, so any snapshot sharing a prefix is safe to resume, whichever field
/// produced it. That also means no field identity has to be threaded down to the runtime.
///
/// Pure value type with no native handles, so the matching and eviction rules are unit-tested
/// without a model. Guarded by the core's `autocompleteLock`; it lives as long as the loaded
/// model and is emptied when the model unloads (a snapshot only fits the model that made it).
nonisolated struct ParkedPromptStore: Sendable {
    struct Entry: Sendable, Equatable {
        /// The prompt tokens the snapshot holds, positions 0..<count, with no generated tail.
        let tokens: [Int32]
        /// The prompt's UTF-8 bytes, restored into the core's prompt description with the KV.
        let promptBytes: [UInt8]
        /// The native `llama_state_seq` blob.
        let state: [UInt8]
    }

    /// Fields remembered at once. Four covers the usual chat + browser + mail + editor rotation.
    static let defaultEntryLimit = 4
    /// Total host memory the pool may hold. A 2B model's prompt KV is tens of megabytes; a larger
    /// model or context simply keeps fewer fields rather than growing without bound.
    static let defaultByteBudget = 384 * 1024 * 1024
    /// Restoring costs a copy of the whole snapshot, so it must save a real prompt decode.
    static let minimumUsefulPrefixTokens = 32

    private(set) var entries: [Entry] = []
    let entryLimit: Int
    let byteBudget: Int

    init(entryLimit: Int = defaultEntryLimit, byteBudget: Int = defaultByteBudget) {
        self.entryLimit = entryLimit
        self.byteBudget = byteBudget
    }

    var isEmpty: Bool { entries.isEmpty }
    var totalBytes: Int { entries.reduce(0) { $0 + $1.state.count } }

    /// Most recent first. An entry whose prompt is a prefix of the new one adds nothing the new one
    /// lacks (the same field, parked again further along), so it is replaced rather than kept twice.
    mutating func park(_ entry: Entry) {
        guard !entry.tokens.isEmpty, !entry.state.isEmpty, entry.state.count <= byteBudget else { return }
        entries.removeAll { entry.tokens.starts(with: $0.tokens) }
        entries.insert(entry, at: 0)
        while entries.count > entryLimit || totalBytes > byteBudget {
            entries.removeLast()
        }
    }

    /// Removes and returns the entry sharing the longest token prefix with `tokens`, if that prefix
    /// reaches `minimumCommonTokens`. Taken, not copied: the snapshot becomes the live sequence.
    mutating func takeBestMatch(for tokens: [Int32], minimumCommonTokens: Int) -> (entry: Entry, commonTokens: Int)? {
        var best: (index: Int, common: Int)?
        for (index, entry) in entries.enumerated() {
            let common = Self.commonPrefixCount(entry.tokens, tokens)
            if common >= minimumCommonTokens, common > (best?.common ?? 0) {
                best = (index, common)
            }
        }
        guard let best else { return nil }
        return (entries.remove(at: best.index), best.common)
    }

    mutating func removeAll() {
        entries.removeAll()
    }

    static func commonPrefixCount(_ lhs: [Int32], _ rhs: [Int32]) -> Int {
        var index = 0
        let limit = min(lhs.count, rhs.count)
        while index < limit, lhs[index] == rhs[index] { index += 1 }
        return index
    }
}
