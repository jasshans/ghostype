import CoreGraphics
import XCTest
@testable import Ghostype

/// Direct tests for the Vision-backed OCR service boundary.
///
/// Screenshot-context tests usually stub OCR so they can focus on orchestration. This file exists
/// separately because the crash happened inside `ScreenTextExtractor`'s callback-to-async bridge,
/// which only runs when the real Vision request path is exercised.
final class ScreenTextExtractorTests: XCTestCase {
    func test_extractText_tinyImagesReturnNoRecognizedTextWithoutCrashing() async throws {
        let extractor = ScreenTextExtractor()

        for dimension in [1, 2] {
            let image = try makeSolidImage(width: dimension, height: dimension)
            await assertNoRecognizedText(from: image, extractor: extractor)
        }
    }

    func test_extractText_blankNormalImageReturnsNoRecognizedText() async throws {
        let image = try makeSolidImage(width: 128, height: 128)

        await assertNoRecognizedText(from: image, extractor: ScreenTextExtractor())
    }

    /// Lines 17 pt apart in a 982 pt window, whose left edges differ by recognition noise only: the
    /// order must be the page's, not the noise's.
    func test_readingOrderKeepsCloseLinesOfATallWindowTopToBottom() {
        let noise: [CGFloat] = [0.0014, 0, 0.0009, 0.0003, 0.0012]
        let boxes = noise.enumerated().map { line, offset in
            CGRect(x: 0.263 + offset, y: 0.9 - 0.0173 * CGFloat(line), width: 0.4, height: 0.013)
        }
        XCTAssertEqual(ScreenTextExtractor.readingOrder(of: boxes), [0, 1, 2, 3, 4])
        XCTAssertEqual(ScreenTextExtractor.readingOrder(of: boxes.reversed()), [4, 3, 2, 1, 0])
    }

    func test_readingOrderReadsOneRowLeftToRight() {
        let time = CGRect(x: 0.8, y: 0.502, width: 0.05, height: 0.011)
        let name = CGRect(x: 0.1, y: 0.5, width: 0.2, height: 0.014)
        let below = CGRect(x: 0.05, y: 0.48, width: 0.2, height: 0.014)
        XCTAssertEqual(ScreenTextExtractor.readingOrder(of: [below, time, name]), [2, 1, 0])
    }

    func test_uniformityDetectorSkipsOnlyPixelUniformImages() throws {
        XCTAssertTrue(ScreenImageUniformity.isUniform(try makeSolidImage(width: 128, height: 128)))
        XCTAssertFalse(ScreenImageUniformity.isUniform(try makeMarkedImage(width: 128, height: 128)))
    }

    func test_uniformityDetectorFindsSmallMarkBetweenSamplePoints() throws {
        XCTAssertFalse(ScreenImageUniformity.isUniform(try makeMarkedImage(width: 128, height: 128, markSize: 2)))
    }

    // MARK: - OCRWorkGate
    //
    // These pin the fix for a production hang: one Vision request wedged inside TextRecognition,
    // every later OCR pass parked its own GCD thread behind it, and after ~44 of them the process
    // hit libdispatch's thread limit, which starved AppKit's activation callbacks (the menu bar
    // popover stopped dismissing and stopped taking clicks). The gate must keep a wedged pass to one
    // thread and must never let a caller wait on it forever.

    func test_gate_returnsTheWorkResult() async throws {
        let gate = OCRWorkGate(label: "test.ocr.result")
        let value = try await gate.run(timeout: 5) { 42 }
        XCTAssertEqual(value, 42)
    }

    func test_gate_timesOutACallerWhoseWorkIsStuck() async throws {
        let gate = OCRWorkGate(label: "test.ocr.timeout")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }

        let startedAt = Date()
        do {
            _ = try await gate.run(timeout: 0.2) { release.wait(); return 1 }
            XCTFail("A stuck pass must not keep its caller waiting.")
        } catch OCRWorkGate.Failure.timedOut {
            XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        }
    }

    func test_gate_failsFastWhileAPassIsWedgedInsteadOfQueueingAnotherThread() async throws {
        let gate = OCRWorkGate(label: "test.ocr.wedged")
        let release = DispatchSemaphore(value: 0)
        let secondRan = LockedFlag()

        _ = try? await gate.run(timeout: 0.1) { release.wait(); return 1 }

        let startedAt = Date()
        do {
            _ = try await gate.run(timeout: 5) { secondRan.set(); return 2 }
            XCTFail("While a pass is past its timeout, new passes must be refused.")
        } catch OCRWorkGate.Failure.busy {
            XCTAssertLessThan(Date().timeIntervalSince(startedAt), 1, "Refusal must not wait out the timeout.")
        }

        // Once the wedged pass finally returns, the gate admits work again, and the refused pass
        // never ran late.
        release.signal()
        let value = try await waitForAdmission(gate)
        XCTAssertEqual(value, 3)
        XCTAssertFalse(secondRan.isSet)
    }

    func test_gate_skipsQueuedWorkWhoseCallerAlreadyGaveUp() async throws {
        let gate = OCRWorkGate(label: "test.ocr.abandoned")
        let release = DispatchSemaphore(value: 0)
        let firstStarted = DispatchSemaphore(value: 0)
        let queuedRan = LockedFlag()

        // A long pass (inside its timeout) occupies the serial queue.
        let first = Task { try await gate.run(timeout: 5) { firstStarted.signal(); release.wait(); return 1 } }
        firstStarted.wait()

        // A second caller queues behind it and times out before its turn.
        do {
            _ = try await gate.run(timeout: 0.1) { queuedRan.set(); return 2 }
            XCTFail("Expected the queued caller to time out.")
        } catch OCRWorkGate.Failure.timedOut {}

        release.signal()
        _ = try await first.value
        _ = try await gate.run(timeout: 5) { 0 } // drains the queue past the abandoned item
        XCTAssertFalse(queuedRan.isSet, "Work for a caller that already gave up must not run.")
    }

    func test_gate_cancellingTheCallerStopsItsWait() async throws {
        let gate = OCRWorkGate(label: "test.ocr.cancel")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }

        let task = Task { try await gate.run(timeout: 30) { release.wait(); return 1 } }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()

        let startedAt = Date()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation.")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(startedAt), 2)
        }
    }

    private func waitForAdmission(_ gate: OCRWorkGate) async throws -> Int {
        for _ in 0..<100 {
            if let value = try? await gate.run(timeout: 5, { 3 }) { return value }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw OCRWorkGate.Failure.busy
    }

    private func assertNoRecognizedText(
        from image: CGImage,
        extractor: ScreenTextExtractor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await extractor.extractText(from: image)
            XCTFail("Expected OCR to report no recognized text.", file: file, line: line)
        } catch ScreenTextExtractionError.noRecognizedText {
            // Expected: blank or degenerate screenshots should be treated as unavailable context.
        } catch {
            XCTFail("Expected noRecognizedText, got \(error).", file: file, line: line)
        }
    }

    private func makeSolidImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeMarkedImage(width: Int, height: Int, markSize: Int? = nil) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        let markWidth = markSize ?? max(2, width / 32)
        let markHeight = markSize ?? height / 3
        context.fill(CGRect(x: width / 4 + 2, y: height / 3 + 2, width: markWidth, height: markHeight))
        return try XCTUnwrap(context.makeImage())
    }
}

/// Thread-safe flag for observing whether gated work ran on the gate's queue.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
