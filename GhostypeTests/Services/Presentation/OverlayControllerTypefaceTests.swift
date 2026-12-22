import AppKit
import XCTest
@testable import Ghostype

/// The overlay's last word on a pixel-matched face: it must agree with the width the host itself
/// rendered, when one was measured.
@MainActor
final class OverlayControllerTypefaceTests: XCTestCase {
    private func resolution(_ font: NSFont, _ provenance: GhostFontResolver.Provenance) -> GhostFontResolver.Resolution {
        GhostFontResolver.Resolution(font: font, provenance: provenance, widthAgreement: 1)
    }

    private func record(_ fontName: String, _ size: CGFloat) -> HostBaselineCalibrator.TypefaceMatchRecord {
        HostBaselineCalibrator.TypefaceMatchRecord(fontName: fontName, pointSize: size, score: 0.9, textLength: 20, attempts: 1)
    }

    /// Measured 2026-09-11 in a ProseMirror-style page at 110%: a paragraph's box read 24 for a 23.1pt
    /// line where two lines had measured 23.5, and every first wrap after the first sat a point low.
    /// A remembered pitch within the box's rounding wins; one further off belongs to another
    /// line-height and does not; with none remembered the box stands.
    /// Typing grows the text sample and the line box's width; neither moves the line, so neither
    /// may stop streamed words from extending the ghost in place. A moved or re-pitched line does.
    func testTypingDoesNotChangeTheLineLayoutAStreamedExtensionKeeps() {
        let before = HostTextMetrics(sampleText: "I'll send yo", sampleWidth: 80,
                                     lineRect: CGRect(x: 100, y: 200, width: 80, height: 18), linePitch: 22)
        let typed = HostTextMetrics(sampleText: "I'll send you", sampleWidth: 87,
                                    lineRect: CGRect(x: 100, y: 200, width: 87, height: 18), linePitch: 22)
        let wrapped = HostTextMetrics(sampleText: "the", sampleWidth: 20,
                                      lineRect: CGRect(x: 100, y: 178, width: 20, height: 18), linePitch: 22)
        XCTAssertTrue(OverlayController.keepsLineLayout(before, typed))
        XCTAssertFalse(OverlayController.keepsLineLayout(before, wrapped))
        XCTAssertTrue(OverlayController.keepsLineLayout(nil, nil))
    }

    /// Streamed words that only extend the visible ghost append in place when the fresh caret is
    /// within jitter of where the ghost sits; another line, a jump, or different text re-anchors.
    func testStreamedGrowthExtendsTheVisibleGhostOnlyWithinCaretJitter() {
        let predicted = CGRect(x: 200, y: 100, width: 2, height: 18)
        func extends(_ text: String, _ dx: CGFloat, _ dy: CGFloat) -> Bool {
            OverlayController.extendsVisibleGhost(visibleText: "the report", newText: text,
                                                  predictedCaret: predicted, freshCaret: predicted.offsetBy(dx: dx, dy: dy))
        }
        XCTAssertTrue(extends("the report tomorrow", 1, 0))
        XCTAssertTrue(extends("the report", -1, 1))
        XCTAssertFalse(extends("the report tomorrow", 3, 0), "Three points can cover a typed character; re-anchor")
        XCTAssertFalse(extends("the report tomorrow", 8, 0), "A stale anchor must not retain text over the screenshot prefix")
        XCTAssertFalse(extends("the reports", 40, 0))
        XCTAssertFalse(extends("the report tomorrow", 0, 18))
        XCTAssertFalse(extends("a different idea", 0, 0))
    }

    func testAParagraphsBoxGivesWayToARememberedPitchWithinItsRounding() {
        XCTAssertEqual(OverlayController.pitch(fromParagraphBox: 24, remembered: 23.5), 23.5)
        XCTAssertEqual(OverlayController.pitch(fromParagraphBox: 33, remembered: 23.5), 33)
        XCTAssertEqual(OverlayController.pitch(fromParagraphBox: 24, remembered: nil), 24)
    }

