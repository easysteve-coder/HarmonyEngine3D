import XCTest
import HarmonyShared
@testable import HarmonyAuthoring

// MARK: – Explore-Netze als HarmonyMaps (R8-1c)
//
// Abnahme laut Codex-Plan (Stephan: Kanten neu aufbauen):
//   – Akkord-IDs und geordnete MIDI-Noten = Legacy-Parser
//   – jede Karte besteht den unveränderten Validator ohne Fehler
//   – kein Akkord ohne Kante; beabsichtigte Übergänge navigierbar
//   – die gebündelten Karten sind genau das Ergebnis des Generators
//
// Neu erzeugen: `HE3D_REGENERATE_EXPLORE_MAPS=1 swift test --filter ExploreNetworkConversion`

final class ExploreNetworkConversionTests: XCTestCase {

    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let legacyDir = repo.appendingPathComponent("Tests/HarmonyAuthoringTests/LegacyNetworks")
    static let mapsDir   = repo.appendingPathComponent("Sources/HarmonyShared/Resources/maps")

    static func legacy(_ file: String) throws -> ChordNetwork {
        let text = try String(contentsOf: legacyDir.appendingPathComponent("\(file).txt"), encoding: .utf8)
        return NetworkParser.parse(text)
    }

    static func generate(_ e: ExploreNetworkCatalog.Entry) throws -> HarmonyMap {
        try ExploreNetworkConversion.map(id: e.mapID, name: e.name,
                                         chords: legacy(e.legacyFile).chords, intents: e.intents)
    }

    func test_regenerateOrMatchBundledMaps() throws {
        let regenerate = ProcessInfo.processInfo.environment["HE3D_REGENERATE_EXPLORE_MAPS"] == "1"
        for e in ExploreNetworkCatalog.entries {
            let data = try HarmonyMapCodec.encode(Self.generate(e))
            let url = Self.mapsDir.appendingPathComponent("\(e.mapID).json")
            if regenerate {
                try data.write(to: url, options: .atomic)
            } else {
                XCTAssertEqual(try Data(contentsOf: url), data,
                               "\(e.mapID).json weicht vom Generator ab — neu erzeugen")
            }
        }
    }

    func test_everyMap_keepsTheLegacyChordsAndVoicings() throws {
        for e in ExploreNetworkCatalog.entries {
            let map = try Self.generate(e)
            let old = try Self.legacy(e.legacyFile).chords
            XCTAssertEqual(map.nodes.map(\.id), old.map(\.name), e.mapID)
            XCTAssertEqual(map.nodes.map(\.midiNotes), old.map(\.midiNotes), e.mapID)
        }
    }

    func test_everyMap_passesTheValidatorWithoutErrorsOrIsolatedChords() throws {
        for e in ExploreNetworkCatalog.entries {
            let result = HarmonyMapValidator.validate(try Self.generate(e))
            XCTAssertTrue(result.errors.isEmpty, "\(e.mapID): \(result.errors.map { "\($0.code) \($0.objectPath)" })")
            for w in result.issues where w.severity == .warning {
                XCTFail("\(e.mapID): Warnung \(w.code) \(w.objectPath)")
            }
        }
    }

    func test_intendedTransitions_areNavigable() throws {
        for e in ExploreNetworkCatalog.entries {
            let map = try Self.generate(e)
            let net = HarmonyMapLoader.toChordNetwork(map, layer: ExploreNetworkConversion.layerID)
            let steps = Set(net.edges.map { "\($0.source)→\($0.target)" })
            for (a, b) in e.expected {
                XCTAssertTrue(steps.contains("\(a)→\(b)"), "\(e.mapID): \(a) → \(b) fehlt")
            }
        }
    }

    /// Codex-Review R8-1c: die Codex-Treppe ist die einzige Bewegung —
    /// jede Station hat genau einen Ausgang, den nächsten Schritt.
    func test_harmonyCodex_stationsHaveOnlyTheirNextStep() throws {
        let e = ExploreNetworkCatalog.entries.first { $0.mapID == "explore-harmony-codex" }!
        let net = HarmonyMapLoader.toChordNetwork(try Self.generate(e), layer: ExploreNetworkConversion.layerID)
        let s = ExploreNetworkCatalog.codexStations
        for (i, a) in s.enumerated() {
            XCTAssertEqual(net.edges.filter { $0.source == a }.map(\.target), [s[(i + 1) % s.count]], a)
        }
    }

