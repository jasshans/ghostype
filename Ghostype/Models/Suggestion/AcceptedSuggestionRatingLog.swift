import Foundation

/// Opt-in, local list of recently accepted suggestions that the user can rate in
/// Settings → Performance. Each entry knows whether it was a follow-up: a suggestion accepted
/// soon after another one in the same app. Comparing the "helpful" share of first suggestions
/// with follow-ups shows when the next suggestion feels less useful.
///
/// Privacy: off by default, keeps only the latest `maximumEntries`, never records secure fields,
/// and stays on this Mac in `UserDefaults`.
nonisolated struct AcceptedSuggestionRatingLog: Codable, Equatable {
    enum Rating: String, Codable, Equatable {
        case helpful
        case notHelpful
    }

    struct Entry: Codable, Equatable, Identifiable {
        let id: UUID
        let text: String
        let appIdentifier: String
        let acceptedAt: Date
        /// Id of the accepted suggestion this one followed; nil for a first suggestion.
        let followsEntryID: UUID?
        var rating: Rating?

        var isFollowUp: Bool { followsEntryID != nil }
    }

    struct Summary: Equatable {
        var firstRated = 0
        var firstHelpful = 0
        var followUpRated = 0
        var followUpHelpful = 0

        var firstHelpfulShare: Double? { firstRated > 0 ? Double(firstHelpful) / Double(firstRated) : nil }
        var followUpHelpfulShare: Double? {
            followUpRated > 0 ? Double(followUpHelpful) / Double(followUpRated) : nil
        }
    }

    static let maximumEntries = 40
    /// An acceptance within this many seconds of the previous one, in the same app, is a follow-up.
    static let followUpWindowSeconds: TimeInterval = 20
    /// Long accepted texts are trimmed for display; ratings only need enough to recognise them.
    static let maximumTextLength = 160

    private(set) var entries: [Entry] = []

    /// Newest first.
    var recentEntries: [Entry] { entries.reversed() }

    @discardableResult
    mutating func recordAccepted(text: String, appIdentifier: String, isSecure: Bool, at date: Date = Date()) -> Entry? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSecure, !trimmed.isEmpty else { return nil }
        var follows: UUID?
        if let last = entries.last, last.appIdentifier == appIdentifier,
           date.timeIntervalSince(last.acceptedAt) <= Self.followUpWindowSeconds,
           date >= last.acceptedAt {
            follows = last.id
        }
        let entry = Entry(
            id: UUID(),
            text: String(trimmed.prefix(Self.maximumTextLength)),
            appIdentifier: appIdentifier,
            acceptedAt: date,
            followsEntryID: follows,
            rating: nil
        )
        entries.append(entry)
        if entries.count > Self.maximumEntries { entries.removeFirst(entries.count - Self.maximumEntries) }
        return entry
    }

    /// Sets, changes or (with nil) clears a rating.
    mutating func rate(_ id: UUID, _ rating: Rating?) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].rating = rating
    }

    func entry(id: UUID?) -> Entry? {
        guard let id else { return nil }
        return entries.first { $0.id == id }
    }

    var summary: Summary {
        var summary = Summary()
        for entry in entries {
            guard let rating = entry.rating else { continue }
            let helpful = rating == .helpful ? 1 : 0
            if entry.isFollowUp {
                summary.followUpRated += 1
                summary.followUpHelpful += helpful
            } else {
                summary.firstRated += 1
                summary.firstHelpful += helpful
            }
        }
        return summary
    }
}
