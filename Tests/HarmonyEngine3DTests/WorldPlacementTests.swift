import XCTest
import simd
@testable import HarmonyEngine3D
import HarmonyShared
import HarmonyAuthoring

// MARK: – WorldPlacement (R8-1b)
//
// Die Aufstellungen sind reine Funktionen. Knotenbaum und Prüfsumme deckt
// SceneSnapshotTests ab; hier, was der Schnappschuss nicht sieht: Kamera-
// Reset, fehlende Akkorde, leerer Layer.

final class WorldPlacementTests: XCTestCase {

    func test_statusQuo_placesTheTriangleThePortalAndTheCamera() {
        let def = NetworkParser.definitions.first { $0.filename == "network_statusquo" }!
        let p = CuratedLayouts.statusQuo(chords: NetworkParser.load(index: def.index).chords)
        XCTAssertEqual(p.chords.map(\.key), ["chord_curated_A", "chord_curated_D", "chord_curated_E", "chord_curated_G"])
        XCTAssertEqual(p.portals.map(\.bassNote), [45])
        XCTAssertEqual(p.cameraReset, simd_float3(0, 20, 140))
        XCTAssertNotNil(p.banner)
    }

    func test_statusQuo_skipsChordsMissingFromTheNetwork() {
        let p = CuratedLayouts.statusQuo(chords: [ChordData(name: "A", midiNotes: [57, 61, 64])])
        XCTAssertEqual(p.chords.map(\.key), ["chord_curated_A"])
        XCTAssertEqual(p.portals.count, 1, "Portal hängt nicht an einem Akkord")
    }

    func test_harmonyCodex_hasTwentyFourChordsOnTheCircleAndTwelvePortals() {
        let def = NetworkParser.definitions.first { $0.filename == "network_harmony_codex" }!
        let p = CuratedLayouts.harmonyCodex(chords: NetworkParser.load(index: def.index).chords)
        XCTAssertEqual(p.chords.count, 24)
        XCTAssertEqual(p.portals.count, 12)
        for c in p.chords {
            XCTAssertEqual(simd_length(simd_float2(c.position.x, c.position.z)), 1000, accuracy: 0.01)
        }
        XCTAssertEqual(p.cameraReset, simd_float3(1150, 0, 120))
    }

    func test_harmonyWeb_emptyLayerPlacesNothing() {
        let map = HarmonyMapLoader.load(named: "harmony-web-c-diatonic")!
        XCTAssertNil(CuratedLayouts.harmonyWeb(map: map, layer: "gibt-es-nicht"))
        let web = CuratedLayouts.harmonyWeb(map: map, layer: "functional")!
        XCTAssertEqual(web.placement.cameraReset,
                       CuratedLayouts.cameraPosition(forAnchors: web.placement.chords.map(\.position)))
    }

    func test_placements_areDeterministic() {
        let chords = NetworkParser.load(index: 12).chords
        let a = CuratedLayouts.harmonyCodex(chords: chords), b = CuratedLayouts.harmonyCodex(chords: chords)
        XCTAssertEqual(a.chords.map(\.position), b.chords.map(\.position))
        XCTAssertEqual(a.portals.map(\.rngSeed), b.portals.map(\.rngSeed))
    }

    /// Codex-Review R8-1c: mit der echten Kreisaufstellung und der
    /// Standardreichweite (chordTrigger 100 × 15) fährt der Autopilot die
    /// Treppe Station für Station — bei jedem Seed, über zwei Runden.
    func test_harmonyCodex_autopilotWalksTheStaircase() {
        let def = NetworkParser.definitions.first { $0.filename == "network_harmony_codex" }!
        let net = NetworkParser.load(index: def.index)
        let placement = CuratedLayouts.harmonyCodex(chords: net.chords)
        var positions: [String: simd_float3] = [:]
        for c in placement.chords { positions[c.chord.name] = c.position }
        let stations = ExploreNetworkCatalog.codexStations
        for seed in 1...50 {
            var pilot = AutopilotEngine(seed: UInt64(seed))
            var cam = positions[stations[0]]!
            pilot.update(cameraPos: cam, passThruRadius: 20, maxReach: 1500, edges: net.edges, positions: positions)
            var walked: [String] = []
            for _ in 0..<48 {
                pilot.update(cameraPos: cam, passThruRadius: 20, maxReach: 1500, edges: net.edges, positions: positions)
                walked.append(pilot.targetChordName)
                cam = pilot.targetPosition!
            }
            let expected = (1...48).map { stations[$0 % stations.count] }
            XCTAssertEqual(walked, expected, "Seed \(seed)")
        }
    }
}
