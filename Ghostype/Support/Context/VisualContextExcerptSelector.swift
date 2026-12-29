import CoreGraphics
import Foundation

/// Pure selection policy between OCR and prompting. The screenshot generator supplies cleaned
/// lines and the focused field's normalized bounds; this helper keeps nearby conversation/document
/// text ahead of distant window chrome, then restores reading order. It owns no tasks or history.
nonisolated enum VisualContextExcerptSelector {
    /// A ranked OCR line exists only during selection; its index restores reading order.
    private struct Candidate {
        let index: Int
        let text: String
        let score: Double
    }

    static func select(
        lines: [OCRTextHygiene.OCRLine],
        fieldText: String,
        focusBounds: CGRect?,
        maxCharacters: Int,
        maxTokens: Int = .max,
        isRecognized: Bool = true
    ) -> String {
        guard maxCharacters > 0, maxTokens > 0 else { return "" }
        let candidates = lines.enumerated().compactMap { index, line -> Candidate? in
            let cleaned = OCRTextHygiene.clean(lines: [line], fieldText: fieldText, maxChars: maxCharacters, isRecognized: isRecognized)
            // Confidence/line hygiene has already removed corrupt recognition. The legacy
            // token-level OCR filter drops every number and unrecognized English word, erasing
            // deadlines, amounts and names. Preserve those facts in the richer local excerpt.
            let text = PromptContextSanitizer.sanitize(cleaned)
            guard !text.isEmpty else { return nil }
            let score: Double
            if let bounds = line.boundingBox, let focus = focusBounds {
                // A neighboring message in the editor's column outranks a equally close sidebar.
                let sameColumn = bounds.maxX >= focus.minX && bounds.minX <= focus.maxX
                score = abs(bounds.midY - focus.midY) + (sameColumn ? 0 : 1)
            } else {
                // OCR arrives in reading order. Without geometry, favor the latest visible lines
                // rather than spending the entire budget on the top toolbar and oldest messages.
                score = -Double(index)
            }
            return Candidate(index: index, text: text, score: score)
        }
        var seen = Set<String>()
        var remaining = maxCharacters
        var remainingTokens = maxTokens
        var selected: [(Int, String)] = []
        for candidate in candidates.sorted(by: { $0.score == $1.score ? $0.index < $1.index : $0.score < $1.score }) {
            let index = candidate.index
            let text = candidate.text
            // Of a repeated line ("ok"), the copy nearest to the field stays: the latest message.
            guard seen.insert(text.lowercased()).inserted else { continue }
            let separator = selected.isEmpty ? 0 : 1
            guard remaining > separator, remainingTokens > 0 else { break }
            let tokens = TokenCountEstimator.estimate(text)
            if text.count + separator <= remaining, tokens <= remainingTokens {
                selected.append((index, text))
                remaining -= text.count + separator
                remainingTokens -= tokens
            } else if selected.isEmpty {
                selected.append((index, String(text.prefix(remaining))))
                remaining = 0
            }
        }
        return selected.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: "\n")
    }
}
