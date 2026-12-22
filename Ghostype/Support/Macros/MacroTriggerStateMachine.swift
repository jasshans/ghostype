import Foundation

/// File overview:
/// The pure trigger state machine for the inline `/macro` preview. It owns only the capture
/// lifecycle and the live query; evaluation lives in `MacroEngine` because it depends on the clock,
/// locale, and rate table. Given the same inputs it always produces the same transitions, so it is
/// fully unit testable without Accessibility, CGEvent, or UI.
///
/// Trigger model: a single `/` at a word boundary opens capture immediately. Unlike the earlier `::`
/// sigil, `/` does not overlap the emoji picker's `:`, so there is no deferred hand-off and no
/// shared-key race: one keystroke, one open. That directness is deliberate, it is what makes the
/// preview reliably appear instead of intermittently losing the second colon to the emoji feature.
nonisolated struct MacroTriggerStateMachine {
    private(set) var state: MacroTriggerState = .idle(previousCharacter: nil)

    var isCapturing: Bool {
        if case .capturing = state { return true }
        return false
    }

    mutating func reset(previousCharacter: Character? = nil) {
        state = .idle(previousCharacter: previousCharacter)
    }

    struct Output: Equatable {
        let actions: [MacroTriggerAction]
        let consumesKey: Bool

        static let ignored = Output(actions: [], consumesKey: false)
    }

    /// `hasInsertableResult` only matters for `.commitKey`: it decides whether to steal the accept
    /// key (consume and commit) or let it pass through because there is nothing to insert.
    @discardableResult
    mutating func reduce(_ input: MacroTriggerInput, hasInsertableResult: Bool) -> Output {
        switch state {
        case let .idle(previous):
            return reduceIdle(previous: previous, input: input)
        case let .capturing(query):
            return reduceCapturing(query: query, input: input, hasInsertableResult: hasInsertableResult)
        }
    }

    private mutating func reduceIdle(previous: Character?, input: MacroTriggerInput) -> Output {
        switch input {
        case let .character(character):
            if character == Self.trigger, Self.isBoundary(previous) {
                state = .capturing(query: "")
                return Output(actions: [.open], consumesKey: false)
            }
            state = .idle(previousCharacter: character)
            return .ignored
        case .backspace, .commitKey, .escape, .navigate, .focusChanged, .dismissExternally:
            state = .idle(previousCharacter: nil)
            return .ignored
        }
    }

    private mutating func reduceCapturing(
        query: String,
        input: MacroTriggerInput,
        hasInsertableResult: Bool
    ) -> Output {
        switch input {
        case let .character(character):
            if MacroQueryGrammar.extends(character, after: query) {
                let extended = query + String(character)
                state = .capturing(query: extended)
                return Output(actions: [.updateQuery(extended)], consumesKey: false)
            }
            // Whitespace or another terminator ends capture, leaving the literal `/query` untouched.
            state = .idle(previousCharacter: character)
            return Output(actions: [.cancel], consumesKey: false)

        case .backspace:
            if query.isEmpty {
                // The next backspace eats the `/` sigil itself; close and let it through.
                state = .idle(previousCharacter: nil)
                return Output(actions: [.cancel], consumesKey: false)
            }
            let shortened = String(query.dropLast())
            state = .capturing(query: shortened)
            return Output(actions: [.updateQuery(shortened)], consumesKey: false)

        case .commitKey:
            state = .idle(previousCharacter: nil)
            if hasInsertableResult {
                return Output(actions: [.commit], consumesKey: true)
            }
            // Nothing to insert: never steal the accept key from the focused app.
            return Output(actions: [.cancel], consumesKey: false)

        case .escape:
            // No preview on screen means there is nothing of ours to close; the app gets its Esc.
            state = .idle(previousCharacter: nil)
            return Output(actions: [.cancel], consumesKey: hasInsertableResult)

        case .navigate, .focusChanged, .dismissExternally:
            state = .idle(previousCharacter: nil)
            return Output(actions: [.cancel], consumesKey: false)
        }
    }

    private static let trigger: Character = "/"

    /// A capture may begin only at a word boundary: the start of the field or immediately after
    /// whitespace. This keeps `and/or`, `http://`, and `1/2` from opening a macro mid-word.
    private static func isBoundary(_ previous: Character?) -> Bool {
        guard let previous else { return true }
        return previous.isWhitespace
    }
}

