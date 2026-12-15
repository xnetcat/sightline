import Foundation

/// Carries app settings over from the bundle identifier Sightline used before 0.1.0 (`dev.sightline.app`).
/// UserDefaults are keyed by bundle id, so without this the first launch under the new id would lose the overlay,
/// cursor, stream and window settings. The profile, sessions and logs live in paths named "Sightline" and need
/// nothing. The old domain is left untouched (no data is deleted).
public enum LegacyDefaults {
    public static let legacyDomain = "dev.sightline.app"
    static let migratedKey = "migratedFromLegacyDomain"

    /// Copies every key of `legacy` that `defaults` does not already have, once. Returns the number copied.
    @discardableResult
    public static func migrate(from legacy: [String: Any]?, into defaults: UserDefaults) -> Int {
        guard !defaults.bool(forKey: migratedKey) else { return 0 }
        var copied = 0
        for (key, value) in legacy ?? [:] where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
            copied += 1
        }
        defaults.set(true, forKey: migratedKey)
        return copied
    }

    /// Runs the migration for the app bundle. Skipped for unbundled runs (`swift run`) and the legacy id itself.
    @discardableResult
    public static func migrateIfNeeded(bundleIdentifier: String? = Bundle.main.bundleIdentifier,
                                       defaults: UserDefaults = .standard) -> Int {
        guard let id = bundleIdentifier, id != legacyDomain else { return 0 }
        return migrate(from: defaults.persistentDomain(forName: legacyDomain), into: defaults)
    }
}
