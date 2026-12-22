import AppKit
import CoreText
import XCTest
@testable import Ghostype

final class GhostTextLayoutTests: XCTestCase {
    private let menlo = NSFont(name: "Menlo-Regular", size: 14)!

    private func input(
        text: String,
        consumed: Int = 0,
        anchor: CGPoint = CGPoint(x: 100, y: 200),
        pitch: CGFloat? = 16,
        band: ClosedRange<CGFloat>? = 100...400,
        allowsMultipleRows: Bool = true,
        keycapWidth: CGFloat = 0
    ) -> GhostTextLayout.Input {
        GhostTextLayout.Input(
            fullText: text,
            consumedUTF16: consumed,
            font: menlo,
            anchorTopLeft: anchor,
            boxHeight: 16,
            baselineOffsetFromTop: 13,
            linePitch: pitch,
            wrapBand: band,
            allowsMultipleRows: allowsMultipleRows,
            keycapWidth: keycapWidth
        )
    }

    private func width(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: menlo]).width
    }

    func testJapaneseFillsTheRowInsteadOfJumpingToTheNext() throws {
        let layout = try XCTUnwrap(GhostTextLayout.make(input(
            text: String(repeating: "明日の会議は三時からです", count: 3), anchor: CGPoint(x: 250, y: 200)
        )))
        XCTAssertEqual(layout.rows.first?.penX, 250, "The first row starts at the caret")
        XCTAssertGreaterThan(layout.rows.first?.text.count ?? 0, 5)
    }

    func testSingleRowStartsAtTheCaretWithNoGap() throws {
        let layout = try XCTUnwrap(GhostTextLayout.make(input(text: " world")))
        XCTAssertEqual(layout.rows.count, 1)
        let row = layout.rows[0]
        XCTAssertEqual(row.text, " world")
        XCTAssertEqual(row.penX, 100)
        XCTAssertEqual(row.baselineY, 200 - 13)
        XCTAssertEqual(row.width, width(" world"), accuracy: 0.01)
        XCTAssertNil(layout.keycapFrame)
    }

    func testConsumedPrefixKeepsRemainingGlyphsOnTheSamePixels() throws {
        let full = try XCTUnwrap(GhostTextLayout.make(input(text: " world and more")))
        let advanced = try XCTUnwrap(GhostTextLayout.make(input(text: " world and more", consumed: 6)))
        XCTAssertEqual(advanced.rows[0].text, " and more")
        // The remaining text's pen is exactly where CoreText places index 6 in the full line.
        let expectedPen = full.rows[0].penX + width(" world")
        XCTAssertEqual(advanced.rows[0].penX, expectedPen, accuracy: 0.01)
        XCTAssertEqual(advanced.rows[0].baselineY, full.rows[0].baselineY)
    }

    func testWrapsOntoTheBandLeftEdgeOneLinePitchDown() throws {
        let text = " alpha bravo charlie delta echo foxtrot golf hotel"
        let layout = try XCTUnwrap(GhostTextLayout.make(input(text: text, anchor: CGPoint(x: 300, y: 200), band: 100...400)))
        XCTAssertGreaterThanOrEqual(layout.rows.count, 2)
        XCTAssertEqual(layout.rows[0].penX, 300)
        XCTAssertEqual(layout.rows[1].penX, 100)
        XCTAssertEqual(layout.rows[1].baselineY, layout.rows[0].baselineY - 16)
        XCTAssertEqual(layout.remainingText, text)
        XCTAssertFalse(layout.rows[1].text.hasPrefix(" "), "Wrapped rows start at a word, not a hanging space")
    }

    func testWithoutLinePitchTheHeadThatFitsIsShown() throws {
        // No second row can be placed, so the single row shows as many whole words as fit before the
        // band's right edge (110pt of Menlo 14: " alpha bravo" is 12 glyphs at 8.43pt = 101pt).
        let text = " alpha bravo charlie delta echo foxtrot golf hotel"
        let layout = try XCTUnwrap(GhostTextLayout.make(input(text: text, anchor: CGPoint(x: 290, y: 200), pitch: nil)))
        XCTAssertEqual(layout.rows.count, 1)
        XCTAssertEqual(layout.rows[0].text, " alpha bravo")
        XCTAssertTrue(layout.isTruncated)
        XCTAssertLessThanOrEqual(layout.rows[0].penX + layout.rows[0].width, 400)
    }

    func testTextBelowTheCaretKeepsTheGhostToOneRow() throws {
        // The host's own lines follow the caret's: a second row would paint over them, so only the
        // head that fits the caret row is shown and the rest is revealed as it is accepted.
        let text = " alpha bravo charlie delta echo foxtrot golf hotel"
        let layout = try XCTUnwrap(GhostTextLayout.make(input(text: text, anchor: CGPoint(x: 300, y: 200), allowsMultipleRows: false)))
        XCTAssertEqual(layout.rows.count, 1)
        XCTAssertTrue(layout.isTruncated)
    }

    func testNothingFittingOnTheOnlyRowDeclines() {
        XCTAssertNil(GhostTextLayout.make(input(text: " extraordinary", anchor: CGPoint(x: 380, y: 200), pitch: nil)))
    }

    func testTruncatedHeadDropsTheKeycapWhenThePillIsWhatCutsItShort() throws {
        // " alpha bravo" fits in 110pt only without the 30pt pill; the longer head wins over the hint.
        let text = " alpha bravo charlie delta echo foxtrot golf hotel"
        let layout = try XCTUnwrap(
            GhostTextLayout.make(input(text: text, anchor: CGPoint(x: 290, y: 200), pitch: nil, keycapWidth: 30))
        )
        XCTAssertEqual(layout.rows[0].text, " alpha bravo")
        XCTAssertNil(layout.keycapFrame)
    }

    func testFirstWordTooWideForFirstRowWrapsLikeTheHost() throws {
        // The host keeps the boundary space on the caret's line and wraps the word, so the ghost does too.
        let layout = try XCTUnwrap(GhostTextLayout.make(input(text: " extraordinary", anchor: CGPoint(x: 380, y: 200), band: 100...400)))
        XCTAssertEqual(layout.rows.count, 2)
        XCTAssertEqual(layout.rows[0].text, " ")
        XCTAssertEqual(layout.rows[0].penX, 380)
        XCTAssertEqual(layout.rows[1].text, "extraordinary")
        XCTAssertEqual(layout.rows[1].penX, 100)
        XCTAssertEqual(layout.rows[1].baselineY, 200 - 13 - 16)
    }

    func testKeycapSitsAfterTheLastRow() throws {
        let layout = try XCTUnwrap(GhostTextLayout.make(input(text: " world", keycapWidth: 30)))
        let keycap = try XCTUnwrap(layout.keycapFrame)
        let row = layout.rows[0]
        XCTAssertEqual(keycap.minX, row.penX + row.width + GhostTextLayout.keycapGap, accuracy: 0.01)
        XCTAssertEqual(keycap.width, 30)
        XCTAssertEqual(keycap.midY, 200 - 8, accuracy: 0.01)
        XCTAssertTrue(layout.contentBounds.contains(keycap))
    }

    func testFullyConsumedTextHasNoLayout() {
        XCTAssertNil(GhostTextLayout.make(input(text: " world", consumed: 6)))
    }

    func testHardNewlineInSingleRowModeShowsTheFirstLineOnly() throws {
        let layout = try XCTUnwrap(GhostTextLayout.make(input(text: " one\ntwo", pitch: nil)))
        XCTAssertEqual(layout.rows.count, 1)
        XCTAssertEqual(layout.rows[0].text, " one")
        XCTAssertTrue(layout.isTruncated)
    }

    func testHardNewlineAtTheCaretInSingleRowModeDeclines() {
        XCTAssertNil(GhostTextLayout.make(input(text: "\ntwo", pitch: nil)))
    }

    // MARK: - Wrapping at the caret

    func testACaretRowNothingFitsOnKeepsItsPlace() throws {
        // The caret sits 5pt from the band's right edge and the text has no leading space to hang
        // there, so it starts on the next line exactly where the host would wrap it; row 0 stays at
        // the caret (empty) so row indices stay one per visual line.
        let layout = try XCTUnwrap(GhostTextLayout.make(
            input(text: "alpha bravo", anchor: CGPoint(x: 395, y: 200), pitch: 20)
        ))
        XCTAssertEqual(layout.rows.count, 2)
        XCTAssertEqual(layout.rows[0].text, "")
        XCTAssertEqual(layout.rows[0].penX, 395)
        XCTAssertEqual(layout.rows[0].baselineY, 187)
        XCTAssertEqual(layout.rows[1].text, "alpha bravo")
        XCTAssertEqual(layout.rows[1].baselineY, 167)
        XCTAssertEqual(layout.remainingText, "alpha bravo")
    }

    func testRightToLeftRowEndsAtTheCaret() throws {
        var rtl = input(text: "שלום עולם")
        rtl = GhostTextLayout.Input(
            fullText: rtl.fullText, consumedUTF16: 0, font: menlo, anchorTopLeft: CGPoint(x: 300, y: 200),
            boxHeight: 16, baselineOffsetFromTop: 13, linePitch: nil, wrapBand: nil, isRightToLeft: true
        )
        let layout = try XCTUnwrap(GhostTextLayout.make(rtl))
        XCTAssertEqual(layout.rows.count, 1)
        XCTAssertEqual(layout.rows[0].penX + layout.rows[0].width, 300, accuracy: 0.01)
    }

    /// The accepted or typed word is in the host now: the rest keeps its place left of it instead of
    /// sliding back to the old caret, over that word.
    func testRightToLeftRowKeepsItsPlaceWhenTheTextBeforeItIsConsumed() throws {
        let word = "שלום"
        func row(consumed: Int) throws -> GhostTextLayout.Row {
            let layout = try XCTUnwrap(GhostTextLayout.make(GhostTextLayout.Input(
                fullText: word + " עולם", consumedUTF16: consumed, font: menlo,
                anchorTopLeft: CGPoint(x: 300, y: 200), boxHeight: 16, baselineOffsetFromTop: 13,
                wrapBand: 100...400, isRightToLeft: true
            )))
            return try XCTUnwrap(layout.rows.first)
        }
        let before = try row(consumed: 0)
        let after = try row(consumed: word.utf16.count)
        XCTAssertEqual(after.text, " עולם")
        XCTAssertEqual(after.penX, before.penX, accuracy: 0.01)
        XCTAssertEqual(before.leadingX(isRightToLeft: true), 300, accuracy: 0.01)
        XCTAssertEqual(after.leadingX(isRightToLeft: true), 300 - width(word), accuracy: 0.01)
        XCTAssertEqual(after.leadingX(isRightToLeft: false), after.penX)
    }

    /// VS Code's Search field: 199pt wide, the text fits after the caret but the Tab pill does not, and
    /// a single-line field cannot wrap. The ghost is shown without its hint rather than declined.
    func testNarrowSingleRowFieldDropsTheKeycapInsteadOfDeclining() {
        let font = NSFont.systemFont(ofSize: 13)
        let layout = GhostTextLayout.make(
            GhostTextLayout.Input(
                fullText: " jumps",
                consumedUTF16: 0,
                font: font,
                anchorTopLeft: CGPoint(x: 198, y: 856),
                boxHeight: 15,
                baselineOffsetFromTop: 12,
                linePitch: nil,
                wrapBand: 73...264,
                isRightToLeft: false,
                allowsMultipleRows: true,
                keycapWidth: 30
            )
        )
        XCTAssertNotNil(layout)
        XCTAssertNil(layout?.keycapFrame)
        XCTAssertEqual(layout?.rows.count, 1)
        XCTAssertEqual(layout?.remainingText, " jumps")
    }
    private func boundedInput(_ text: String, bounds: CGRect, keycapWidth: CGFloat = 0, rtl: Bool = false) -> GhostTextLayout.Input {
        GhostTextLayout.Input(
            fullText: text, consumedUTF16: 0, font: menlo, anchorTopLeft: CGPoint(x: 300, y: 200),
            boxHeight: 16, baselineOffsetFromTop: 13, linePitch: 16, wrapBand: 100...400,
            isRightToLeft: rtl, keycapWidth: keycapWidth, visibleContentRect: bounds
        )
    }

    func testBottomEdgeShowsFittingHeadWithoutPaintingNextRowOutsideField() throws {
        let bounds = CGRect(x: 100, y: 184, width: 300, height: 16)
        let layout = try XCTUnwrap(GhostTextLayout.make(boundedInput(" alpha bravo charlie delta echo", bounds: bounds)))
        XCTAssertEqual(layout.rows.count, 1)
        XCTAssertEqual(layout.rows[0].text, " alpha ")
        XCTAssertLessThanOrEqual(layout.rows[0].penX + layout.rows[0].width, bounds.maxX)
        XCTAssertGreaterThanOrEqual(layout.rows[0].baselineY + 13 - 16, bounds.minY)
        XCTAssertTrue(layout.isTruncated)
        XCTAssertEqual(layout.visibleContentRect, bounds)
    }

    /// CoreText ends a wrapped row after the space that broke it and lets that space hang past the
    /// band; only ink has to fit the field. Counting the space dropped every such multi-row ghost.
    func testAHangingSpaceAtAWrappedRowsEndDoesNotDropTheGhost() throws {
        let edge = 300 + width(" alpha bravo") + 4
        let bounds = CGRect(x: 100, y: 168, width: edge - 100, height: 32)
        let layout = try XCTUnwrap(GhostTextLayout.make(GhostTextLayout.Input(
            fullText: " alpha bravo charlie delta", consumedUTF16: 0, font: menlo, anchorTopLeft: CGPoint(x: 300, y: 200),
            boxHeight: 16, baselineOffsetFromTop: 13, linePitch: 16, wrapBand: 100...edge,
            isRightToLeft: false, keycapWidth: 0, visibleContentRect: bounds
        )))
        XCTAssertEqual(layout.rows.count, 2)
        XCTAssertEqual(layout.rows[0].text.trimmingCharacters(in: .whitespaces), "alpha bravo")
        XCTAssertEqual(layout.rows[1].text, "charlie delta")
    }

    func testNoRoomForAWholeWordDeclinesInsteadOfUsingAnotherLineOutsideField() {
        let bounds = CGRect(x: 100, y: 184, width: 300, height: 16)
        XCTAssertNil(GhostTextLayout.make(boundedInput(" extraordinary", bounds: bounds)))
    }

    func testKeycapOutsideRightEdgeIsDroppedWithoutRemovingFittingText() throws {
        let bounds = CGRect(x: 100, y: 184, width: 300, height: 16)
        let layout = try XCTUnwrap(GhostTextLayout.make(boundedInput(" alpha br", bounds: bounds, keycapWidth: 40)))
        XCTAssertNil(layout.keycapFrame)
        XCTAssertEqual(layout.remainingText, " alpha br")
    }

    func testRightToLeftTextIsTruncatedAtTheFieldsLeftEdge() throws {
        let bounds = CGRect(x: 100, y: 184, width: 300, height: 16)
        let layout = try XCTUnwrap(GhostTextLayout.make(boundedInput(
            "שלום עולם שלום עולם שלום עולם שלום עולם שלום עולם", bounds: bounds, rtl: true
        )))
        XCTAssertTrue(layout.isTruncated)
        XCTAssertGreaterThanOrEqual(layout.rows[0].penX, 100)
        XCTAssertLessThanOrEqual(layout.rows[0].penX + layout.rows[0].width, 300.01)
    }

}
