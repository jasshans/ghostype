import Foundation
import XCTest
@testable import Ghostype

/// Locks how `LlamaSuggestionEngine` translates a `SuggestionRequest` into runtime calls: the
/// sampling options it hands the runtime and the caret boundary used only for safe overflow trims.
@MainActor
final class LlamaSuggestionEngineTests: XCTestCase {
    func test_generationOptions_mapRequestKnobsAndFieldShape() async throws {
        let runtime = RecordingRuntime()
        let engine = LlamaSuggestionEngine(runtimeManager: runtime)

        _ = try await engine.generateSuggestion(for: GhostypeTestFixtures.suggestionRequest(
            prefixText: "hel",
            prompt: "hel",
            trailingText: "lo there",
            maxPredictionTokens: 12,
            isMultiLineEnabled: false
        ))
        _ = try await engine.generateSuggestion(for: GhostypeTestFixtures.suggestionRequest(
            prefixText: "Hello ",
            prompt: "Hello ",
            isMultiLineEnabled: true
        ))

        XCTAssertEqual(runtime.generatedOptions.count, 2)
        let midWord = try XCTUnwrap(runtime.generatedOptions.first)
        XCTAssertEqual(midWord.maxPredictionTokens, 12)
        XCTAssertEqual(midWord.temperature, 0.1)
        XCTAssertEqual(midWord.topK, 20)
        XCTAssertEqual(midWord.topP, 0.7)
        XCTAssertEqual(midWord.minP, 0.08)
        XCTAssertEqual(midWord.repetitionPenalty, 1.05)
        XCTAssertEqual(midWord.seed, 42)
        // Single-line suggestions end at the model's line break instead of masking it, so the
        // model never carries the next line's content onto this one.
        XCTAssertFalse(midWord.singleLine)
        XCTAssertTrue(midWord.stopAtLineBreak, "A single-line suggestion must end at the model's line break")
        XCTAssertTrue(midWord.forceWordContinuation, "A caret between letters must continue the word")

        let afterSpace = try XCTUnwrap(runtime.generatedOptions.last)
        XCTAssertFalse(afterSpace.singleLine)
        XCTAssertFalse(afterSpace.stopAtLineBreak)
        XCTAssertFalse(afterSpace.forceWordContinuation)
    }

    /// The prefill and the following generation must share one sampling fingerprint, otherwise
    /// the runtime rejects the warmed KV and the prewarm was wasted work.
    func test_prewarm_usesTheSameOptionsAsTheFollowingGeneration() async throws {
        let runtime = RecordingRuntime()
        let engine = LlamaSuggestionEngine(runtimeManager: runtime)
        let request = GhostypeTestFixtures.suggestionRequest(prefixText: "Dear team", prompt: "Dear team")

        await engine.prewarm(for: request)
        _ = try await engine.generateSuggestion(for: request)

        XCTAssertEqual(runtime.prefilledOptions, runtime.generatedOptions)
        XCTAssertEqual(runtime.prefilledOptions.count, 1)
    }

    func test_reuseBoundaryMarksTheCaretPrefixInsideTheRenderedPrompt() {
        let request = GhostypeTestFixtures.suggestionRequest(
            prefixText: "typed",
            prompt: "stable context\n\ntyped"
        )

        XCTAssertEqual(
            LlamaSuggestionEngine.caretPrefixStartBytes(for: request),
            "stable context\n\n".utf8.count
        )
    }

    /// A bare caret prefix starts at byte zero; a genuine failure resets cache, a cancel does not.
    func test_everyRequestOffersTheCaretBoundaryAndOnlyFailuresReset() async throws {
        let runtime = RecordingRuntime()
        let engine = LlamaSuggestionEngine(runtimeManager: runtime)
        let first = GhostypeTestFixtures.suggestionRequest(prefixText: "Hello", prompt: "Hello")
        let extended = GhostypeTestFixtures.suggestionRequest(prefixText: "Hello wo", prompt: "Hello wo")

        _ = try await engine.generateSuggestion(for: first)
        runtime.generateError = LlamaRuntimeError.cancelled
        _ = try? await engine.generateSuggestion(for: extended)
        XCTAssertEqual(runtime.resetCount, 0)
        runtime.generateError = LlamaRuntimeError.generationFailed("decode failed")
        _ = try? await engine.generateSuggestion(for: extended)
        runtime.generateError = nil
        _ = try await engine.generateSuggestion(for: extended)

        XCTAssertEqual(runtime.cachedPrefixHints, [0, 0, 0, 0])
        XCTAssertEqual(runtime.resetCount, 1)
    }
}

/// Records every runtime call's options and reuse hint so the engine's request mapping can be
/// asserted without loading a model.
@MainActor
private final class RecordingRuntime: LlamaRuntimeGenerating {
    var generateError: Error?
    private(set) var generatedOptions: [LlamaGenerationOptions] = []
    private(set) var prefilledOptions: [LlamaGenerationOptions] = []
    private(set) var cachedPrefixHints: [Int?] = []
    private(set) var resetCount = 0

    func generate(
        prompt: String,
        cachedPrefixBytes: Int?,
        options: LlamaGenerationOptions
    ) async throws -> LlamaGenerationOutput {
        generatedOptions.append(options)
        cachedPrefixHints.append(cachedPrefixBytes)
        if let generateError {
            throw generateError
        }
        return .text(" ok")
    }

    func resetPromptCache() {
        resetCount += 1
    }

    func prefill(prompt: String, cachedPrefixBytes: Int?, options: LlamaGenerationOptions) async throws {
        prefilledOptions.append(options)
    }
}
