import Foundation

/// File overview:
/// The one place that names where Ghostype's help links go. The Home footer, the About pane, the
/// menu bar popover and the bug-report action all read from here, so changing an address is a
/// one-line edit instead of a hunt through the UI files.
enum ProjectLinks {
    /// The project's GitHub repository: source, releases and the issue tracker.
    ///
    /// Source, Support and Guide all open this page — it carries the readme, the release list and
    /// the link to the issue tracker, so one address covers every "where do I look this up" button.
    static let repository: URL? = URL(string: "https://github.com/jasshans/ghostype")

    /// The repository's issue tracker. Used only by the bug-report action, which appends the
    /// user's host details so the landing form arrives pre-filled.
    static let issues: URL? = URL(string: "https://github.com/jasshans/ghostype/issues")
}
