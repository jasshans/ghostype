import XCTest
@testable import Ghostype

/// Pins each app's placement behaviour on the single shared placement path.
final class GhostPlacementSurfaceTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private let chrome = "com.google.Chrome"
    private let googleChatApp = "com.google.Chrome.app.mdpkiolbdkhdjpekfbkbmhigcaggjagi"
    private let muse = "com.meta.endo"
    private let vsCode = "com.microsoft.VSCode"

    private func surface(_ bundle: String?, web: Bool) -> GhostPlacementSurface {
        GhostPlacementSurface(bundleIdentifier: bundle, isWebContentField: web)
    }

    private func band(
        _ placement: GhostPlacementSurface,
        caretX: CGFloat,
        element: CGRect?,
        input: CGRect? = nil,
        lineLeft: CGFloat? = nil,
        lineRight: CGFloat? = nil,
        atEnd: Bool = true
    ) -> ClosedRange<CGFloat> {
        GhostWrapBandPolicy.band(
            placement.wrapBandInput(
                GhostWrapBandPolicy.Input(
                    caretRect: CGRect(x: caretX, y: 300, width: 1, height: 16),
                    elementFrame: element,
                    inputFrame: input,
                    lineLeft: lineLeft,
                    screenVisibleFrame: screen,
                    lineRight: lineRight
                ),
                isCaretAtEndOfLine: atEnd
            )
        )
    }

    // MARK: Classification

    func testChromeAndGoogleChatAreBrowserPages() {
        XCTAssertEqual(surface(chrome, web: true).kind, .browserPage)
        XCTAssertEqual(surface("com.google.Chrome.canary", web: true).kind, .browserPage)
        XCTAssertEqual(surface(googleChatApp, web: true).kind, .browserPage)
    }

    func testMuseIsAnAppWebField() {
        XCTAssertEqual(surface(muse, web: true).kind, .appWebField)
    }

    func testCodeEditorAndNativeFields() {
        XCTAssertEqual(surface(vsCode, web: true).kind, .codeEditor)
        XCTAssertEqual(surface("com.apple.TextEdit", web: false).kind, .native)
        XCTAssertEqual(surface(nil, web: false).kind, .native)
    }

    func testFontAndStyleRulesPerApp() {
        XCTAssertTrue(surface(chrome, web: true).remembersStylePerSite)
        XCTAssertFalse(surface(chrome, web: true).mayBundleHostFonts)
        XCTAssertFalse(surface(googleChatApp, web: true).mayBundleHostFonts)
        XCTAssertTrue(surface(muse, web: true).mayBundleHostFonts)
        XCTAssertFalse(surface(muse, web: true).remembersStylePerSite)
    }

    // MARK: Wrapping per app

    /// Chrome omnibox/page field: the ghost stays inside the element's edges.
    func testChromeGhostStaysInsideTheField() {
        let result = band(surface(chrome, web: true), caretX: 400, element: CGRect(x: 200, y: 290, width: 600, height: 30))
        XCTAssertGreaterThanOrEqual(result.lowerBound, 200)
        XCTAssertLessThanOrEqual(result.upperBound, 800)
    }

    /// Google Chat: a narrow composer inside a wider reported element is capped by its line box.
    func testGoogleChatNarrowComposerCapsAtItsLineBox() {
        let result = band(
            surface(googleChatApp, web: true), caretX: 400,
            element: CGRect(x: 200, y: 290, width: 900, height: 30), lineLeft: 210, lineRight: 700
        )
        XCTAssertEqual(result.upperBound, 700, accuracy: 0.001)
    }

    /// Typing near the box's edge must not wrap early: a line box just past the caret is ignored.
    func testGoogleChatDoesNotWrapEarlyNearTypedText() {
        let result = band(
            surface(googleChatApp, web: true), caretX: 400,
            element: CGRect(x: 200, y: 290, width: 900, height: 30), lineLeft: 210, lineRight: 420
        )
        XCTAssertEqual(result.upperBound, 1090, accuracy: 0.001)
    }

    /// Muse: same containment as Google Chat through the same path.
    func testMuseNarrowComposerCapsAtItsLineBox() {
        let result = band(
            surface(muse, web: true), caretX: 300,
            element: CGRect(x: 100, y: 290, width: 1000, height: 40), lineLeft: 110, lineRight: 620
        )
        XCTAssertEqual(result.lowerBound, 110, accuracy: 0.001)
        XCTAssertEqual(result.upperBound, 620, accuracy: 0.001)
    }

    /// A line box only caps the band when the caret sits at the end of its line.
    func testLineBoxIgnoredMidLine() {
        let result = band(
            surface(muse, web: true), caretX: 300,
            element: CGRect(x: 100, y: 290, width: 1000, height: 40), lineLeft: 110, lineRight: 620, atEnd: false
        )
        XCTAssertEqual(result.upperBound, 1090, accuracy: 0.001)
    }

    /// VS Code: the line-wide element is never the band's edge.
    func testCodeEditorIgnoresItsLineWideElement() {
        let result = band(
            surface(vsCode, web: true), caretX: 400,
            element: CGRect(x: 200, y: 290, width: 201, height: 18),
            input: CGRect(x: 100, y: 200, width: 900, height: 600), lineRight: 401
        )
        XCTAssertEqual(result.upperBound, 996, accuracy: 0.001)
    }
}
