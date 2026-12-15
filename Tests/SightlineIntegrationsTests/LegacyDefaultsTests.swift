import Foundation
import Testing
@testable import SightlineIntegrations

/// Settings saved under the pre-0.1.0 bundle id must survive the move to io.github.xnetcat.sightline.
struct LegacyDefaultsTests {
    private func scratch() -> (UserDefaults, String) {
        let name = "sightline.tests.legacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    @Test func copiesLegacySettingsOnce() {
        let (defaults, name) = scratch()
        defer { defaults.removePersistentDomain(forName: name) }
        let legacy: [String: Any] = ["overlayStyle": "spotlight", "streamEnabled": true, "streamPort": 9001,
                                     "NSWindow Frame SightlineMainWindow": "420 166 1137 872 0 0 1800 1130 "]
        #expect(LegacyDefaults.migrate(from: legacy, into: defaults) == 4)
        #expect(defaults.string(forKey: "overlayStyle") == "spotlight")
        #expect(defaults.bool(forKey: "streamEnabled"))
        #expect(defaults.integer(forKey: "streamPort") == 9001)
        #expect(defaults.string(forKey: "NSWindow Frame SightlineMainWindow") == "420 166 1137 872 0 0 1800 1130 ")

        // A setting changed after the migration is not overwritten by a second run.
        defaults.set("off", forKey: "overlayStyle")
        #expect(LegacyDefaults.migrate(from: legacy, into: defaults) == 0)
        #expect(defaults.string(forKey: "overlayStyle") == "off")
    }

    @Test func existingSettingsWin() {
        let (defaults, name) = scratch()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("ring", forKey: "overlayStyle")
        #expect(LegacyDefaults.migrate(from: ["overlayStyle": "spotlight", "cursorMode": "assistOnMouseMove"], into: defaults) == 1)
        #expect(defaults.string(forKey: "overlayStyle") == "ring")
        #expect(defaults.string(forKey: "cursorMode") == "assistOnMouseMove")
    }

    @Test func noLegacyDomainIsANoOp() {
        let (defaults, name) = scratch()
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(LegacyDefaults.migrate(from: nil, into: defaults) == 0)
        #expect(defaults.string(forKey: "overlayStyle") == nil)
    }

    @Test func readsTheLegacyPersistentDomain() {
        let (defaults, name) = scratch()
        let legacyName = "sightline.tests.olddomain.\(UUID().uuidString)"
        defer { defaults.removePersistentDomain(forName: name); defaults.removePersistentDomain(forName: legacyName) }
        defaults.setPersistentDomain(["cursorMode": "teleportOnHotkey"], forName: legacyName)
        let legacy = defaults.persistentDomain(forName: legacyName)
        #expect(LegacyDefaults.migrate(from: legacy, into: defaults) == 1)
        #expect(defaults.string(forKey: "cursorMode") == "teleportOnHotkey")
    }

    @Test func skipsUnbundledRunsAndTheLegacyIdItself() {
        let (defaults, name) = scratch()
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(LegacyDefaults.migrateIfNeeded(bundleIdentifier: nil, defaults: defaults) == 0)
        #expect(LegacyDefaults.migrateIfNeeded(bundleIdentifier: LegacyDefaults.legacyDomain, defaults: defaults) == 0)
        #expect(!defaults.bool(forKey: LegacyDefaults.migratedKey))
    }
}
