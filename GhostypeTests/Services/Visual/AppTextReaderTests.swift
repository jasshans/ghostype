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

    /// A web chat publishes its messages but not the words inside a picture someone sent.
    func test_readsTheTextInPicturesNearTheField() async throws {
        var chat = AppWindowText(title: "Chat", urls: [], lines: (1...4).map {
            .init(text: "Message number \($0) about the presents we still have to buy for the family", confidence: 1,
                  boundingBox: CGRect(x: 0, y: 0.9 - Double($0) * 0.2, width: 1, height: 0.05))
        }, frame: window)
        // Between the second and the third message; the other one is in a side column.
        chat.pictures = [CGRect(x: 0.1, y: 0.35, width: 0.4, height: 0.12), CGRect(x: 40, y: 0.35, width: 0.4, height: 0.12)]
        let screen = PictureScreen()
        let ocr = PictureText()
        let generator = ScreenshotContextGenerator(
            screenshotService: NoScreenshot(), appTextReader: FakeReader(window: chat),
            pictureReader: PictureTextReader(extractor: ocr) { _, _ in screen.image() }, readsAppText: { true }
        )
        let field = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "")
        let first = try await generator.generateContext(for: field, configuration: .local)
        let lines = first.text.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines[1].hasPrefix("Message number 2"))
        XCTAssertEqual(lines[2], "Foldable charger for three devices")

        // Typing changes other pixels; the picture is not read again.
        screen.draft = 0.5
        let second = try await generator.generateContext(for: field, configuration: .local)
        XCTAssertEqual(second.text, first.text)
        XCTAssertEqual(ocr.reads, 1)
    }

    /// A busy app keeps the last excerpt once instead of swapping to a screenshot and back. Text from
    /// the app also keeps words that only look like recognition errors.
    func test_repairsTheSeparatorsOfAmountsInPictures() async throws {
        let cases = ["$136.275.50": "$136,275.50", "205,000. 12": "205,000.12", "136.275,50 lei": "136.275,50 lei",
                     "1,043,518.62": "1,043,518.62", "192.168.100.20": "192.168.100.20", "Total 1,000. 25 items": "Total 1,000.25 items",
                     "1,000, 25 of them": "1,000, 25 of them"]
        for (read, expected) in cases {
            let reader = PictureTextReader(extractor: PriceText(text: read)) { _, _ in PictureScreen().image() }
            let window = AppWindowText(title: "", urls: [], lines: [], frame: .zero)
            let lines = try await reader.lines(of: [CGRect(x: 0, y: 0, width: 1, height: 1)], in: window, processIdentifier: 1)
            XCTAssertEqual(lines.first?.map(\.text), [expected])
        }
    }

    /// Tiles in a row: the reader gives all numbers first, then all labels.
    func test_joinsANumberInAPictureToTheLabelUnderIt() async throws {
        func line(_ text: String, _ x: Double, _ y: Double, _ height: Double) -> OCRTextHygiene.OCRLine {
            .init(text: text, confidence: 1, boundingBox: CGRect(x: x, y: y, width: 0.1, height: height))
        }
        let tiles = [line("Where I am now", 0.1, 0.6, 0.03), line("~80", 0.1, 0.5, 0.05), line("~10 min", 0.4, 0.5, 0.05), line("97%", 0.7, 0.5, 0.05),
                     line("conversations a day", 0.1, 0.46, 0.03), line("of my time a day", 0.4, 0.46, 0.03),
                     line("of replies sent as written", 0.7, 0.46, 0.03), line("Next: one click", 0.1, 0.1, 0.03)]
        let reader = PictureTextReader(extractor: TileText(lines: tiles)) { _, _ in PictureScreen().image() }
        let window = AppWindowText(title: "", urls: [], lines: [], frame: .zero)
        let lines = try await reader.lines(of: [CGRect(x: 0, y: 0, width: 1, height: 1)], in: window, processIdentifier: 1)
        XCTAssertEqual(lines.first?.map(\.text), [
            "Where I am now", "conversations a day: ~80", "of my time a day: ~10 min", "of replies sent as written: 97%", "Next: one click"
        ])
    }

    /// A table: every amount goes to the name on its row, also when it is read column by column.
    func test_joinsTheAmountsOfATableRowToItsName() async throws {
        func line(_ text: String, _ x: Double, _ y: Double) -> OCRTextHygiene.OCRLine {
            .init(text: text, confidence: 1, boundingBox: CGRect(x: x, y: y, width: 0.15, height: 0.03))
        }
        let table = [line("Income Tax", 0.1, 0.6), line("Pension", 0.1, 0.5), line("-40.00", 0.4, 0.6), line("-25.00", 0.4, 0.5),
                     line("480.00", 0.7, 0.6), line("300.00", 0.7, 0.5), line("Two columns of text", 0.1, 0.2), line("are not a table", 0.6, 0.2)]
        let reader = PictureTextReader(extractor: TileText(lines: table)) { _, _ in PictureScreen().image() }
        let window = AppWindowText(title: "", urls: [], lines: [], frame: .zero)
        let lines = try await reader.lines(of: [CGRect(x: 0, y: 0, width: 1, height: 1)], in: window, processIdentifier: 1)
        XCTAssertEqual(lines.first?.map(\.text), [
            "Income Tax: -40.00 480.00", "Pension: -25.00 300.00", "Two columns of text", "are not a table"
        ])
    }

    /// Vision reads small raised cents as further digits of the price.
    func test_readsRaisedCentsAsCents() async throws {
        for (raised, expected) in [(true, "$149.99"), (false, "$14999")] {
            let canvas = CGContext(
                data: nil, width: 600, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            canvas.setFillColor(CGColor(gray: 1, alpha: 1))
            canvas.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
            var ink = CGRect.null
            func draw(_ text: String, size: CGFloat, at point: CGPoint) {
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.boldSystemFont(ofSize: size)]))
                canvas.textPosition = point
                ink = ink.union(CTLineGetImageBounds(line, canvas))
                canvas.textPosition = point
                CTLineDraw(line, canvas)
            }
            draw("149", size: 100, at: CGPoint(x: 120, y: 100))
            draw("$", size: raised ? 50 : 100, at: CGPoint(x: raised ? 85 : 55, y: raised ? 135 : 100))
            draw("99", size: raised ? 50 : 100, at: CGPoint(x: ink.maxX + 4, y: raised ? 135 : 100))
            let image = canvas.makeImage()!
            let box = CGRect(x: ink.minX / 600, y: ink.minY / 300, width: ink.width / 600, height: ink.height / 300)
            let reader = PictureTextReader(extractor: PriceText(box: box)) { _, _ in image }
            let window = AppWindowText(title: "", urls: [], lines: [], frame: .zero)
            let lines = try await reader.lines(of: [CGRect(x: 0, y: 0, width: 1, height: 1)], in: window, processIdentifier: 1)
            XCTAssertEqual(lines.first?.map(\.text), [expected])
        }
    }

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
        let photo = NSImageView(frame: CGRect(x: 20, y: 240, width: 200, height: 120))
        photo.image = NSImage(size: photo.frame.size)
        let avatar = NSImageView(frame: CGRect(x: 300, y: 300, width: 40, height: 40))
        avatar.image = NSImage(size: avatar.frame.size)
        // Chrome reports text scrolled out of view like this: a line of one point at the window's edge.
        let hidden = NSView(frame: CGRect(x: 20, y: 398, width: 450, height: 1))
        hidden.setAccessibilityElement(true)
        hidden.setAccessibilityRole(.staticText)
        hidden.setAccessibilityValue("A comment far down the page")
        [photo, avatar, covered, label, secret, hidden, draft].forEach(content.addSubview)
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
        XCTAssertFalse(text.contains("far down the page"))
        let page = AppTextReader.walk(pid, aroundFocus: false)?.lines.map(\.text) ?? []
        XCTAssertTrue(page.contains("The newest message sits right above the composer"))
        XCTAssertFalse(page.contains("A comment far down the page"))
        XCTAssertFalse(page.contains("hunter2"))
        XCTAssertEqual(read.pictures.count, 1, "the photo, not the avatar")
        XCTAssertEqual(read.pictures.first.map { $0.width * read.frame.width } ?? 0, 200, accuracy: 4)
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