    /// Modal: keine dominantische Auflösung (Katalog-Vorgabe).
    func test_modal_hasNoDominantResolution() throws {
        let e = ExploreNetworkCatalog.entries.first { $0.mapID == "explore-modal" }!
        let map = try Self.generate(e)
        XCTAssertFalse(map.edges.contains { $0.relationTypes.contains(.vToI) || $0.relationTypes.contains(.tritSubst) })
    }

    // MARK: – Regeln

    func test_spelling_coversLegacyNames() {
        XCTAssertEqual(ExploreNetworkConversion.spell("F#m7b5")?.pitchClass, 6)
        XCTAssertEqual(ExploreNetworkConversion.spell("F#m7b5")?.type, .m7b5)
        XCTAssertEqual(ExploreNetworkConversion.spell("Fism")?.pitchClass, 6)
        XCTAssertEqual(ExploreNetworkConversion.spell("Fism")?.type, .min)
        XCTAssertEqual(ExploreNetworkConversion.spell("Ebmaj")?.type, .maj)
        XCTAssertEqual(ExploreNetworkConversion.spell("Bb7")?.pitchClass, 10)
        XCTAssertEqual(ExploreNetworkConversion.spell("C7s5")?.type, .aug7)
        XCTAssertEqual(ExploreNetworkConversion.spell("DmMaj7")?.type, .mMaj7)
        XCTAssertNil(ExploreNetworkConversion.spell("Hm7"))
    }

    func test_rules_typeTheClassicMoves() throws {
        let chords = [ChordData(name: "Dm7", midiNotes: [62, 65, 69, 72]),
                      ChordData(name: "G7", midiNotes: [67, 71, 74, 77]),
                      ChordData(name: "Cmaj7", midiNotes: [60, 64, 67, 71]),
                      ChordData(name: "Db7", midiNotes: [61, 65, 68, 71]),
                      ChordData(name: "Am7", midiNotes: [69, 72, 76, 79])]
        let map = try ExploreNetworkConversion.map(id: "t", name: "t", chords: chords, intents: [])
        func types(_ a: String, _ b: String) -> [RelationType] {
            map.edges.first { $0.source == a && $0.target == b }?.relationTypes ?? []
        }
        XCTAssertTrue(types("Dm7", "G7").contains(.iiToV))
        XCTAssertTrue(types("G7", "Cmaj7").contains(.vToI))
        XCTAssertTrue(types("Db7", "Cmaj7").contains(.tritSubst))
        XCTAssertTrue(types("Cmaj7", "Am7").contains(.relMajMin))
        XCTAssertNotNil(map.edges.first { $0.source == "Cmaj7" && $0.target == "Am7" && !$0.directed },
                        "Parallele ist ungerichtet")
        XCTAssertNil(map.edges.first { $0.source == "Cmaj7" && $0.target == "G7" && $0.relationTypes.contains(.vToI) },
                     "I → V ist keine Auflösung")
    }

    func test_curated_onlyWhereNoRuleTypesTheStep() throws {
        let chords = [ChordData(name: "G7", midiNotes: [67, 71, 74, 77]),
                      ChordData(name: "C7", midiNotes: [60, 64, 67, 70])]
        let map = try ExploreNetworkConversion.map(id: "t", name: "t", chords: chords,
                                                   intents: [.step("G7", "C7"), .step("C7", "G7")])
        let gc = map.edges.first { $0.source == "G7" && $0.target == "C7" }!
        let cg = map.edges.first { $0.source == "C7" && $0.target == "G7" }!
        XCTAssertFalse(gc.relationTypes.contains(.curated), "V-I trägt den Schritt schon")
        XCTAssertTrue(cg.relationTypes.contains(.curated))
    }

    func test_intentOnUnknownChord_isAnError() {
        XCTAssertThrowsError(try ExploreNetworkConversion.map(
            id: "t", name: "t", chords: [ChordData(name: "C", midiNotes: [60, 64, 67])],
            intents: [.step("C", "X")]))
    }
}
