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
        [label, secret, draft].forEach(content.addSubview)
        host.contentView = content
        host.makeKeyAndOrderFront(nil)
        host.makeFirstResponder(draft)
        defer { host.close() }

        guard let read = await AppTextReader().readAroundFocus(processIdentifier: ProcessInfo.processInfo.processIdentifier),
              read.title == "Reader test" else { throw XCTSkip("Self-process AX is unavailable in this environment") }
        let text = read.lines.map(\.text).joined(separator: "\n")
        XCTAssertTrue(text.contains("The newest message sits right above the composer"))
        XCTAssertFalse(text.contains("hunter2"))
        XCTAssertFalse(text.contains("My own draft"))
    }

    private func piece(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat) -> AppTextFragment {
        let frame = CGRect(x: x, y: y + 0, width: width, height: 20)
        return AppTextFragment(text: text, frame: frame, visible: frame)
    }
}

private struct NoScreenshot: WindowScreenshotCapturing {
    func captureSnapshot(
        around context: FocusedInputSnapshot, snapshotDimension: Int, capturesEntireWindow: Bool
    ) async throws -> CapturedWindowScreenshot {
        throw WindowScreenshotError.screenRecordingPermissionMissing
    }
}
