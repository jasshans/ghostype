import Foundation

/// Copies durable preference keys from the previous product name into Ghostype's namespace.
///
/// Values are copied without changing their property-list types, and old keys remain in place so
/// a user can still launch the previously installed build if they need to roll back. The migration
/// runs once before the app creates settings models or services.
enum LegacyPreferenceMigration {
    static let completionKey = "ghostypeLegacyPreferencesMigrationV1Complete"
    private static let legacyPrefix = "cotabby"
    private static let currentPrefix = "ghostype"

    static func migrateIfNeeded(defaults: UserDefaults = .standard, domainName: String? = Bundle.main.bundleIdentifier) {
        guard let domainName, !domainName.isEmpty else { return }
        migrate(defaults: defaults, domainName: domainName)
    }

    static func migrate(defaults: UserDefaults, domainName: String) {
        guard !defaults.bool(forKey: completionKey) else { return }
        let storedValues = defaults.persistentDomain(forName: domainName) ?? [:]

        for (legacyKey, value) in storedValues where legacyKey.hasPrefix(legacyPrefix) {
            let suffix = legacyKey.dropFirst(legacyPrefix.count)
            let currentKey = currentPrefix + suffix
            guard storedValues[currentKey] == nil else { continue }
            defaults.set(value, forKey: currentKey)
        }

        defaults.set(true, forKey: completionKey)
    }
}
