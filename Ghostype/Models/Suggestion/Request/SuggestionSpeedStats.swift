import Foundation

/// Speed numbers shown in Settings → Speed: how long recent suggestions took to arrive.
///
/// Why persisted in `UserDefaults`: the Speed pane binds with `@AppStorage`, so the numbers
/// refresh live while the pane is open without threading the coordinator into the view.
/// Only the last few latencies are kept; nothing about the text is stored.
nonisolated enum SuggestionSpeedStats {
    static let recentLatenciesKey = "ghostypeSpeedRecentLatenciesMs"
    static let lastLatencyKey = "ghostypeSpeedLastLatencyMs"
    /// Enough to smooth out an outlier while still reflecting a settings change within a minute.
    static let maxSamples = 30

    static func record(latencyMs: Int, defaults: UserDefaults) {
        guard latencyMs > 0 else { return }
        var samples = recentLatencies(defaults)
        samples.append(latencyMs)
        if samples.count > maxSamples { samples.removeFirst(samples.count - maxSamples) }
        defaults.set(samples, forKey: recentLatenciesKey)
        defaults.set(latencyMs, forKey: lastLatencyKey)
    }

    static func recentLatencies(_ defaults: UserDefaults) -> [Int] {
        defaults.array(forKey: recentLatenciesKey) as? [Int] ?? []
    }

    static func reset(_ defaults: UserDefaults) {
        defaults.removeObject(forKey: recentLatenciesKey)
        defaults.removeObject(forKey: lastLatencyKey)
    }

    /// Median of the samples, nil when empty.
    static func typicalMs(_ samples: [Int]) -> Int? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }

    /// The slowest of the fastest 90 %, nil with fewer than 5 samples (too few to mean anything).
    static func slowMs(_ samples: [Int]) -> Int? {
        guard samples.count >= 5 else { return nil }
        let sorted = samples.sorted()
        let index = min(sorted.count - 1, Int((Double(sorted.count) * 0.9).rounded(.up)) - 1)
        return sorted[index]
    }

    /// One-line summary for the Speed pane.
    static func summary(_ samples: [Int]) -> String {
        guard let typical = typicalMs(samples) else {
            return "No suggestions measured yet. Type in any app and come back."
        }
        var text = "Typical \(typical) ms"
        if let slow = slowMs(samples) { text += " · slowest \(slow) ms" }
        text += " · last \(samples.count) suggestion" + (samples.count == 1 ? "" : "s")
        return text
    }
}
