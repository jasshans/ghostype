import Foundation

/// File overview:
/// Keeps an amount in the currency it was seen in. A small model picks the right number off a shop page
/// and then adds the currency of another text: "$149.99" comes out as "149.99 RON".
enum SeenCurrency {
    private static let names: [Character: Set<String>] = [
        "$": ["USD", "CAD", "AUD", "dollars"], "€": ["EUR", "euro", "euros"], "£": ["GBP", "pounds"]
    ]
    /// How far from an amount without a currency, as in a table, the nearest one still counts.
    private static let reach = 200

    static func corrected(_ suggestion: String, precedingText: String, seenIn prompt: String) -> String {
        // The amount, or a part of it, may stand before the caret.
        let typed = String(precedingText.suffix(24))
        let text = typed + suggestion
        let caret = text.index(text.startIndex, offsetBy: typed.count)
        let amounts = /(\p{Sc}?)\s?(\d[\d.,]*)(\s?(RON|lei|USD|CAD|AUD|dollars|EUR|euros?|GBP|pounds)\b)/
        guard let match = text.matches(of: amounts).first(where: { $0.output.4.startIndex >= caret }) else { return suggestion }
        let (_, typedSymbol, amount, ending, code) = match.output
        let seen = typedSymbol.isEmpty ? seen(amount, as: code, in: prompt) : nil
        guard let symbol = typedSymbol.first ?? seen?.symbol, names[symbol]?.contains(String(code)) == false else { return suggestion }
        let rest = text[match.range.upperBound...]
        if let seen, amount.startIndex >= caret {
            return "\(text[caret..<amount.startIndex])\(symbol)\(seen.amount)\(rest)"
        }
        return "\(text[caret..<max(caret, ending.startIndex)])\(rest)"
    }

    /// The amount as it stands in `prompt`, whatever its separators, when its currency is a symbol there.
    private static func seen(_ amount: Substring, as code: Substring, in prompt: String) -> (symbol: Character, amount: Substring)? {
        let digits = amount.filter(\.isNumber)
        let items = prompt.matches(of: /\p{Sc}|\b(?:RON|lei|USD|CAD|AUD|dollars|EUR|euros?|GBP|pounds)\b|\d(?:[\d.,]*\d)?/).map(\.output)
        let found = items.indices.filter { items[$0].filter(\.isNumber) == digits }
        func gap(_ first: Int, _ second: Int) -> Int { prompt.distance(from: items[first].endIndex, to: items[second].startIndex) }

        let named = found.contains { $0 + 1 < items.count && items[$0 + 1] == code && gap($0, $0 + 1) <= 1 }
        // Round amounts can be real in two currencies. The same cents cannot.
        if named, digits.count <= 3 { return nil }
        for index in found where index > 0 && gap(index - 1, index) <= 1 {
            if let symbol = items[index - 1].first, names[symbol] != nil { return (symbol, items[index]) }
        }
        guard !named, digits.count >= 5, let index = found.last else { return nil }
        let before = items[..<index].lastIndex { $0.first?.isNumber == false }.map { ($0, gap($0, index)) }
        let after = items[(index + 1)...].firstIndex { $0.first?.isNumber == false }.map { ($0, gap(index, $0)) }
        guard let nearest = [before, after].compactMap({ $0 }).min(by: { $0.1 < $1.1 }), nearest.1 <= reach,
              let symbol = items[nearest.0].first, names[symbol] != nil else { return nil }
        return (symbol, items[index])
    }
}