/// The reduced keystroke vocabulary the macro trigger machine understands. The controller translates
/// raw `CapturedInputEvent`s plus focus signals into these.
enum MacroTriggerInput: Equatable {
    case character(Character)
    case backspace
    case commitKey
    case escape
    case navigate
    case focusChanged
    case dismissExternally
}

/// Side effects the controller performs after a transition. The machine stays pure; it only
/// describes what should happen.
nonisolated enum MacroTriggerAction: Equatable {
    case open
    case updateQuery(String)
    case commit
    case cancel
}

/// The two lifecycle states. `idle` remembers the previously typed character so the trigger can
/// require a word boundary; `capturing` holds the live query typed after the `/`.
nonisolated enum MacroTriggerState: Equatable {
    case idle(previousCharacter: Character?)
    case capturing(query: String)
}

/// Characters that extend a macro query. Locale-independent on purpose: decimals are `.`, argument
/// lists use `,`, conversions use `->`, and `/` is division (the leading `/` is the sigil, any later
/// `/` is an operator). Only the rendered output is localized, which avoids the comma-decimal
/// ambiguity a localized input grammar would create.
nonisolated enum MacroQueryGrammar {
    static func extends(_ character: Character) -> Bool {
        if character.isLetter || character.isNumber {
            return true
        }
        return "+-*/^%(),.=>".contains(character) || currencySymbols.contains(character)
    }

    /// Whitespace is part of the documented conversion and date forms, but accepting it in every
    /// query would keep ordinary `/hello world` text captured as a macro. Permit it only while the
    /// current text is a plausible numeric/currency conversion or a weekday prefix.
    static func extends(_ character: Character, after query: String) -> Bool {
        guard character.isWhitespace else { return extends(character) }
        return !character.isNewline && canContinueSpacedMacro(query)
    }

    private static func canContinueSpacedMacro(_ query: String) -> Bool {
        let parts = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = parts.first else { return false }

        if parts.count == 1 {
            return ["next", "this", "last"].contains(first.lowercased()) || isNumericSource(first)
        }

        guard isNumericSource(first) else { return false }
        if parts.count == 2 {
            // Supports `/10 km`, `/100 dollars`, and the separator in `/10km to mi`.
            return parts[1].lowercased() == "to" || isWordToken(parts[1])
        }
        if parts.count == 3 {
            // Keeps the separator before the target (`/10 km to mi`) inside the capture.
            return isWordToken(parts[1]) && parts[2].lowercased() == "to"
        }
        if parts.count == 4 {
            // A completed target may be followed by whitespace before the user accepts it.
            return isWordToken(parts[1]) && parts[2].lowercased() == "to" && isWordToken(parts[3])
        }
        return false
    }

    private static func isNumericSource(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let amount: Substring
        let remainder: Substring
        if let first = token.first, currencySymbols.contains(first) {
            amount = token.dropFirst()
            remainder = ""
        } else {
            let numberEnd = token.firstIndex { !$0.isNumber && $0 != "." && $0 != "," && $0 != "+" && $0 != "-" }
            guard let numberEnd else { return Double(token) != nil }
            amount = token[..<numberEnd]
            remainder = token[numberEnd...]
        }
        guard Double(amount) != nil else { return false }
        return remainder.isEmpty || remainder.allSatisfy(\.isLetter)
    }

    private static func isWordToken(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy(\.isLetter)
    }

    private static let currencySymbols: Set<Character> = ["$", "€", "£", "¥", "₹", "₩", "₽", "฿", "₪", "₱"]
}