    /// A system-font Chrome field (2026-09-11): the reported 15.0, then three presentations of the
    /// system face scaled to a dozen-character sample (15.06), then the pixel match's 15.0. A scaled
    /// size within a percent of the host's zoom step is that step; a stand-in further off keeps the
    /// size its sample gives.
    func testAScaledSystemFaceTakesTheHostsZoomStep() throws {
        let text = "I was thinking that"
        var nearLadder = TypefaceEvidence()
        nearLadder.record(.init(text: text, width: GhostFontResolver.width(of: text, font: NSFont.systemFont(ofSize: 15.0621))), resolverFamily: nil)
        XCTAssertEqual(OverlayController.scaledSystemFace(size: 15, evidence: nearLadder).font.pointSize, 15.0621, accuracy: 0.01)
        let snapped = OverlayController.scaledSystemFace(size: 15, evidence: nearLadder, reportedSize: 15, zoomKind: .chromeBrowser)
        XCTAssertEqual(snapped.font.pointSize, 15.0, accuracy: 0.001)
        XCTAssertEqual(snapped.provenance, .hostSizeScaledSystem)

        var offLadder = TypefaceEvidence()
        offLadder.record(.init(text: text, width: GhostFontResolver.width(of: text, font: NSFont.systemFont(ofSize: 15.45))), resolverFamily: nil)
        let standIn = OverlayController.scaledSystemFace(size: 15, evidence: offLadder, reportedSize: 15, zoomKind: .chromeBrowser)
        XCTAssertEqual(standIn.font.pointSize, 15.45, accuracy: 0.01, "a stand-in three percent off the ladder keeps its sample's size")
    }

    /// Gemini names Google Sans, which this Mac lacks: the stand-in is chosen at the host's own size
    /// and must still take the user's Ghost Text Size. The resolver's own font already did.
    func testAReplacementFaceTakesTheUsersSizeMultiplierOnce() {
        let resolved = GhostFontResolver.resolve(GhostFontResolver.Input(
            style: ResolvedFieldStyle(fontName: "NoSuchFace-Regular", fontPointSize: 15, colorHex: nil),
            hostMetrics: nil, caretBoxHeight: 18, renderer: .webEngine, sizeMultiplier: 0.8
        ))
        XCTAssertEqual(resolved.font.pointSize, 12, accuracy: 0.01)

        let standIn = OverlayController.scaledSystemFace(size: 15, evidence: TypefaceEvidence())
        let scaled = OverlayController.applyingSizeMultiplier(0.8, to: standIn, replacing: resolved)
        XCTAssertEqual(scaled.font.pointSize, 12, accuracy: 0.01)
        XCTAssertEqual(scaled.provenance, standIn.provenance)

        let kept = OverlayController.applyingSizeMultiplier(0.8, to: resolved, replacing: resolved)
        XCTAssertEqual(kept.font.pointSize, 12, accuracy: 0.01, "the resolver's own font is not scaled twice")
        XCTAssertEqual(OverlayController.applyingSizeMultiplier(1, to: standIn, replacing: resolved).font.pointSize, 15, accuracy: 0.01)
    }

    func testAMatchWhoseAdvanceDisagreesWithTheHostsSampleIsRefused() {
        // Claude's composer: the caret travelled the width of Georgia 15.4 over this text; the
        // system face at 16.15 scored well on the shapes but is five percent wider than that.
        let text = "the user writes, and then"
        let sample = TypefaceEvidence.Sample(text: text, width: GhostFontResolver.width(of: text, font: NSFont(name: "Georgia", size: 15.4)!))
        let standIn = resolution(NSFont.systemFont(ofSize: 15.4), .hostSizeScaledSystem)

        let wrongSize = OverlayController.applyingMatchedTypeface(
            standIn, match: record("Georgia", 16.15), hostNamesFace: false, widthSample: sample, sizeMultiplier: 1
        )
        XCTAssertEqual(wrongSize.provenance, .hostSizeScaledSystem, "a face five percent off the measured advance is refused")

        let rightSize = OverlayController.applyingMatchedTypeface(
            standIn, match: record("Georgia", 15.4), hostNamesFace: false, widthSample: sample, sizeMultiplier: 1
        )
        XCTAssertEqual(rightSize.provenance, .pixelMatched)
        XCTAssertEqual(rightSize.font.familyName, "Georgia")
        XCTAssertEqual(rightSize.font.pointSize, 15.4, accuracy: 0.05)
    }

    func testTheSampleSetsAMatchedFacesSizeWithinTheTolerance() {
        // Obsidian: the pixels named the system face at 16, the caret's own travel over this text
        // ran 1.5% short of CoreText's advance at 16. The face stands; its size follows the host.
        let text = "the ghost text is placed when a"
        let hostWidth = GhostFontResolver.width(of: text, font: NSFont.systemFont(ofSize: 16)) * 0.985
        let sample = TypefaceEvidence.Sample(text: text, width: hostWidth)
        let standIn = resolution(NSFont.systemFont(ofSize: 16.2), .caretDerivedCalibrated)
        let matched = OverlayController.applyingMatchedTypeface(
            standIn, match: record(".AppleSystemUIFont", 16), hostNamesFace: false, widthSample: sample, sizeMultiplier: 1
        )
        XCTAssertEqual(matched.provenance, .pixelMatched)
        XCTAssertEqual(GhostFontResolver.width(of: text, font: matched.font), hostWidth, accuracy: hostWidth * 0.004)
        XCTAssertLessThan(matched.font.pointSize, 16)
        XCTAssertGreaterThan(matched.font.pointSize, 15.6)
    }

