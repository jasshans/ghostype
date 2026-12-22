import Combine
import Foundation
import Logging

/// File overview:
/// The write path for suggestion memory: captures accept/reject events from the suggestion
/// coordinator and persists them to `PersistentMemoryStore` in debounced batches.
///
/// Why the coordinator talks to this instead of the store directly: the coordinator is already a
/// large state machine, and persistence has its own concerns — an enable toggle, a secure-field
/// gate, batching, a pending buffer, and lifecycle flushes — that would otherwise be smeared
/// across the accept/reject call sites. This class is the single seam: the coordinator makes two
/// narrow calls (`recordAccepted` / `recordRejected`), and everything else lives here.
///
/// Threading: `@MainActor`, mirroring `TypingHistoryStore`. The coordinator already runs on the
/// main actor, the settings UI observes this object, and every store call hops to the store's own
/// serial queue, so no database work ever blocks the main thread.
///
/// Privacy: secure fields are refused here, even though the coordinator only records supported
/// (non-secure) suggestions. Two gates protect the invariant, so a future call site cannot
/// accidentally record a password by forgetting to check.
@MainActor
final class MemoryRecorder: ObservableObject, SuggestionMemoryRecording {
    enum Status: Equatable {
        case loading
        case ready
        case unavailable(String)
    }

    /// How long after the last recorded event the batch is written. Short enough that a crash
    /// loses at most ~2s of learning, long enough that a burst of Tab presses becomes one
    /// transaction.
    static let persistDelayNanoseconds: UInt64 = 2_000_000_000

    @Published private(set) var isEnabled: Bool
    /// Personalization strength, persisted alongside the enable toggle. The provider reads it
    /// when sizing the vocabulary; changing it refreshes the cache like a re-enable.
    @Published private(set) var strength: PersonalizationStrength
    @Published private(set) var status: Status = .loading
    @Published private(set) var eventCount = 0
    @Published private(set) var phraseCount = 0
    @Published private(set) var clearError: String?

    /// Fired after every persist and after a fresh enable, so `MemoryContextProvider` can reload
    /// its vocabulary cache. Assigned by the composition root, not by the coordinator.
    var onDidPersist: (() -> Void)?

    private let store: PersistentMemoryStore
    private let userDefaults: UserDefaults
    private var pending: [MemoryEvent] = []
    private var persistTask: Task<Void, Never>?

    private enum DefaultsKey {
        static let isEnabled = "ghostypeSuggestionMemoryEnabled"
        static let strength = "ghostypeSuggestionMemoryStrength"
    }

    init(
        store: PersistentMemoryStore,
        userDefaults: UserDefaults = .standard,
        loadsMemory: Bool = true
    ) {
        self.store = store
        self.userDefaults = userDefaults
        // A stored value wins; a fresh install starts with learning on. In the test host nothing
        // is loaded, so tests (and the dev menu) never touch the developer's real database.
        if let stored = userDefaults.object(forKey: DefaultsKey.isEnabled) as? Bool {
            isEnabled = stored
        } else {
            isEnabled = MemoryPreferences.defaults.isEnabled
        }
        if let raw = userDefaults.string(forKey: DefaultsKey.strength),
           let stored = PersonalizationStrength(rawValue: raw) {
            strength = stored
        } else {
            strength = MemoryPreferences.defaults.strength
        }
        if loadsMemory {
            Task { [weak self] in
                await self?.loadCounts()
                self?.onDidPersist?()
            }
        } else {
            status = .ready
        }
    }

    // MARK: - Event capture (called by the suggestion coordinator)

    /// Records an accepted suggestion chunk. `isSecure` is re-checked here: the acceptance path is
    /// already gated on supported capabilities, but this is the last boundary before text hits the
    /// disk, so the check is repeated rather than trusted.
    func recordAccepted(_ text: String, bundleIdentifier: String, isSecure: Bool) {
        record(kind: .accepted, text: text, bundleIdentifier: bundleIdentifier, isSecure: isSecure)
    }

    /// Records a dismissed suggestion (Esc) so its wording can be down-ranked. Corrections are
    /// excluded by the caller: dismissing a typo fix is not evidence against the corrected word.
    func recordRejected(_ text: String, bundleIdentifier: String, isSecure: Bool) {
        record(kind: .rejected, text: text, bundleIdentifier: bundleIdentifier, isSecure: isSecure)
    }

    /// Records a suggestion the user typed over without accepting: the ghost was visible and
    /// the user chose a different continuation. Weaker than an explicit dismissal — the user
    /// may simply not have needed a completion — but it is the only signal for the common
    /// "saw it, didn't take it" case, and without it the vocabulary never unlearns wording
    /// the user consistently avoids.
    func recordSoftRejected(_ text: String, bundleIdentifier: String, isSecure: Bool) {
        record(kind: .softRejected, text: text, bundleIdentifier: bundleIdentifier, isSecure: isSecure)
    }

