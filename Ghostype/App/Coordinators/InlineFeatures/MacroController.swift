import Combine
import CoreGraphics
import Foundation
import Logging

/// File overview:
/// Orchestrates the inline `/macro` preview. It is a sibling to `EmojiPickerController` and shares
/// the same shape: a pure `MacroTriggerStateMachine` drives the capture lifecycle, the controller
/// evaluates the live query through `MacroEngine`, presents a single-row preview near the caret, and
/// on accept replaces the typed `/query` run with the result.
///
/// It deliberately mirrors the emoji controller's keystroke-observation contract (`observe` records a
/// per-key consume decision that `decideCaptureKey` reads back for the same key) so the shared
/// `InlineCommandCoordinator` can route the single accept-tap decider to whichever capture is open.
@MainActor
final class MacroController {
    private var machine = MacroTriggerStateMachine()
    private let engine: MacroEngine
    private let panel: any InlinePreviewPresenting
    private let focusModel: any SuggestionFocusProviding
    private let inserter: any EmojiTextInserting
    private let isEnabled: () -> Bool
    private let acceptKeyLabel: () -> String?
    private let isWordAcceptKey: (InputMonitorKeyEvent) -> Bool

    /// Invoked whenever the capture state changes (open or teardown), so the coordinator can recompute
    /// whether the active accept tap should be installed. Teardown can happen outside an `observe`
    /// pass (focus change, long pause, click-away), so this notification is how the coordinator stays
    /// in sync without polling.
    var onCaptureStateChanged: (() -> Void)?

    private var currentQuery = ""
    private var currentResult: MacroResult?
    private var captureFocusSequence: UInt64?
    /// The field the idle machine's previous character belongs to (see `resyncIdleBoundary`).
    private var boundaryFocusSequence: UInt64?
    private var lastCaretRect: CGRect?
    private var pendingDecision: PendingDecision?
    private var longPauseTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    private struct PendingDecision {
        let keyCode: CGKeyCode
        let consume: Bool
    }

    /// How long a capture may sit untouched before it self-cancels, so a stray preview never lingers.
    private static let longPauseNanoseconds: UInt64 = 8_000_000_000

    var isCapturing: Bool { machine.isCapturing }

    init(
        engine: MacroEngine,
        panel: any InlinePreviewPresenting,
        focusModel: any SuggestionFocusProviding,
        inserter: any EmojiTextInserting,
        isEnabled: @escaping () -> Bool,
        acceptKeyLabel: @escaping () -> String?,
        isWordAcceptKey: @escaping (InputMonitorKeyEvent) -> Bool
    ) {
        self.engine = engine
        self.panel = panel
        self.focusModel = focusModel
        self.inserter = inserter
        self.isEnabled = isEnabled
        self.acceptKeyLabel = acceptKeyLabel
        self.isWordAcceptKey = isWordAcceptKey
    }

    func start() {
        panel.onClick = { [weak self] in self?.commitIfPossible() }
        panel.onClickOutside = { [weak self] in self?.cancelCapture() }
        focusModel.snapshotPublisher
            .sink { [weak self] snapshot in self?.handleFocusSnapshot(snapshot) }
            .store(in: &cancellables)
    }

    func stop() {
        cancelCapture()
        cancellables.removeAll()
    }

    // MARK: - Keystroke observation

    @discardableResult
    func observe(_ event: CapturedInputEvent) -> Bool {
        guard isEnabled() else {
            if machine.isCapturing { cancelCapture() }
            pendingDecision = nil
            return false
        }

        resyncIdleBoundary()
        let wasCapturing = machine.isCapturing
        let output = machine.reduce(triggerInput(for: event), hasInsertableResult: currentResult != nil)
        applyActions(output.actions)

        let involved = wasCapturing || machine.isCapturing
        pendingDecision = involved ? PendingDecision(keyCode: event.keyCode, consume: output.consumesKey) : nil
        // The space after ":D" or a lone "/" only closed the panel: for suggestions it is ordinary typing.
        if output.actions == [.cancel], event.kind == .textMutation, !event.characters.isEmpty { return false }
        return involved
    }

    /// Keys alone cannot tell what precedes the caret after a click into another field, an accepted
    /// suggestion, or a deletion. Then the field's own text decides, so `note` followed by `/` stays
    /// text. Best effort: the snapshot can lag, and an empty or unreadable field still opens.
    private func resyncIdleBoundary() {
        guard !machine.isCapturing, let context = focusModel.snapshot.context,
              context.focusChangeSequence != boundaryFocusSequence || machine.state == .idle(previousCharacter: nil),
              // Obsidian joins its paragraphs without a break: the letter can belong to the line above.
              context.bundleIdentifier != "md.obsidian"
        else { return }
        boundaryFocusSequence = context.focusChangeSequence
        let last = context.precedingText.last
        machine.reset(previousCharacter: last.flatMap { $0.isLetter || $0.isNumber ? $0 : nil })
    }

    func decideCaptureKey(_ keyEvent: InputMonitorKeyEvent) -> InputMonitorAcceptTapDecision {
        guard let pending = pendingDecision, pending.keyCode == keyEvent.keyCode else {
            return .notHandled
        }
        pendingDecision = nil
        return pending.consume ? .consume : .passThrough
    }

