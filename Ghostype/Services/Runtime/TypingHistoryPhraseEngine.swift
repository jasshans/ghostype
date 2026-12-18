import Foundation
import Logging

/// Answers a request straight from typing history when history knows how the phrase ends, and
/// otherwise hands it to the real engine.
///
/// Why a wrapper around the router: a phrase shortcut is just another way to produce a
/// `SuggestionResult`, so the coordinator, overlay, and acceptance code need no changes to use it.
/// Sitting in front of `SuggestionEngineRouter` also means one check covers every engine, and the
/// live engine kind is read at request time so the endpoint never gets history-derived text.
///
/// Lifetime: built once in `GhostypeAppEnvironment` around the router and owned by the coordinator
/// as its `suggestionEngine`.
@MainActor
final class TypingHistoryPhraseEngine: SuggestionGenerating {
    private let base: any SuggestionGenerating
    private let history: any SuggestionHistoryProviding
    private let engineKind: @MainActor () -> SuggestionEngineKind
    /// Personal n-gram model for instant (<1ms) predictions. Set by the environment
    /// after background build from typing history. Nil until built.
    var ngramEngine: PersonalNGramEngine?

    init(
        wrapping base: any SuggestionGenerating,
        history: any SuggestionHistoryProviding,
        engineKind: @escaping @MainActor () -> SuggestionEngineKind
    ) {
        self.base = base
        self.history = history
        self.engineKind = engineKind
    }

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        try await generateSuggestion(for: request, onPartial: nil)
    }

    func generateSuggestion(
        for request: SuggestionRequest,
        onPartial: (@MainActor (SuggestionResult) -> Void)?
    ) async throws -> SuggestionResult {
        let started = ProcessInfo.processInfo.systemUptime
        // Structured-text path: a URL, email, filename, or section number in progress
        // completes deterministically from the user's own evidence, before the n-gram
        // layer (which tokenizes punctuation away and cannot see these tokens) and
        // before the model (which would invent the rest of a domain). Evidence is only
        // what the request already carries under the existing local-only rules:
        // history examples and learned vocabulary are empty for the endpoint engine,
        // so nothing new is collected and nothing leaves this Mac. The current-word
        // length bound is deliberately not applied: this completes the one token
        // being typed, which is what that setting exists to limit prose to.
        if let structured = StructuredTextCompletionPolicy.completion(for: .init(
            precedingText: request.context.precedingText,
            trailingText: request.context.trailingText,
            evidence: request.historyExamples + request.learnedVocabulary
                + [request.visualContextSummary].compactMap { $0 },
            isSecure: request.context.isSecure
        )) {
            GhostypeLogger.suggestion.debug(
                "Answered from structured text",
                metadata: [
                    "request_id": .string(request.requestID),
                    "engine": .string("structured"),
                    "kind": .string(String(describing: structured.kind))
                ]
            )
            return SuggestionResult(
                generation: request.generation,
                rawText: structured.text,
                text: structured.text,
                latency: ProcessInfo.processInfo.systemUptime - started,
                spacingIsExact: true
            )
        }
        // N-gram fast path: synchronous <1ms chained prediction from the personal
        // n-gram model. Chains whole familiar phrases ("to hearing from you"), which is
        // what makes the stream feel instant like Cotypist — no inference, no waiting.
        // Falls through to phrase/LLM if the n-gram has no confident prediction.
        if let ngram = ngramEngine {
            let chains = ngram.predictChains(for: request.context.precedingText).compactMap { Self.bounded($0, for: request) }
            if let prediction = chains.first {
                GhostypeLogger.suggestion.debug(
                    "Answered from n-gram",
                    metadata: ["request_id": .string(request.requestID), "engine": .string("ngram")]
                )
                return SuggestionResult(
                    generation: request.generation,
                    rawText: prediction,
                    text: prediction,
                    latency: ProcessInfo.processInfo.systemUptime - started,
                    spacingIsExact: true,
                    alternatives: Array(chains.dropFirst())
                )
            }
        }
        if let phrase = history.phraseContinuation(for: request, engine: engineKind()).flatMap({ Self.bounded($0, for: request) }) {
            GhostypeLogger.suggestion.debug(
                "Answered from typing history",
                metadata: ["request_id": .string(request.requestID), "engine": .string("history")]
            )
            // The phrase is the user's own text, character for character, including the leading
            // space, so the ghost renders it exactly instead of re-deciding the word boundary.
            return SuggestionResult(
                generation: request.generation,
                rawText: phrase,
                text: phrase,
                latency: ProcessInfo.processInfo.systemUptime - started,
                spacingIsExact: true
            )
        }
        return try await base.generateSuggestion(for: request, onPartial: onPartial)
    }

    /// These fast paths skip `SuggestionTextNormalizer`, so "Current word only" is applied here too.
    /// An answer that only starts the next word falls through to the model (which is cut the same way).
    private static func bounded(_ text: String, for request: SuggestionRequest) -> String? {
        guard request.wordRange?.isCurrentWordOnly == true else { return text }
        let word = SuggestionLengthPolicy.currentWordOnly(text, precedingText: request.context.precedingText)
        return word.isEmpty ? nil : word
    }

    func resetCachedGenerationContext() async {
        await base.resetCachedGenerationContext()
    }

    func prewarm(for request: SuggestionRequest) async {
        await base.prewarm(for: request)
    }
}
