import CoreGraphics
import Foundation

/// File overview:
/// The one place the overlay decides which kind of text surface it is placing a ghost on.
/// Chrome pages (Google Chat in a tab or as an installed Chrome app), web composers inside desktop
/// apps (Meta's Muse, Claude, Slack) and native fields used to be told apart by separate
/// `BrowserAppDetector`/`AppSurfaceClassifier` checks spread across `OverlayController`; every
/// placement fix had to patch each of them. They now all ask this type, so the rules below are
/// the whole per-app placement policy and are pinned by `GhostPlacementSurfaceTests`.
nonisolated struct GhostPlacementSurface: Equatable {
    enum Kind: Equatable {
        /// A page in a web browser: Chrome, Google Chat (tab or Chrome app), Safari, Arc...
        case browserPage
        /// A web-rendered field inside a desktop app that may bundle its own fonts (Muse, Claude).
        case appWebField
        /// A code editor whose reported element is only as wide as the current line (VS Code).
        case codeEditor
        /// A native AppKit/TextKit field.
        case native
    }

    let kind: Kind

    init(bundleIdentifier: String?, isWebContentField: Bool) {
        let surface = AppSurfaceClassifier.classify(bundleIdentifier: bundleIdentifier, isIntegratedTerminal: false)
        if surface == .codeEditor {
            kind = .codeEditor
        } else if BrowserAppDetector.isBrowser(bundleIdentifier: bundleIdentifier ?? "") {
            kind = .browserPage
        } else if isWebContentField {
            kind = .appWebField
        } else {
            kind = .native
        }
    }

    /// Host text styles are remembered per site for browsers, per app otherwise.
    var remembersStylePerSite: Bool { kind == .browserPage }

    /// Only desktop apps' bundles can hold the editor's own face; a browser's holds no page fonts.
    var mayBundleHostFonts: Bool { kind == .appWebField }

    /// Code editors report a line-wide element, so its frame must not bound the wrap band.
    var trustsElementFrameForWrap: Bool { kind != .codeEditor }

    /// The wrap band input for this surface: every app goes through the same band policy, with
    /// only the frame and line-edge trust varying by kind.
    func wrapBandInput(
        _ input: GhostWrapBandPolicy.Input,
        isCaretAtEndOfLine: Bool
    ) -> GhostWrapBandPolicy.Input {
        GhostWrapBandPolicy.Input(
            caretRect: input.caretRect,
            elementFrame: trustsElementFrameForWrap ? input.elementFrame : nil,
            inputFrame: input.inputFrame,
            lineLeft: input.lineLeft,
            screenVisibleFrame: input.screenVisibleFrame,
            lineRight: isCaretAtEndOfLine && trustsElementFrameForWrap ? input.lineRight : nil
        )
    }
}
