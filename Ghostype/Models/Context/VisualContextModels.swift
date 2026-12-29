import Foundation

/// File overview:
/// Shared value types for screenshot-derived prompt augmentation. These types keep the new
/// "visual context" pipeline explicit instead of hiding it inside `SuggestionCoordinator`.
///
/// The design goal is to model screenshot context as session state, just like suggestion state.
/// That makes stale-result handling and UI diagnostics much easier to reason about.

/// Tunables for converting a focused-input screenshot into OCR text for prompt injection.
/// These values are intentionally separate from `SuggestionConfiguration` because they govern
/// screenshot capture and OCR, not normal text completion behavior.
nonisolated struct VisualContextConfiguration: Equatable, Sendable {
    let snapshotDimension: Int
    let maxImageDimension: Int
    let minRecognizedCharacterCount: Int
    let maxRecognizedCharacters: Int
    var maxSummaryCharacters: Int
    /// The excerpt's share of the prompt, in estimated tokens. Applied while lines are still ranked by
    /// distance from the field: cutting the finished excerpt later always lost its last lines, which
    /// in a chat are the newest messages.
    var maxSummaryTokens = Int.max
    var capturesEntireWindow = false

    /// Larger context stays on-device. The endpoint profile keeps the smaller shipped crop,
    /// but no screen text ever reaches a network request: the request factory drops the
    /// visual-context excerpt entirely for the OpenAI-compatible engine, which may point
    /// at a public URL. Choosing a network backend is not consent to send screen contents.
    static let local = VisualContextConfiguration(
        snapshotDimension: 700,
        maxImageDimension: 2400,
        minRecognizedCharacterCount: 12,
        maxRecognizedCharacters: 12000,
        maxSummaryCharacters: 4000,
        capturesEntireWindow: true
    )

    static func forEngine(_ engine: SuggestionEngineKind) -> Self {
        engine == .openAICompatible ? .default : .local
    }

    /// `forEngine` bounded by what the prompt will really carry: the Speed pane's screen text limit
    /// and, for the local model, the screen's share of the prompt size.
    @MainActor
    static func forEngine(_ engine: SuggestionEngineKind, limits: SuggestionConfiguration) -> Self {
        var result = forEngine(engine)
        let label = BaseCompletionPromptRenderer.screenLabel
        // 0 turns the text off when the request is built; the capture itself stays valid.
        if engine != .openAICompatible, limits.maxScreenCharacters > label.count {
            result.maxSummaryCharacters = min(result.maxSummaryCharacters, limits.maxScreenCharacters - label.count)
        }
        if engine == .llamaOpenSource {
            result.maxSummaryTokens = BaseCompletionPromptRenderer.screenTokenShare(of: limits.llamaPromptTokenBudget)
                - TokenCountEstimator.estimate(label)
        }
        return result
    }

    static let `default` = VisualContextConfiguration(
        // Capture a wider field-centered area so OCR can see nearby labels and conversation turns.
        snapshotDimension: 700,
        // Vision's accurate mode benefits from more pixels, but OCR cost scales with pixel area
        // and a Retina capture of the 700pt strip arrives well above this cap either way. 1200
        // keeps typical 11-13pt UI text comfortably above Vision's recognition floor (the strip
        // is ~1000pt wide, so this is ~1.2 px/pt) while cutting the Vision workload ~44% versus
        // the previous 1600 cap.
        maxImageDimension: 1200,
        minRecognizedCharacterCount: 12,
        // Cleanup needs enough raw OCR to retain the task, filenames, and nearby messages.
        maxRecognizedCharacters: 5000,
        // The final prompt stays independently bounded after OCR cleanup.
        maxSummaryCharacters: 1500
    )
}

/// High-level lifecycle for screenshot-derived prompt context.
/// The coordinator publishes this directly so the menu can surface useful progress without
/// dumping low-level OCR or capture internals into the UI.
nonisolated enum VisualContextStatus: Equatable, Sendable {
    case idle
    case capturing
    case extractingText
    case ready
    case unavailable(String)
    case failed(String)

}

/// The final visual-context excerpt eventually injected into the completion prompt.
/// This is bounded, normalized OCR text. The visual-context path intentionally does not run a
/// second model summarizer because that would add latency and could invent context.
nonisolated struct VisualContextExcerpt: Equatable, Sendable {
    let text: String
    /// The app published this text itself, so a new line in it is really new and not a misread.
    var isAppText = false
}

/// Session-scoped state for screenshot-derived context tied to one focused field.
/// This is separate from `ActiveSuggestionSession` because the screenshot context belongs to the
/// focused input session itself, not to any one individual completion result.
nonisolated struct FocusedInputAugmentationSession: Equatable, Sendable {
    let sessionID: UUID
    let elementIdentifier: String
    /// Mirrors the monotonic counter from `FocusedInputSnapshot`. The coordinator compares this
    /// alongside `elementIdentifier` to avoid CFHash-recycling false positives.
    let focusChangeSequence: UInt64
    var status: VisualContextStatus
    var excerpt: VisualContextExcerpt?
}