    func testWithoutASampleTheMatchStandsOnItsShapes() {
        let standIn = resolution(NSFont.systemFont(ofSize: 15.4), .hostSizeSystem)
        let matched = OverlayController.applyingMatchedTypeface(
            standIn, match: record("Georgia", 16.15), hostNamesFace: false, widthSample: nil, sizeMultiplier: 1
        )
        XCTAssertEqual(matched.provenance, .pixelMatched)
    }

    func testTheUsersSizeMultiplierScalesTheMatchedFaceAfterTheCheck() {
        let text = "the user writes, and then"
        let sample = TypefaceEvidence.Sample(text: text, width: GhostFontResolver.width(of: text, font: NSFont(name: "Georgia", size: 15.4)!))
        let standIn = resolution(NSFont.systemFont(ofSize: 15.4), .hostSizeScaledSystem)
        let matched = OverlayController.applyingMatchedTypeface(
            standIn, match: record("Georgia", 15.4), hostNamesFace: false, widthSample: sample, sizeMultiplier: 1.5
        )
        XCTAssertEqual(matched.provenance, .pixelMatched, "the multiplier is the user's request, not a disagreement with the host")
        XCTAssertEqual(matched.font.pointSize, 15.4 * 1.5, accuracy: 0.001)
    }

    /// Claude's composer reports 14px and paints at Electron's zoom level 0.5 (its config.json:
    /// `windowControlsZoomFactor` 1.0954451150103321); Obsidian's 16px system text matched at 16.10.
    func testAMatchedSizeTakesTheHostsZoomStep() {
        let standIn = resolution(NSFont.systemFont(ofSize: 14), .hostSizeScaledSystem)
        let claude = OverlayController.applyingMatchedTypeface(
            standIn, match: record("Georgia", 15.4), hostNamesFace: false, sizeMultiplier: 1, reportedSize: 14, zoomKind: .electron
        )
        XCTAssertEqual(claude.font.pointSize, 14 * 1.0954451150103321, accuracy: 0.001)
        let obsidian = OverlayController.applyingMatchedTypeface(
            standIn, match: record(".AppleSystemUIFont", 16.096), hostNamesFace: false, sizeMultiplier: 1,
            reportedSize: 16, zoomKind: .electron
        )
        XCTAssertEqual(obsidian.font.pointSize, 16, accuracy: 0.001)
        let noLadder = OverlayController.applyingMatchedTypeface(
            standIn, match: record(".AppleSystemUIFont", 16.096), hostNamesFace: false, sizeMultiplier: 1, reportedSize: 16, zoomKind: nil
        )
        XCTAssertEqual(noLadder.font.pointSize, 16.096, accuracy: 0.001, "a host with no known ladder keeps the measurement")
    }

    func testASizeFittedToTheHostsAdvanceOffTheLadderKeepsItsFit() {
        // The advance 1.5% short of CoreText's at 16 (above) is past the ladder's tolerance: the
        // host's own advance still sets the size.
        let text = "the ghost text is placed when a"
        let hostWidth = GhostFontResolver.width(of: text, font: NSFont.systemFont(ofSize: 16)) * 0.985
        let sample = TypefaceEvidence.Sample(text: text, width: hostWidth)
        let standIn = resolution(NSFont.systemFont(ofSize: 16.2), .caretDerivedCalibrated)
        let matched = OverlayController.applyingMatchedTypeface(
            standIn, match: record(".AppleSystemUIFont", 16), hostNamesFace: false, widthSample: sample, sizeMultiplier: 1,
            reportedSize: 16, zoomKind: .electron
        )
        XCTAssertLessThan(matched.font.pointSize, 15.9)
    }

    func testTheUsersSizeMultiplierScalesTheSnappedSize() {
        let standIn = resolution(NSFont.systemFont(ofSize: 14), .hostSizeScaledSystem)
        let matched = OverlayController.applyingMatchedTypeface(
            standIn, match: record("Georgia", 15.4), hostNamesFace: false, sizeMultiplier: 1.5, reportedSize: 14, zoomKind: .electron
        )
        XCTAssertEqual(matched.font.pointSize, 14 * 1.0954451150103321 * 1.5, accuracy: 0.002)
    }