    /// Records text the user produced by typing (from typing-history recordings). This is what
    /// breaks the cold-start trap: the vocabulary learns the user's own wording from day one,
    /// instead of waiting for Tab-accepts that never come while suggestions feel generic.
    /// Long texts are chunked so each event stays a local sample of the writing; the extractor
    /// shares its per-event phrase cap across phrase lengths and across the chunk, so bigrams
    /// and trigrams from the tail are learned too, not just opening unigrams.
    func recordTyped(_ text: String, bundleIdentifier: String, isSecure: Bool) {
        for chunk in Self.typedChunks(from: text) {
            record(kind: .typed, text: chunk, bundleIdentifier: bundleIdentifier, isSecure: isSecure)
        }
    }

    /// Splits typed text into word-boundary chunks. Each chunk becomes its own event so phrase
    /// extraction sees the whole text, not just its first 24 unigrams.
    private static let typedChunkCharacters = 300
    private static func typedChunks(from text: String) -> [String] {
        guard text.count > typedChunkCharacters else { return [text] }
        var chunks: [String] = []
        var current = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            if current.count + word.count + 1 > typedChunkCharacters, !current.isEmpty {
                chunks.append(current)
                current = ""
            }
            if !current.isEmpty { current += " " }
            current += word
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private func record(kind: MemoryEventKind, text: String, bundleIdentifier: String, isSecure: Bool) {
        // Ghostype's only text field is the Context pane's live preview, which promises nothing is saved.
        guard isEnabled, !isSecure, isAvailable, bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pending.append(MemoryEvent(
            kind: kind, text: trimmed, bundleIdentifier: bundleIdentifier, date: Date()
        ))
        // Bound the in-memory buffer: if persistence ever stalls, the buffer must not grow
        // without limit.
        if pending.count > 500 {
            persistNow(wait: false)
        } else {
            schedulePersist()
        }
    }

    private var isAvailable: Bool {
        if case .unavailable = status { return false }
        return true
    }

    // MARK: - Preferences

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        userDefaults.set(enabled, forKey: DefaultsKey.isEnabled)
        if enabled {
            // The provider's cache was emptied while the feature was off; reload it now.
            Task { [weak self] in
                await self?.loadCounts()
                self?.onDidPersist?()
            }
        } else {
            // Turning memory off stops learning immediately. Stored data is kept — "Clear memory…"
            // is the explicit delete — so re-enabling restores the profile.
            persistTask?.cancel()
            persistTask = nil
            pending = []
            onDidPersist?()
        }
    }

    /// Sets the personalization strength. The vocabulary cache is rebuilt so the new phrase
    /// count takes effect on the next request.
    func setStrength(_ newStrength: PersonalizationStrength) {
        guard strength != newStrength else { return }
        strength = newStrength
        userDefaults.set(newStrength.rawValue, forKey: DefaultsKey.strength)
        onDidPersist?()
    }

    // MARK: - Persistence

    private func schedulePersist() {
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.persistDelayNanoseconds)
            guard let self, !Task.isCancelled else { return }
            self.persistTask = nil
            self.persistNow(wait: false)
        }
    }

    private func persistNow(wait: Bool) {
        let events = pending
        pending = []
        guard !events.isEmpty else { return }
        if wait {
            // Synchronous, so the process cannot exit mid-transaction.
            store.persistAndWait(events)
        } else {
            store.persist(events)
        }
        // Refresh the Settings counts and the vocabulary cache off the critical path.
        Task.detached(priority: .utility) { [weak self, store] in
            let counts = store.counts()
            await MainActor.run { [weak self] in
                self?.eventCount = counts.events
                self?.phraseCount = counts.phrases
                self?.onDidPersist?()
            }
        }
    }

    private func loadCounts() async {
        let counts = await Task.detached(priority: .utility) { [store] in
            store.counts()
        }.value
        eventCount = counts.events
        phraseCount = counts.phrases
        if status == .loading {
            status = .ready
        }
    }

    /// Writes any pending events immediately. Called from `applicationWillTerminate`, where there
    /// is no time left for the debounced save.
    func flush() {
        persistTask?.cancel()
        persistTask = nil
        persistNow(wait: true)
    }

    // MARK: - Deletion

    /// Deletes the database file and rotates the encryption key (see `PersistentMemoryStore`).
    /// The in-memory buffer is dropped first so a late flush cannot resurrect deleted data.
    func clearAll() {
        persistTask?.cancel()
        persistTask = nil
        pending = []
        do {
            try store.destroy()
            clearError = nil
        } catch {
            clearError = "Suggestion memory couldn't be deleted: \(error.localizedDescription)"
            GhostypeLogger.app.error("Suggestion memory could not be deleted: \(error)")
            return
        }
        eventCount = 0
        phraseCount = 0
        status = .ready
        onDidPersist?()
    }
}
