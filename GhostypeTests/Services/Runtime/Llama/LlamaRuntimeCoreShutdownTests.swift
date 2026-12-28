import XCTest
@testable import Ghostype

/// The shutdown gate, tested without a model: an operation is held open through the same
/// begin/end pair `generate` and `prefill` use.
final class LlamaRuntimeCoreShutdownTests: XCTestCase {
    func test_shutdownTimeout_keepsModelUntilActiveOperationEnds() throws {
        let core = LlamaRuntimeCore()
        try core.beginActiveOperation()

        core.shutdown(timeoutSeconds: 0.05)

        XCTAssertEqual(core.modelUnloadCount, 0, "The model was freed while an operation could still use it")
        XCTAssertEqual(generateError(core), "The runtime is shutting down.", "New work must stay refused")

        core.endActiveOperation()
        core.shutdown(timeoutSeconds: 5)

        XCTAssertEqual(core.modelUnloadCount, 1, "A later shutdown must finish the unload")
        XCTAssertEqual(generateError(core), "The llama model is not loaded.")
    }

    /// A running operation holds the cache lock until it ends, so waiting for that lock after the
    /// timeout would keep the app from quitting.
    func test_shutdownTimeout_returnsWhileCacheLockIsHeld() throws {
        let core = LlamaRuntimeCore()
        let lockHeld = expectation(description: "cache lock held")
        let releaseLock = DispatchSemaphore(value: 0)
        // `resetPromptCache` reads this setting with the cache lock held.
        core.isParkingEnabled = {
            lockHeld.fulfill()
            releaseLock.wait()
            return false
        }
        try core.beginActiveOperation()
        let resetDone = expectation(description: "reset done")
        DispatchQueue.global().async {
            core.resetPromptCache()
            resetDone.fulfill()
        }
        wait(for: [lockHeld], timeout: 10)

        let shutdownReturned = expectation(description: "shutdown returned")
        DispatchQueue.global().async {
            core.shutdown(timeoutSeconds: 0.05)
            shutdownReturned.fulfill()
        }
        let result = XCTWaiter.wait(for: [shutdownReturned], timeout: 5)
        releaseLock.signal()
        wait(for: [resetDone], timeout: 10)

        XCTAssertEqual(result, .completed, "Shutdown waited past its timeout")
    }

    private func generateError(_ core: LlamaRuntimeCore) -> String? {
        let options = LlamaGenerationOptions(
            maxPredictionTokens: 1, temperature: 0, topK: 1, topP: 1, minP: 0,
            repetitionPenalty: 1, seed: 0, stopAtArgmaxEOG: false
        )
        do {
            _ = try core.generate(prompt: "Hello", options: options)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
