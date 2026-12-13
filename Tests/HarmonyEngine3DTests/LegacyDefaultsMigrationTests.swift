import XCTest
@testable import HarmonyEngine3D

/// Übernahme der Einstellungen aus der Zeit vor der .app (23.11.2026).
final class LegacyDefaultsMigrationTests: XCTestCase {
    private var suite: String!
    private var target: UserDefaults!

    override func setUp() {
        suite = "he3d.test.migration.\(UUID().uuidString)"
        target = UserDefaults(suiteName: suite)
    }
    override func tearDown() { target.removePersistentDomain(forName: suite) }

    private var persisted: [String: Any] { target.persistentDomain(forName: suite) ?? [:] }

    /// Leere .app-Domäne: alte Werte kommen herüber, fremde Schlüssel nicht,
    /// und es passiert nur einmal.
    func test_emptyTarget_takesLegacyOnce_onlyHe3dKeys() {
        let legacy: [String: Any] = ["he3d.outputMode": 1, "he3d.chordVel": 99, "NSWindow Frame x": "1 2 3 4"]
        XCTAssertEqual(LegacyDefaultsMigration.migrate(legacy: legacy, existing: persisted, into: target), 2)
        XCTAssertEqual(target.integer(forKey: "he3d.outputMode"), 1)
        XCTAssertEqual(target.integer(forKey: "he3d.chordVel"), 99)
        XCTAssertNil(target.object(forKey: "NSWindow Frame x"))
        target.set(0, forKey: "he3d.outputMode")                       // später geändert
        XCTAssertEqual(LegacyDefaultsMigration.migrate(legacy: legacy, existing: persisted, into: target), 0)
        XCTAssertEqual(target.integer(forKey: "he3d.outputMode"), 0)
    }

    /// In der .app schon gespeicherte Werte bleiben; nur fehlende kommen
    /// dazu (Codex c1b4e2b P2).
    func test_savedAppValues_win_missingAreFilled() {
        target.set(1, forKey: "he3d.outputMode")
        target.set("en", forKey: "he3d.ui.language")
        let legacy: [String: Any] = ["he3d.outputMode": 0, "he3d.ui.language": "de", "he3d.chordVel": 67]
        XCTAssertEqual(LegacyDefaultsMigration.migrate(legacy: legacy, existing: persisted, into: target), 1)
        XCTAssertEqual(target.integer(forKey: "he3d.outputMode"), 1)
        XCTAssertEqual(target.string(forKey: "he3d.ui.language"), "en")
        XCTAssertEqual(target.integer(forKey: "he3d.chordVel"), 67)
    }

    /// Ein registrierter Standard ist kein gespeicherter Wert.
    func test_registeredDefault_doesNotBlockLegacy() {
        target.register(defaults: ["he3d.chordVel": 88])
        XCTAssertEqual(LegacyDefaultsMigration.migrate(legacy: ["he3d.chordVel": 67], existing: persisted, into: target), 1)
        XCTAssertEqual(target.integer(forKey: "he3d.chordVel"), 67)
    }

    /// Ohne alte Domäne (Neuinstallation) wird nur die Marke gesetzt.
    func test_noLegacyDomain_marksDone() {
        XCTAssertEqual(LegacyDefaultsMigration.migrate(legacy: nil, existing: persisted, into: target), 0)
        XCTAssertTrue(target.bool(forKey: LegacyDefaultsMigration.doneKey))
    }

    /// Neuinstallation: eigener Synth, sonst sind die Kanalzüge ausgegraut.
    func test_defaultOutputIsInternalSynth() {
        XCTAssertEqual(AudioConfig().outputMode, .internalAudio)
    }
}
