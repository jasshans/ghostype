import Foundation
import XCTest
@testable import Ghostype

/// Opt-in real-model checks for the Swift/native boundary. Pure byte-buffer tests cover individual
/// Unicode fragments; these tests verify that a loaded runtime streams and restores full requests.
final class LlamaRuntimeCoreIntegrationTests: XCTestCase {
    func testRestoredRequestMatchesFreshRequest() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let prompt = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        let cold = try core.generate(prompt: prompt, options: options)
        let warm = try core.generate(prompt: prompt, cachedPrefixBytes: prompt.utf8.count, options: options)
        XCTAssertFalse(cold.text.isEmpty)
        XCTAssertEqual(warm.text, cold.text, "Discarded suggestions must not change sampler or prompt state")
        XCTAssertEqual(warm.averageLogprob, cold.averageLogprob)
        XCTAssertEqual(warm.suppressedByLowConfidence, cold.suppressedByLowConfidence)
    }

    /// Cache reuse must reset the distribution sampler as well as native KV. A fixed seed belongs
    /// to each request, so repeatedly discarding a sampled suggestion cannot advance the next
    /// request's random stream or leave generated words in its repetition history.
    func testSampledRestoredRequestResetsRandomStreamAndRepetitionHistory() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let prompt = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"

        for configuration in sampledConfigurations {
            core.resetPromptCache()
            let cold = try core.generate(prompt: prompt, options: configuration.options)
            XCTAssertFalse(cold.text.isEmpty, configuration.label)
            for repetition in 1...2 {
                let reused = try core.generate(
                    prompt: prompt, cachedPrefixBytes: prompt.utf8.count, options: configuration.options
                )
                XCTAssertEqual(
                    reused.text, cold.text,
                    "\(configuration.label), discarded tail \(repetition): sampler state must restart from the writer's prompt"
                )
            }
        }
    }

    /// Changing the writer's prompt exercises restoration beyond an identical-request shortcut.
    /// The same edited prompt must produce the same sampled continuation with retained native
    /// state or a freshly reset cache; neither the discarded tail nor its RNG draws are context.
    func testSampledEditedPromptMatchesFreshStateAfterDiscardedGeneration() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let original = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        let editedPrompts = [original + " feedback", String(original.dropLast(2)) + "our feedback"]

        for configuration in sampledConfigurations {
            for edited in editedPrompts {
                core.resetPromptCache()
                _ = try core.generate(prompt: original, options: configuration.options)
                let hint = zip(original.utf8, edited.utf8).prefix { $0.0 == $0.1 }.count
                let reused = try core.generate(
                    prompt: edited, cachedPrefixBytes: hint, options: configuration.options
                )
                core.resetPromptCache()
                let fresh = try core.generate(prompt: edited, options: configuration.options)
                XCTAssertFalse(fresh.text.isEmpty, configuration.label)
                XCTAssertEqual(
                    reused.text, fresh.text,
                    "\(configuration.label): retained generation changed the sampled result for \(edited)"
                )
            }
        }
    }

    func testHealingStreamsOnlyValidCumulativeContinuation() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        // Include both a partial word and a completed word. Healing permits a whitespace-leading
        // next token after a complete word; it does not force another letter onto every word.
        for prompt in ["Please send me the sched", "Please send me the schedule", "The café serves "] {
            var partials: [String] = []
            let result = try core.generate(prompt: prompt, options: options) { partials.append($0) }
            XCTAssertFalse(result.text.isEmpty)
            XCTAssertFalse(result.text.contains("\u{FFFD}"))
            XCTAssertEqual(partials.last, result.text)
            for pair in zip(partials, partials.dropFirst()) {
                XCTAssertTrue(pair.1.hasPrefix(pair.0), "Streaming text must grow monotonically")
            }
        }
    }

    /// Each transition starts with a generated tail still in native KV. Appending, retokenizing,
    /// and shortening must restore only the shared prompt or fall back to a fresh sequence; the
    /// previous prediction must never become context merely because it remains allocated.
    func testRetainedGenerationTailDoesNotChangeEditedPromptResults() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let original = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        let editedPrompts = [
            original + " feedback",
            String(original.dropLast(2)) + "our feedback",
            String(original.dropLast(18)),
            "A different document starts with the following summary of the project"
        ]

        for edited in editedPrompts {
            _ = try core.generate(prompt: original, options: options)
            let hint = zip(original.utf8, edited.utf8).prefix { $0.0 == $0.1 }.count
            let reused = try core.generate(prompt: edited, cachedPrefixBytes: hint, options: options)
            core.resetPromptCache()
            let fresh = try core.generate(prompt: edited, options: options)
            XCTAssertEqual(reused.text, fresh.text, "Retained tail changed the completion for: \(edited)")
            XCTAssertEqual(reused.averageLogprob, fresh.averageLogprob)
        }
    }

    /// Reuse is decided from the token prefix, not from the caller's byte hint. A request without a
    /// hint (the tracker had no record, e.g. after a cancelled request) must still keep the shared
    /// prompt and produce exactly the fresh result. With a sliding-window model this is the case
    /// `swa_full` enables: the trim lands inside the window instead of rebuilding.
    func testHintlessEditReusesPromptAndMatchesFreshRequest() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        core.isParkingEnabled = { false }
        let original = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        for edited in [original + " feedback", String(original.dropLast(2)) + "our feedback"] {
            core.resetPromptCache()
            _ = try core.generate(prompt: original, options: options)
            let reused = try core.generate(prompt: edited, options: options)
            XCTAssertGreaterThan(core.lastReusedPromptTokens, 0, "A shared token prefix must be kept without a hint: \(edited)")
            core.resetPromptCache()
            let fresh = try core.generate(prompt: edited, options: options)
            XCTAssertEqual(core.lastReusedPromptTokens, 0)
            XCTAssertEqual(reused.text, fresh.text, "Hintless reuse changed the completion for: \(edited)")
        }
    }

    /// An unchanged prompt (the usual case while typing inside a word, where healing drops the word
    /// fragment) must re-sample from remembered logits without decoding, and match a cold run, both
    /// for an identical request and for one that only extends the healed word.
    func testUnchangedPromptReseedsWithoutDecodeAndMatchesFreshRequest() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let prompt = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        let cold = try core.generate(prompt: prompt, options: options)
        let warm = try core.generate(prompt: prompt, options: options)
        XCTAssertTrue(core.lastSkippedPromptDecode, "An identical prompt must not decode again")
        XCTAssertEqual(warm.text, cold.text)

        for (typed, next) in [(" feed", " feedb"), (" sched", " schedu")] {
            core.resetPromptCache()
            _ = try core.generate(prompt: prompt + typed, options: options)
            let reused = try core.generate(prompt: prompt + next, options: options)
            core.resetPromptCache()
            let fresh = try core.generate(prompt: prompt + next, options: options)
            XCTAssertEqual(reused.text, fresh.text, "Mid-word reuse changed the completion for: \(next)")
        }
    }

    /// "Remember recent fields": leaving field A for an unrelated field B and coming back must
    /// resume A's parked KV (only the typed delta decodes) and produce exactly the cold result.
    func testParkedFieldResumesWarmAndMatchesFreshRequest() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        core.isParkingEnabled = { true }
        let fieldA = "Hi Alex, thanks for sending the project update yesterday afternoon. I went through the " +
            "budget, the hiring plan and the revised launch timeline, and overall it looks solid. I will " +
            "review the schedule with the team on Monday and send you my"
        let fieldB = "Grocery list for the weekend: eggs, oat milk, two lemons, basil, parmesan, sourdough bread, " +
            "coffee beans, dark chocolate, and something for"

        _ = try core.generate(prompt: fieldA, options: options)
        core.resetPromptCache()
        _ = try core.generate(prompt: fieldB, options: options)
        core.resetPromptCache()
        let resumed = try core.generate(prompt: fieldA + " notes", options: options)
        XCTAssertGreaterThan(core.lastReusedPromptTokens, 32, "Field A's prompt must come back from the parked pool")

        core.isParkingEnabled = { false }
        core.resetPromptCache()
        let fresh = try core.generate(prompt: fieldA + " notes", options: options)
        XCTAssertEqual(core.lastReusedPromptTokens, 0)
        XCTAssertEqual(resumed.text, fresh.text, "A resumed snapshot changed the completion")
    }

    /// Real prompts all open with the same words. Reusing those must not cost the field that was left its reading.
    func testFieldsWithTheSameOpeningWordsBothComeBackWarm() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        core.isParkingEnabled = { true }
        let opening = "Format: chat message. "
        let fieldA = opening + "Hi Alex, thanks for sending the project update yesterday afternoon. I went through the " +
            "budget, the hiring plan and the revised launch timeline, and overall it looks solid. I will review the"
        let fieldB = opening + "Grocery list for the weekend: eggs, oat milk, two lemons, basil, parmesan, sourdough bread, " +
            "coffee beans, dark chocolate, a bag of oranges, washing powder, candles for the dinner table, and something for"
        for field in [fieldA, fieldB] {
            _ = try core.generate(prompt: field, options: options)
            core.resetPromptCache()
        }
        for field in [fieldA, fieldB] {
            _ = try core.generate(prompt: field + " my", options: options)
            XCTAssertGreaterThan(core.lastReusedPromptTokens, 32)
            core.resetPromptCache()
        }
    }

    func testOverBudgetPromptKeepsCaretPrefixAndReusesItUntilNextTrimChunk() throws {
        let core = try makeCore()
        defer { core.shutdown() }

        let preface = String(repeating: "日", count: 800)
        let typed = String(repeating: "word ", count: 650)
        let boundary = preface.utf8.count + "\n\n".utf8.count
        let prompt = preface + "\n\n" + typed

        _ = try core.generate(prompt: prompt, cachedPrefixBytes: boundary, options: options)
        let extended = prompt + "again"
        _ = try core.generate(prompt: extended, cachedPrefixBytes: boundary, options: options)

        XCTAssertGreaterThan(
            core.lastReusedPromptTokens,
            800,
            "The stable preface and retained caret text should reuse KV while the chunk start is unchanged."
        )
    }

    /// A different output budget or sampler setting must not discard the cached prompt: the budget
    /// lives in the Swift loop and the sampler chain is swapped in place. The reused request must
    /// still sample exactly like a fresh sequence built with the new settings.
    func testSamplingChangeKeepsPromptAndMatchesFreshRequest() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let prompt = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        for configuration in sampledConfigurations {
            core.resetPromptCache()
            _ = try core.generate(prompt: prompt, options: options)
            let changed = LlamaGenerationOptions(
                maxPredictionTokens: configuration.options.maxPredictionTokens - 4,
                temperature: configuration.options.temperature,
                topK: configuration.options.topK,
                topP: configuration.options.topP,
                minP: configuration.options.minP,
                repetitionPenalty: configuration.options.repetitionPenalty,
                seed: configuration.options.seed,
                stopAtArgmaxEOG: false
            )
            let reused = try core.generate(prompt: prompt, options: changed)
            XCTAssertGreaterThan(core.lastReusedPromptTokens, 0, "\(configuration.label): sampling change must keep the prompt")
            core.resetPromptCache()
            let fresh = try core.generate(prompt: prompt, options: changed)
            XCTAssertEqual(reused.text, fresh.text, "\(configuration.label): swapped sampler diverged from a fresh one")
        }
    }

    func testCancelledRetainedTailCanBeRestoredByNextRequest() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let prompt = "Hi Alex, thanks for sending the project update. I will review the schedule and send you my"
        let operationID = UUID()
        var didCancel = false
        _ = try core.generate(prompt: prompt, options: options, operationID: operationID) { _ in
            // This deterministic native cancellation happens after visible generation began,
            // exercising restoration of a retained tail and a still-set cancellation flag.
            if !didCancel {
                didCancel = true
                core.abortInFlightGeneration(operationID: operationID)
            }
        }
        XCTAssertTrue(didCancel)
        let reused = try core.generate(prompt: prompt, cachedPrefixBytes: prompt.utf8.count, options: options)
        core.resetPromptCache()
        let fresh = try core.generate(prompt: prompt, options: options)
        XCTAssertEqual(reused.text, fresh.text)
    }

    /// Typing, a wrong letter, deleted words and a deleted sentence must never decode the document
    /// before the caret again. A hybrid model can only return to a saved state, not cut its memory.
    func testTypingAndEditingKeepThePromptWarm() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        let document = String(repeating: "We reviewed the project schedule and agreed on the next steps. ", count: 40)
        let sentence = "I will send the updated budget to Katherine on Wednesday, then we discuss reimbursements."
        let typed = sentence.indices.map { document + sentence[...$0] }
        let edits = [
            document + "I will send tz", document + "I will send t",
            document + sentence, document + sentence.dropLast(5), document + sentence.dropLast(15),
            document + sentence, document + sentence.dropLast(45), document + sentence, document + "Then"
        ]
        _ = try core.generate(prompt: document, options: options)

        func milliseconds(_ prompts: [String]) throws -> (sorted: [Double], rebuilds: [String]) {
            var times: [Double] = []
            var rebuilds: [String] = []
            for prompt in prompts {
                let started = DispatchTime.now().uptimeNanoseconds
                _ = try core.generate(prompt: prompt, options: options)
                times.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
                if core.lastReusedPromptTokens == 0, !core.lastSkippedPromptDecode { rebuilds.append(String(prompt.suffix(12))) }
            }
            return (times.sorted(), rebuilds)
        }
        for (label, prompts) in [("typing", typed), ("editing", edits)] {
            let result = try milliseconds(prompts)
            print("typing latency \(label) ms: median \(Int(result.sorted[result.sorted.count / 2])) max \(Int(result.sorted.last ?? 0)) rebuilds \(result.rebuilds)")
            XCTAssertEqual(result.rebuilds, [], label)
        }

        let last = document + "Then we"
        let reused = try core.generate(prompt: last, options: options)
        core.resetPromptCache()
        XCTAssertEqual(reused.text, try core.generate(prompt: last, options: options).text)
    }

    /// The next key cancels a request whose prompt is still being read. What was read must be kept:
    /// throwing it away made every key during a long read start again from zero.
    func testCancelledPromptReadIsContinuedByTheNextRequest() throws {
        let core = try makeCore()
        defer { core.shutdown() }
        core.isParkingEnabled = { false }
        let document = String(repeating: "We reviewed the project schedule and agreed on the next steps. ", count: 75)
        let operationID = UUID()
        // The first decode after a model load is slow; 0.2 s lands inside the read of 900 tokens.
        _ = try core.generate(prompt: "Hello", options: options)
        core.resetPromptCache()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { core.abortInFlightGeneration(operationID: operationID) }
        XCTAssertThrowsError(try core.generate(prompt: document, options: options, operationID: operationID)) {
            XCTAssertTrue($0 is CancellationError)
        }

        let next = document + "Then we"
        let continued = try core.generate(prompt: next, options: options)
        XCTAssertGreaterThan(core.lastReusedPromptTokens, 0)
        // A key during a warm read must not cost the document either.
        let warmID = UUID()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) { core.abortInFlightGeneration(operationID: warmID) }
        _ = try? core.generate(prompt: next + " will send the final report to the whole team before Friday", options: options, operationID: warmID)
        _ = try core.generate(prompt: next, options: options)
        XCTAssertTrue(core.lastReusedPromptTokens > 0 || core.lastSkippedPromptDecode)

        core.resetPromptCache()
        XCTAssertEqual(continued.text, try core.generate(prompt: next, options: options).text)
    }

    private var options: LlamaGenerationOptions {
        LlamaGenerationOptions(
            maxPredictionTokens: 12,
            temperature: 0,
            topK: 20,
            topP: 0.7,
            minP: 0.08,
            repetitionPenalty: 1.05,
            seed: 42,
            stopAtArgmaxEOG: false
        )
    }

    /// The first two entries cover the production sampler and this round's no-penalty candidate.
    /// Their low temperature can collapse to one allowed token, so the final diagnostic entry
    /// deliberately leaves more choices available and makes a missing RNG reset observable.
    /// These are per-test values; they never change app preferences or the benchmark defaults.
    private var sampledConfigurations: [(label: String, options: LlamaGenerationOptions)] {
        [
            ("sampled baseline", 0.1, 20, 0.7, 0.08, 1.05),
            ("sampled without repetition penalty", 0.1, 20, 0.7, 0.08, 1.0),
            ("RNG diagnostic", 0.8, 0, 1.0, 0.0, 1.0)
        ].map { label, temperature, topK, topP, minP, repetitionPenalty in
            (label, LlamaGenerationOptions(
                maxPredictionTokens: 12,
                temperature: temperature,
                topK: topK,
                topP: topP,
                minP: minP,
                repetitionPenalty: repetitionPenalty,
                seed: 42,
                stopAtArgmaxEOG: false
            ))
        }
    }

    /// Needs no model: a prepare the user already moved past must stop before the native load, which
    /// would report the missing file instead.
    @MainActor
    func testACancelledPrepareDoesNotLoadItsModel() async {
        let core = LlamaRuntimeCore()
        let modelURL = URL(fileURLWithPath: "/nonexistent/model.gguf")
        let resolved = ResolvedLlamaRuntime(
            runtimeDirectoryURL: modelURL.deletingLastPathComponent(), modelFileURL: modelURL, modelDisplayName: "model"
        )
        let configuration = LlamaRuntimeConfiguration(
            runtimeDirectoryPath: nil, preferredModelNames: [], contextWindowTokens: 512, batchSize: 128, gpuLayerCount: 0
        )
        let result = await Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try core.prepare(resolvedRuntime: resolved, configuration: configuration)
        }.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    private func makeCore() throws -> LlamaRuntimeCore {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["GHOSTYPE_TEST_MODEL_PATH"] ?? environment["GHOSTYPE_EVAL_MODEL_PATH"],
              path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("Set GHOSTYPE_TEST_MODEL_PATH to an absolute GGUF path for native integration tests")
        }
        let modelURL = URL(fileURLWithPath: path)
        let core = LlamaRuntimeCore()
        _ = try core.prepare(
            resolvedRuntime: ResolvedLlamaRuntime(
                runtimeDirectoryURL: modelURL.deletingLastPathComponent(),
                modelFileURL: modelURL,
                modelDisplayName: modelURL.lastPathComponent
            ),
            configuration: LlamaRuntimeConfiguration(
                runtimeDirectoryPath: nil,
                preferredModelNames: [],
                contextWindowTokens: 1024,
                batchSize: 256,
                gpuLayerCount: -1
            )
        )
        return core
    }
}