    private func triggerInput(for event: CapturedInputEvent) -> MacroTriggerInput {
        // Commit on the user's configured word-accept binding, matched the same way the suggestion
        // accept path matches it, so the macro commit stays consistent with accepting a word.
        // Checked before the Cmd/Ctrl dismissal so a binding that uses those modifiers still commits.
        if isWordAcceptKey(InputMonitorKeyEvent(keyCode: event.keyCode, flags: event.flags)) {
            return .commitKey
        }

        let modifiers = ShortcutModifierMask(eventFlags: event.flags)
        if modifiers.contains(.command) || modifiers.contains(.control) {
            return .dismissExternally
        }

        switch event.keyCode {
        case 53:
            return .escape
        // Return, Keypad Enter: dismiss and pass through. As a line break, so a `/` right after it
        // opens even while the snapshot still shows the previous line.
        case 36, 76:
            return .character("\n")
        case 123, 124, 125, 126:           // Arrows: caret moved, end capture
            return .navigate
        case 117:                          // Forward delete
            return .dismissExternally
        case 51:
            // Option + Backspace deletes a whole word, which the single-character query model can't
            // track, so treat it as a dismissal rather than a one-character backspace.
            return modifiers.contains(.option) ? .dismissExternally : .backspace
        default:
            break
        }

        let characters = event.characters
        if characters.count == 1, let character = characters.first, !character.isNewline {
            return .character(character)
        }
        return .dismissExternally
    }

    private func applyActions(_ actions: [MacroTriggerAction]) {
        for action in actions {
            switch action {
            case .open:
                beginCapture()
            case let .updateQuery(query):
                updateQuery(query)
            case .commit:
                commitIfPossible()
            case .cancel:
                cancelCapture()
            }
        }
    }

    // MARK: - Capture lifecycle

    private func beginCapture() {
        guard canTrigger(), let context = focusModel.snapshot.context else {
            // A `/` opened the trigger but the field is unsupported/secure or its AX context has not
            // resolved yet (AX is eventually consistent right after a focus change). Aborting here is
            // what looks to the user like "the macro preview sometimes does nothing"; log it so a
            // first-keystroke failure is distinguishable from a commit-path failure.
            GhostypeLogger.suggestion.debug("macro capture aborted at open: no triggerable focus context")
            machine.reset()
            return
        }
        captureFocusSequence = context.focusChangeSequence
        lastCaretRect = context.caretRect
        currentQuery = ""
        currentResult = nil
        armLongPauseTimer()
        onCaptureStateChanged?()
    }

    private func updateQuery(_ query: String) {
        guard machine.isCapturing else { return }
        currentQuery = query
        currentResult = engine.evaluate(query)
        presentOrHide()
        armLongPauseTimer()
    }

    private func presentOrHide() {
        guard let result = currentResult else {
            panel.hide()
            return
        }
        let caretRect = lastCaretRect ?? focusModel.snapshot.context?.caretRect ?? .zero
        panel.show(previewText: result.previewText, caretRect: caretRect, acceptKeyLabel: acceptKeyLabel())
    }

    /// Replaces the typed `/query` run with the result's insertion text. The delete count is the
    /// exact tracked run (the `/` sigil plus the observed query), so trailing field text is never
    /// touched. Posted on the next runloop tick so the synthetic burst is never re-entrant from
    /// inside the key's own tap callback.
    private func commitIfPossible() {
        guard let result = currentResult else {
            cancelCapture()
            return
        }
        let deleteCount = 1 + currentQuery.count   // "/" + query, one backspace per character
        let insertion = result.insertionText
        GhostypeLogger.suggestion.debug("macro commit deleteCharacters=\(deleteCount) query=\"\(currentQuery)\"")
        let focusSequence = captureFocusSequence
        teardownCapture()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // The backspaces land in whatever field has focus when they post. A click into another
            // field between the key and this tick would delete that field's text, so commit only
            // while focus is still the field the capture opened in. (Not the field's text: AX can
            // lag the last keystroke, and a text check would abort legitimate commits.)
            guard let focusSequence,
                  self.focusModel.snapshot.context?.focusChangeSequence == focusSequence else {
                GhostypeLogger.suggestion.debug("macro commit skipped: focus moved before the replace")
                return
            }
            _ = self.inserter.replace(deletingCharacterCount: deleteCount, with: insertion)
            self.focusModel.refreshNow()
        }
    }

    private func cancelCapture() {
        teardownCapture()
    }

    private func teardownCapture() {
        let wasActive = machine.isCapturing
        // A machine that closed itself keeps the terminating character as the next boundary.
        if wasActive { machine.reset() }
        currentQuery = ""
        currentResult = nil
        captureFocusSequence = nil
        lastCaretRect = nil
        pendingDecision = nil
        longPauseTask?.cancel()
        longPauseTask = nil
        panel.hide()
        if wasActive {
            onCaptureStateChanged?()
        }
    }

    // MARK: - Focus and gating

    private func canTrigger() -> Bool {
        let snapshot = focusModel.snapshot
        guard case .supported = snapshot.capability else { return false }
        guard let context = snapshot.context, !context.isSecure else { return false }
        return true
    }

    private func handleFocusSnapshot(_ snapshot: FocusSnapshot) {
        guard machine.isCapturing else { return }
        guard let context = snapshot.context,
              !context.isSecure,
              context.focusChangeSequence == captureFocusSequence else {
            cancelCapture()
            return
        }
        lastCaretRect = context.caretRect
        presentOrHide()
    }

    private func armLongPauseTimer() {
        longPauseTask?.cancel()
        longPauseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: MacroController.longPauseNanoseconds)
            guard !Task.isCancelled else { return }
            self?.cancelCapture()
        }
    }
}
