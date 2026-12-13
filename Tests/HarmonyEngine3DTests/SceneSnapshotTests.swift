import XCTest
import SceneKit
import simd
@testable import HarmonyEngine3D
import HarmonyShared

// MARK: – Szenen-Schnappschuss (R8-1)
//
// Nachweis für das Zerlegen von `HarmonyScene`: dieselbe Welt (gleiches Netz,
// gleiche Einstellungen, gleicher Flugweg) ergibt denselben Knotenbaum —
// Namen, Positionen, Geometrie, Materialfarben. Die Prüfsumme wird
// ausgegeben, damit ein Umbau gegen den Stand davor verglichen werden kann.

enum SceneSnapshot {
    static func lines(of scene: SCNScene) -> [String] {
        var out: [String] = []
        func fmt(_ v: Float) -> String { String(format: "%.3f", v) }
        func walk(_ node: SCNNode, path: String) {
            let p = node.position
            var line = "\(path)/\(node.name ?? "-") p=\(fmt(Float(p.x))),\(fmt(Float(p.y))),\(fmt(Float(p.z)))"
            line += " s=\(fmt(Float(node.scale.x))) h=\(node.isHidden)"
            if let g = node.geometry {
                line += " g=\(type(of: g))"
                if let m = g.firstMaterial { line += " m=\(String(describing: m.diffuse.contents ?? "nil"))" }
            }
            out.append(line)
            // Pfad über Namen, nicht Index: die Reihenfolge der Kindknoten
            // folgt der Ladereihenfolge der Chunks (Dictionary) und ist kein
            // Teil der Welt.
            for c in node.childNodes { walk(c, path: "\(path)/\(node.name ?? "-")") }
        }
        walk(scene.rootNode, path: "")
        return out.sorted()
    }

    static func checksum(_ lines: [String]) -> UInt64 {
        var h: UInt64 = 0xcbf29ce484222325
        for byte in lines.joined(separator: "\n").utf8 { h = (h ^ UInt64(byte)) &* 0x100000001b3 }
        return h
    }

    enum World { case explore, networkIndex(Int), harmonyWeb(String, layer: String) }

    /// Baut eine Welt und fliegt einen festen Weg. `.networkIndex` geht über
    /// den echten Netzwechsel-Befehl (Sonderaufstellungen Status Quo/Codex).
    static func build(_ world: World = .explore) -> SCNScene {
        let scene: HarmonyScene
        switch world {
        case .explore:
            scene = HarmonyScene(network: NetworkParser.load(index: 0))
        case .networkIndex(let idx):
            scene = HarmonyScene(network: NetworkParser.load(index: 0))
            let def = NetworkParser.definitions[idx]
            scene.submitFromOutside(.switchNetwork(NetworkParser.load(index: idx),
                                                   isCurated: def.isCurated, filename: def.filename))
        case .harmonyWeb(let name, let layer):
            let map = HarmonyMapLoader.load(named: name)!
            scene = HarmonyScene(network: HarmonyMapLoader.toChordNetwork(map, layer: layer),
                                 harmonyMap: map, layer: layer)
        }
        for step in 0..<20 {
            scene.beginFrame()
            scene.advanceFrame(cameraPosition: simd_float3(0, 0, Float(-step) * 6), deltaTime: 1.0 / 60.0)
        }
        return scene
    }
}

final class SceneSnapshotTests: XCTestCase {

    func test_sameWorld_buildsTheSameNodeTree() {
        let a = SceneSnapshot.lines(of: SceneSnapshot.build())
        let b = SceneSnapshot.lines(of: SceneSnapshot.build())
        print("[R8-1 SNAPSHOT] Knoten \(a.count) Prüfsumme \(String(SceneSnapshot.checksum(a), radix: 16))")
        XCTAssertGreaterThan(a.count, 50)
        let onlyA = Set(a).subtracting(b), onlyB = Set(b).subtracting(a)
        for l in onlyA.sorted().prefix(5) { print("[R8-1 DIFF] A: \(l)") }
        for l in onlyB.sorted().prefix(5) { print("[R8-1 DIFF] B: \(l)") }
        XCTAssertEqual(a, b)
    }

    /// Sonderaufstellungen und HarmonyWeb: Prüfsumme je Welt ausgeben
    /// (Vergleich vor/nach Umbau R8-1b) und innerhalb des Prozesses stabil.
    func test_curatedAndWebWorlds_buildTheSameNodeTree() {
        let worlds: [(String, SceneSnapshot.World, String)] = [
            ("statusquo", .networkIndex(8), "chord_curated_"), ("codex", .networkIndex(12), "chord_codex_"),
            ("web-diatonic", .harmonyWeb("harmony-web-c-diatonic", layer: "functional"), "chord_json_")
        ]
        for (label, w, marker) in worlds {
            let a = SceneSnapshot.lines(of: SceneSnapshot.build(w))
            XCTAssertTrue(a.contains { $0.contains(marker) }, "\(label): Aufstellung nicht gebaut")
            let b = SceneSnapshot.lines(of: SceneSnapshot.build(w))
            print("[R8-1 SNAPSHOT \(label)] Knoten \(a.count) Prüfsumme \(String(SceneSnapshot.checksum(a), radix: 16))")
            XCTAssertEqual(a, b, label)
        }
    }
}

// MARK: – Ladereihenfolge unabhängig von der Hash-Reihenfolge (R8-1)
//
// Der Szenen-Schnappschuss oben vergleicht nur innerhalb eines Prozesses (dort
// ist die Hash-Reihenfolge gleich). Zwischen zwei App-Starts wich die Welt ab,
// weil gleich weit entfernte Chunks in `Set`-Reihenfolge geladen wurden. Hier:
// jede Eingabereihenfolge ergibt dieselbe Ladereihenfolge.

final class ChunkLoadOrderTests: XCTestCase {
    func test_sortedByDistance_isIndependentOfInputOrder() {
        let logic = ChunkLogic(chunkSize: 160.0, loadRadius: 3)
        let center = ChunkCoord(x: 0, y: 0, z: -1)
        let coords = Array(logic.neededChunkCoords(around: center))
        let reference = logic.sortedByDistance(from: center, coords: coords)
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<50 {
            XCTAssertEqual(logic.sortedByDistance(from: center, coords: coords.shuffled(using: &rng)), reference)
        }
        XCTAssertEqual(reference.first, center, "nächster zuerst")
    }
}

