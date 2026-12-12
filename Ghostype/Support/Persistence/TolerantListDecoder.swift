import Foundation
import os

/// Decodes a saved JSON list one entry at a time, so a single unreadable entry (for example after
/// an update changes its shape) drops only that entry instead of wiping the whole list.
nonisolated enum TolerantListDecoder {
    private static let logger = Logger(subsystem: "Ghostype", category: "Settings")

    private struct Entry<Element: Decodable>: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws {
            value = try? Element(from: decoder)
        }
    }

    static func decode<Element: Decodable>(_ type: Element.Type, from data: Data, label: String) -> [Element] {
        guard let entries = try? JSONDecoder().decode([Entry<Element>].self, from: data) else {
            logger.error("Saved \(label, privacy: .public) list could not be read; starting empty.")
            return []
        }
        let values = entries.compactMap(\.value)
        let dropped = entries.count - values.count
        if dropped > 0 {
            logger.error("Skipped \(dropped) unreadable saved \(label, privacy: .public) entries.")
        }
        return values
    }
}
