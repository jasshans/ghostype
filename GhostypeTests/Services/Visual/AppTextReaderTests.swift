import AppKit
import XCTest
@testable import Ghostype

/// The line assembly on plain values, the choice between app text and a screenshot, and one walk over
/// this process's own window.
@MainActor
final class AppTextReaderTests: XCTestCase {
    private let window = CGRect(x: 0, y: 0, width: 1000, height: 1000)

    func test_joinsPiecesOfOneLineAndKeepsStackedLabelsApart() {
        let lines = AppTextFragment.lines(from: [
            piece("Please read ", x: 0, y: 100, width: 80), piece("the plan", x: 80, y: 100, width: 50),
            piece("today.", x: 134, y: 100, width: 40), piece("Alice", x: 0, y: 130, width: 40)
        ], window: window)
        XCTAssertEqual(lines.map(\.text), ["Please read the plan today.", "Alice"])
        XCTAssertEqual(lines[1].boundingBox, CGRect(x: 0, y: 0.85, width: 0.04, height: 0.02))
    }

    func test_splitsLongTextAndLeavesOutWhatIsScrolledAway() {
        let paragraph = (1...8).map { "Line \($0)" }.joined(separator: "\n")
        let fragment = AppTextFragment(
            text: paragraph, frame: CGRect(x: 0, y: -40, width: 500, height: 80), visible: CGRect(x: 0, y: 0, width: 500, height: 40)
        )
        XCTAssertEqual(AppTextFragment.lines(from: [fragment], window: window).map(\.text), ["Line 5", "Line 6", "Line 7", "Line 8"])
        let long = AppTextFragment.lines(from: [piece(String(repeating: "word ", count: 100), x: 0, y: 0, width: 500)], window: window)
        XCTAssertTrue(long.count > 1 && long.allSatisfy { $0.text.count <= 200 })
        // A one-line file of a megabyte: used to take minutes, and held up every later read.
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertFalse(AppTextFragment.lines(from: [piece(String(repeating: "x", count: 1_000_000), x: 0, y: 0, width: 500)], window: window).isEmpty)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 5)
    }

    func test_generatorUsesAppTextAndFallsBackToAScreenshot() async throws {
        let message = "Could you send me the final numbers for the Lisbon launch before Friday?"
        let read = AppWindowText(title: "Chat", urls: [], lines: (1...4).map {
            .init(text: "\(message) (\($0))", confidence: 1, boundingBox: CGRect(x: 0, y: 0.5, width: 1, height: 0.05))
        }, frame: window)
        let sidebar = AppWindowText(title: "Chat", urls: [], lines: read.lines.map {
            .init(text: $0.text, confidence: 1, boundingBox: CGRect(x: 40, y: 0.5, width: 1, height: 0.05))
        }, frame: window)
        let cases: [(name: String, window: AppWindowText?, isOn: Bool, usesAppText: Bool)] = [
            ("app text", read, true, true), ("switched off", read, false, false),
            ("nothing published", nil, true, false), ("only another column", sidebar, true, false)
        ]
        for testCase in cases {
            let generator = ScreenshotContextGenerator(
                screenshotService: NoScreenshot(), appTextReader: FakeReader(window: testCase.window), readsAppText: { testCase.isOn }
            )
            let excerpt = try? await generator.generateContext(
                for: GhostypeTestFixtures.focusedInputSnapshot(), configuration: .local
            )
            XCTAssertEqual(excerpt?.text.contains("Lisbon launch") ?? false, testCase.usesAppText, testCase.name)
        }
    }

    /// A busy app keeps the last excerpt once instead of swapping to a screenshot and back. Text from
    /// the app also keeps words that only look like recognition errors.
    func test_busyAppKeepsTheLastExcerptOnce() async throws {
        let reader = SequenceReader()
        let generator = ScreenshotContextGenerator(
            screenshotService: NoScreenshot(), appTextReader: reader, readsAppText: { true }
        )
        let field = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Sure, I will look at")
        reader.window = AppWindowText(title: "Chat", urls: [], lines: (1...4).map {
            .init(text: "Can you check the k8s rollout for the Lisbon launch today? (\($0))", confidence: 1,
                  boundingBox: CGRect(x: 0, y: 0.5, width: 1, height: 0.05))
        }, frame: window)
        let first = try await generator.generateContext(for: field, configuration: .local)
        XCTAssertTrue(first.text.contains("k8s"))
        reader.window = nil
        let held = try await generator.generateContext(for: field, configuration: .local)
        XCTAssertEqual(held.text, first.text)
        let third = try? await generator.generateContext(for: field, configuration: .local)
        XCTAssertNil(third, "the second miss takes the screenshot, which this test refuses")
    }

    func test_readsThisProcessesOwnWindow() async throws {
        let host = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.title = "Reader test"
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 500, height: 400))
        let label = NSTextField(labelWithString: "The newest message sits right above the composer")
        label.frame = CGRect(x: 20, y: 120, width: 450, height: 20)
        let secret = NSSecureTextField(frame: CGRect(x: 20, y: 200, width: 300, height: 24))
        secret.stringValue = "hunter2"
        let draft = NSTextView(frame: CGRect(x: 20, y: 20, width: 450, height: 60))
        draft.string = "My own draft"
        let covered = NSTextField(labelWithString: "Inbox row behind the floating composer")
        covered.frame = CGRect(x: 40, y: 40, width: 300, height: 20)
        [covered, label, secret, draft].forEach(content.addSubview)
        host.contentView = content
        host.makeKeyAndOrderFront(nil)
        host.makeFirstResponder(draft)
        defer { host.close() }

        let pid = ProcessInfo.processInfo.processIdentifier
        let offMain = await AppTextReader().readAroundFocus(processIdentifier: pid)
        XCTAssertNil(offMain, "AppKit views may not be read off the main thread")
        guard let read = AppTextReader.walk(pid, aroundFocus: true),
              read.title == "Reader test" else { throw XCTSkip("Self-process AX is unavailable in this environment") }
        let text = read.lines.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains("The newest message sits right above the composer"))
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("My own draft"))
        XCTAssertFalse(text.contains("behind the floating composer"))
    }

    private func piece(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat) -> AppTextFragment {
        let frame = CGRect(x: x, y: y + 0, width: width, height: 20)
        return AppTextFragment(text: text, frame: frame, visible: frame)
    }
}

private final class SequenceReader: AppTextReading, @unchecked Sendable {
    var window: AppWindowText?
    func readAroundFocus(processIdentifier: pid_t) async -> AppWindowText? { window }
    func readWindow(processIdentifier: pid_t) async -> AppWindowText? { window }
}

private struct NoScreenshot: WindowScreenshotCapturing {
    func captureSnapshot(
        around context: FocusedInputSnapshot, snapshotDimension: Int, capturesEntireWindow: Bool
    ) async throws -> CapturedWindowScreenshot {
        throw WindowScreenshotError.screenRecordingPermissionMissing
    }
}
