import simd
import XCTest
@testable import HarmonyShared

// MARK: – Eingebaute Explore-Netze laden aus HarmonyMaps (R8-1c)
//
// Eine Ladegrenze für App und DesignerKit: `NetworkParser.load(index:)`.
// Ein stiller Demo-Fallback muss hier auffallen.

final class ExploreMapLoadingTests: XCTestCase {

    private var builtins: [NetworkDefinition] { NetworkParser.definitions.filter { $0.fileURL == nil } }

    func test_everyBuiltinNetwork_loadsItsMapNotTheDemo() throws {
        XCTAssertEqual(builtins.count, 13)
        let demo = NetworkParser.demo()
        for def in builtins {
            let map = try XCTUnwrap(NetworkParser.builtinMap(for: def), "\(def.name): Karte fehlt oder ungültig")
            XCTAssertEqual(map.schemaVersion, "1.1")
            let net = NetworkParser.load(index: def.index)
            XCTAssertEqual(net.chords.map(\.name), map.nodes.map(\.id), def.name)
            XCTAssertEqual(net.chords.map(\.midiNotes), map.nodes.map(\.midiNotes), def.name)
            XCTAssertNotEqual(net.chords.map(\.name), demo.chords.map(\.name), "\(def.name): Demo-Fallback")
            XCTAssertFalse(net.edges.isEmpty, def.name)
        }
    }

    /// Codex-Review R8-1c: gültige Karte, aber falsch zugeordnet → kein
    /// stilles leeres Netz, sondern Ablehnung (→ Fallback mit Diagnose).
    func test_wrongIDLayerOrEmptyProjection_isRejected() throws {
        let def = NetworkParser.definitions[0]
        let map = try XCTUnwrap(NetworkParser.builtinMap(for: def))
        XCTAssertNotNil(NetworkParser.exploreNetwork(from: map, expectedID: def.mapID!))
        XCTAssertNil(NetworkParser.exploreNetwork(from: map, expectedID: "explore-andere"))
        let renamed = HarmonyMap(
            schemaVersion: map.schemaVersion, id: map.id, name: map.name,
            layers: map.layers.map { HarmonyLayer(id: "other", name: $0.name, relationTypes: $0.relationTypes) },
            nodes: map.nodes,
            edges: map.edges.map { HarmonyEdge(id: $0.id, source: $0.source, target: $0.target,
                                               relationTypes: $0.relationTypes, directed: $0.directed,
                                               layers: ["other"], weight: $0.weight) })
        XCTAssertTrue(HarmonyMapValidator.validate(renamed).isAcceptable, "die Probe ist eine gültige Karte")
        XCTAssertNil(NetworkParser.exploreNetwork(from: renamed, expectedID: def.mapID!))
    }

    func test_catalogOrderAndLegacyKeys_stayStable() {
        // networkIndex in UserDefaults und Designer-Layouts hängen daran.
        XCTAssertEqual(builtins.map(\.filename), [
            "network", "network_quinten", "network_diatonisch", "network_blues", "network_modal",
            "network_romantic", "network_harmonic_minor", "network_wholetone", "network_statusquo",
            "network_coltrane", "network_bach", "network_steven_wilson", "network_harmony_codex"])
        XCTAssertEqual(builtins.filter(\.isCurated).map(\.filename), ["network_statusquo", "network_harmony_codex"])
    }

    func test_curatedRelation_isNeutralInTheMagnetField() {
        XCTAssertEqual(HarmonicMagnetPreview.fieldKind(for: [.curated]), .generic)
        XCTAssertEqual(HarmonicMagnetPreview.fieldKind(for: [.curated, .vToI]), .dominantResolution)
    }

    func test_schema10Map_mustNotUse11Features() {
        let node = HarmonyNode(id: "Caug", root: 60, type: .aug, function: .ambiguous, midiNotes: [60, 64, 68])
        let other = HarmonyNode(id: "C", root: 60, type: .maj, function: .tonic, midiNotes: [60, 64, 67])
        let edge = HarmonyEdge(id: "e", source: "Caug", target: "C", relationTypes: [.curated],
                               directed: true, layers: ["l"])
        let layer = HarmonyLayer(id: "l", name: "l", relationTypes: [.curated])
        let v10 = HarmonyMap(schemaVersion: "1.0", id: "m", name: "m", layers: [layer], nodes: [node, other], edges: [edge])
        let v11 = HarmonyMap(schemaVersion: "1.1", id: "m", name: "m", layers: [layer], nodes: [node, other], edges: [edge])
        XCTAssertEqual(HarmonyMapValidator.validate(v10).errors.filter { $0.code == "schema11FeatureIn10" }.count, 3)
        XCTAssertTrue(HarmonyMapValidator.validate(v11).errors.isEmpty)
    }
}

// MARK: – Autopilot auf den neuen Kanten (R8-1c)

final class ExploreMapAutopilotTests: XCTestCase {

    /// Blues: vom V7 (G7) aus wählt der Autopilot genau die Nachbarn der
    /// Karte — V-I (C7), Turnaround V→IV (F7), Quinte auf (D7) und die
    /// Tritonus-Auflösung (Gb7) — und keinen anderen Akkord.
    func test_bluesFromG7_choosesOnlyMapNeighbours() throws {
        let def = try XCTUnwrap(NetworkParser.definitions.first { $0.filename == "network_blues" })
        let net = NetworkParser.load(index: def.index)
        var positions: [String: simd_float3] = [:]
        for (i, c) in net.chords.enumerated() {
            let a = Float(i) / Float(net.chords.count) * 2 * .pi
            positions[c.name] = simd_float3(100 * cos(a), 0, 100 * sin(a))
        }
        let g7 = try XCTUnwrap(positions["G7"])
        var seen: [String: Int] = [:]
        for seed in 0..<300 {
            var pilot = AutopilotEngine(seed: UInt64(seed) &+ 1)
            pilot.update(cameraPos: g7, passThruRadius: 5, maxReach: 1000, edges: net.edges, positions: positions)
            pilot.update(cameraPos: g7, passThruRadius: 5, maxReach: 1000, edges: net.edges, positions: positions)
            seen[pilot.targetChordName, default: 0] += 1
        }
        XCTAssertEqual(Set(seen.keys), ["C7", "F7", "D7", "Gb7"], "\(seen)")
        XCTAssertGreaterThan(seen["C7"] ?? 0, seen["Gb7"] ?? 0, "V-I (1.0) wiegt mehr als die Tritonus-Auflösung (0.7)")
    }
}

// MARK: – Parser: Kommentare sind keine Noten (R8-1c)

final class NetworkParserCommentTests: XCTestCase {
    func test_numbersInTrailingComments_areNotNotes() {
        let net = NetworkParser.parse("""
        chord A        69 73 76       # V    A-Dur   (Stufe 5 über D)
        chord F#m7     66 69 73 76    # vi
        # chord X 1 2 3
        neighbor A F#m7 0.8   # Gewicht 0.3 wäre falsch
        """)
        XCTAssertEqual(net.chords.first { $0.name == "A" }?.midiNotes, [69, 73, 76])
        XCTAssertEqual(net.chords.first { $0.name == "F#m7" }?.midiNotes, [66, 69, 73, 76])
        XCTAssertNil(net.chords.first { $0.name == "X" })
        XCTAssertEqual(net.edges.first?.weight, 0.8)
    }
}
