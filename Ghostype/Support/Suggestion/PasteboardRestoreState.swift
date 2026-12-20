import Foundation

/// Pure bookkeeping for a clipboard value temporarily replaced by Ghostype while inserting text.
/// The generation prevents a cancelled, already-enqueued restore from clearing a newer paste.
struct PasteboardRestoreState<Snapshot> {
    private(set) var savedSnapshot: Snapshot?
    private(set) var ghostypeChangeCount: Int?
    private(set) var generation = 0

    /// Reuses Ghostype's original snapshot while its paste is still on the pasteboard. If the
    /// pasteboard changed in between accepts, that change came from the user and becomes the new
    /// value to restore after this paste.
    mutating func snapshotForPaste(
        changeCount: Int,
        captureCurrentSnapshot: () -> Snapshot
    ) -> Snapshot {
        if let savedSnapshot, ghostypeChangeCount == changeCount {
            generation += 1
            ghostypeChangeCount = nil
            return savedSnapshot
        }
        let captured = captureCurrentSnapshot()
        savedSnapshot = captured
        generation += 1
        ghostypeChangeCount = nil
        return captured
    }

    /// Records a successful Ghostype write and returns the generation its delayed restore owns.
    mutating func didWritePasteboard(changeCount: Int) -> Int {
        generation += 1
        ghostypeChangeCount = changeCount
        return generation
    }

    func shouldRestore(generation: Int, changeCount: Int) -> Bool {
        self.generation == generation && ghostypeChangeCount == changeCount
    }

    /// Clears state only for the currently scheduled restore. A stale work item cannot clear a
    /// later snapshot or generation.
    @discardableResult
    mutating func finish(generation: Int) -> Bool {
        guard self.generation == generation else { return false }
        savedSnapshot = nil
        ghostypeChangeCount = nil
        self.generation += 1
        return true
    }

    mutating func abandon() {
        savedSnapshot = nil
        ghostypeChangeCount = nil
        generation += 1
    }
}