private final class PictureScreen {
    /// Gray level of the composer at the bottom, which changes while typing.
    var draft: CGFloat = 1

    func image() -> CGImage {
        let canvas = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        canvas.setFillColor(gray: draft, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 200, height: 20))
        return canvas.makeImage()!
    }
}

private final class PictureText: ScreenTextExtracting {
    var reads = 0
    func extractText(from image: CGImage) async throws -> ExtractedScreenText {
        reads += 1
        let text = "Foldable charger for three devices"
        return ExtractedScreenText(text: text, lineCount: 1, lines: [
            .init(text: text, confidence: 0.9, boundingBox: CGRect(x: 0.2, y: 0.4, width: 0.6, height: 0.2))
        ])
    }
}

private struct NoScreenshot: WindowScreenshotCapturing {
    func captureSnapshot(
        around context: FocusedInputSnapshot, snapshotDimension: Int, capturesEntireWindow: Bool
    ) async throws -> CapturedWindowScreenshot {
        throw WindowScreenshotError.screenRecordingPermissionMissing
    }
}

@MainActor
private struct PriceText: ScreenTextExtracting {
    var text = "$14999"
    var box = CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.1)
    func extractText(from image: CGImage) async throws -> ExtractedScreenText {
        ExtractedScreenText(text: text, lineCount: 1, lines: [.init(text: text, confidence: 1, boundingBox: box)])
    }
}

@MainActor
private struct TileText: ScreenTextExtracting {
    let lines: [OCRTextHygiene.OCRLine]
    func extractText(from image: CGImage) async throws -> ExtractedScreenText {
        ExtractedScreenText(text: lines.map(\.text).joined(separator: "\n"), lineCount: lines.count, lines: lines)
    }
}