    /// Chrome's address bar (2026-09-11): no reported size, the system face, no bounds answer, and a
    /// pixel match that never names it; its caret-derived stand-in ran 7% large. A single-line
    /// field's stand-in takes the size its caret's advance fits; a paragraph's does not, nor does a
    /// field that reports its size or one outside web content.
    func testASingleLineFieldsStandInTakesItsCaretsAdvance() {
        func takes(_ provenance: GhostFontResolver.Provenance, web: Bool = true, reportsSize: Bool = false, singleLine: Bool) -> Bool {
            OverlayController.takesHostAdvance(
                provenance: provenance, isWebContentField: web, reportsSize: reportsSize, isSingleLineField: singleLine
            )
        }
        XCTAssertTrue(takes(.caretDerived, singleLine: true))
        XCTAssertTrue(takes(.hostAdvanceFitted, singleLine: true), "a fitted face keeps refining")
        XCTAssertFalse(takes(.caretDerived, singleLine: false))
        XCTAssertTrue(takes(.pixelMatched, singleLine: false))
        XCTAssertFalse(takes(.caretDerived, reportsSize: true, singleLine: true))
        XCTAssertFalse(takes(.caretDerived, web: false, singleLine: true))
        XCTAssertFalse(takes(.hostFace, singleLine: true), "a face the host named is its own")
    }
    func testOnlyExplicitPopupChoicesPermitAnOutOfFieldCard() {
        XCTAssertTrue(CompletionRenderMode.mirror(reason: .userPreference).permitsPopup)
        XCTAssertTrue(CompletionRenderMode.mirror(reason: .perAppOverride).permitsPopup)
        for reason in [CompletionRenderMode.MirrorReason.caretGeometryEstimated, .caretLayoutEstimated, .caretMidLine, .inlineLayoutUnavailable] {
            XCTAssertFalse(CompletionRenderMode.mirror(reason: reason).permitsPopup)
        }
        XCTAssertFalse(CompletionRenderMode.inline.permitsPopup)
    }

    func testMissingRealFieldBoundsNeverAuthorizeScreenWideInlineText() {
        XCTAssertNil(OverlayController.visibleWritingBounds(for: GhostypeTestFixtures.overlayGeometry()))
    }

    func testWritingBoundsAreTheRealElementNotTheWidenedPopupFrame() {
        let bounds = CGRect(x: 100, y: 100, width: 200, height: 32)
        let geometry = SuggestionOverlayGeometry(
            caretRect: CGRect(x: 200, y: 110, width: 2, height: 16),
            inputFrameRect: CGRect(x: 0, y: 0, width: 900, height: 900), caretQuality: .exact,
            observedCharWidth: nil, isRightToLeft: false, elementFrameRect: bounds
        )
        XCTAssertEqual(OverlayController.visibleWritingBounds(for: geometry), bounds)
    }

    func testWritingBoundsAreClippedToTheScreenVisibleFrame() {
        let geometry = SuggestionOverlayGeometry(
            caretRect: CGRect(x: 40, y: 40, width: 2, height: 16),
            inputFrameRect: CGRect(x: -50, y: -50, width: 300, height: 300), caretQuality: .exact,
            observedCharWidth: nil, isRightToLeft: false,
            elementFrameRect: CGRect(x: -50, y: -50, width: 300, height: 300)
        )

        XCTAssertEqual(
            OverlayController.visibleWritingBounds(for: geometry, screenVisibleFrame: CGRect(x: 0, y: 0, width: 100, height: 100)),
            CGRect(x: 0, y: 0, width: 100, height: 100)
        )
    }

    func testCodeEditorUsesVerifiedContainerNotItsHiddenTextareaOrWidenedContext() {
        let container = CGRect(x: 100, y: 100, width: 600, height: 400)
        let geometry = SuggestionOverlayGeometry(
            caretRect: CGRect(x: 300, y: 200, width: 2, height: 16),
            inputFrameRect: CGRect(x: 300, y: 200, width: 2, height: 16), caretQuality: .exact,
            bundleIdentifier: "com.microsoft.VSCode", observedCharWidth: nil, isRightToLeft: false,
            elementFrameRect: container
        )
        XCTAssertEqual(OverlayController.visibleWritingBounds(for: geometry), container)
    }

}
