import Foundation

/// File overview:
/// Keeps an amount in the currency it was seen in. A small model picks the right number off a shop page
/// and then adds the currency of another text: "$149.99" comes out as "149.99 RON".
enum SeenCurrency {
    private static let names: [Character: Set<String>] = [
        "$": ["USD", "CAD", "AUD", "dollars"], "€": ["EUR", "euro", "euros"], "£": ["GBP", "pounds"]
    ]

    static func corrected(_ suggestion: String, precedingText: String, seenIn prompt: String) -> String {
        // The amount, or a part of it, may stand before the caret.
        let typed = String(precedingText.suffix(24))
        let text = typed + suggestion
        let amounts = /(\p{Sc}?)\s?(\d[\d.,]*)(\s?(RON|lei|USD|CAD|AUD|dollars|EUR|euros?|GBP|pounds)\b)/
        let caret = text.index(text.startIndex, offsetBy: typed.count)
        guard let match = text.matches(of: amounts).first(where: { $0.output.4.startIndex >= caret }),
              let symbol = match.output.1.first ?? symbol(of: match.output.2, before: match.output.3, in: prompt),
              names[symbol]?.contains(String(match.output.4)) == false else { return suggestion }
        let start = text.distance(from: text.startIndex, to: match.output.2.startIndex) - typed.count
        let code = text.distance(from: text.startIndex, to: match.output.3.startIndex) - typed.count
        let end = text.distance(from: text.startIndex, to: match.range.upperBound) - typed.count
        let amount = suggestion.prefix(max(code, 0))
        let isWhole = start >= 0 && match.output.1.isEmpty
        let kept = isWhole ? amount.prefix(start) + String(symbol) + amount.dropFirst(start) : String(amount)
        return kept + suggestion.dropFirst(end)
    }

    /// The symbol this very amount carries in `prompt`, unless it also stands there with `code`.
    private static func symbol(of amount: Substring, before code: Substring, in prompt: String) -> Character? {
        guard !prompt.contains(amount + code) else { return nil }
        return prompt.ranges(of: amount).lazy.compactMap { range -> Character? in
            let before = prompt[..<range.lowerBound].last { $0 != " " }
            let isLonger = prompt[range.upperBound...].prefixMatch(of: /[.,]?\d/) != nil
            return isLonger ? nil : before.flatMap { names[$0] == nil ? nil : $0 }
        }.first
    }
}
