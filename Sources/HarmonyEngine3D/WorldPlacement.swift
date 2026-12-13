import Foundation
import simd
import HarmonyShared

// MARK: – WorldPlacement (R8-1b)
//
// Feste Aufstellungen der Welt als reine Daten: welche Akkorde, Bass-Portale
// und welches Banner wo stehen, und wohin die Kamera springt. Die Funktionen
// hier sind SceneKit-frei und deterministisch (gleiche Eingabe → gleiche
// Aufstellung); `HarmonyScene.apply(_:at:)` baut daraus die Knoten.
//
// Drei Aufstellungen:
//   – Status Quo („In Search of the Fourth Chord“, 2007): Dreieck + ferner ♭VII
//   – Harmony Codex (Steven Wilson, 2023): 24 Akkorde auf einem Kreis
//   – HarmonyWeb: Knoten einer HarmonyMap an semantischen 3D-Ankern

struct WorldPlacement {
    struct Chord {
        let key: String          // eindeutiger Knotenname
        let chord: ChordData
        let position: simd_float3
    }

    struct Portal {
        let key: String
        let bassNote: Int
        let position: simd_float3
        let rngSeed: UInt64      // Erscheinung des Portals (makeBassPortalNode)
    }

    /// Schriftzug am Horizont, dreht sich zur Kamera und pulsiert.
    struct Banner {
        let text: String
        let fontSize: CGFloat
        let extrusion: CGFloat
        let flatness: CGFloat
        let chamfer: CGFloat
        let diffuseRGB: SIMD3<Double>
        let emissionRGB: SIMD3<Double>
        let position: simd_float3
        let fallbackHalfWidth: CGFloat   // falls die Textgeometrie keine Breite meldet
        let pulseFrom: Double
        let pulseTo: Double
        let pulseDuration: Double
    }

    var chords: [Chord] = []
    var portals: [Portal] = []
    var banner: Banner? = nil
    var cameraReset: simd_float3? = nil
}

enum CuratedLayouts {

    // MARK: – Status Quo 🤘

    /// Gleichseitiges Dreieck (Seite 140, Zentroid bei z ≈ −100), der vierte
    /// Akkord weit draußen; ein Bass-Portal A2 in der Mitte.
    static func statusQuo(chords: [ChordData]) -> WorldPlacement {
        let layout: [(name: String, pos: simd_float3)] = [
            ("A", simd_float3(  0,   0,   -39)),  // I   – Apex (näher)
            ("D", simd_float3(-70,   0,  -160)),  // IV  – Basis links
            ("E", simd_float3( 70,   0,  -160)),  // V   – Basis rechts
            ("G", simd_float3(  0, 400, -9000)),  // ♭VII – irgendwo da draußen im Universum
        ]
        var p = WorldPlacement()
        for item in layout {
            guard let chord = chords.first(where: { $0.name == item.name }) else { continue }
            p.chords.append(.init(key: "chord_curated_\(item.name)", chord: chord, position: item.pos))
        }
        p.portals.append(.init(key: "portal_curated_sq", bassNote: 45,
                               position: simd_float3(0, -15, -100),
                               rngSeed: 0x5354_4154_5553_5155))   // "STATUSQU"
        p.banner = .init(text: "Search the fourth chord!", fontSize: 300, extrusion: 5,
                         flatness: 0.2, chamfer: 1.5,
                         diffuseRGB: SIMD3(1.0, 0.88, 0.30), emissionRGB: SIMD3(1.0, 0.78, 0.10),
                         position: simd_float3(0, 0, -2000), fallbackHalfWidth: 1403,
                         pulseFrom: 0.50, pulseTo: 1.0, pulseDuration: 2.2)
        p.cameraReset = simd_float3(0, 20, 140)
        return p
    }

    // MARK: – Harmony Codex 🪜

    /// 24 Akkorde auf einem flachen Kreis (Radius 1000, y = 0; Abstand ≈ 262).
    /// Bass-Portal an jedem Dur-Akkord (gerader Index), etwas tiefer.
    ///   i=0 (E): 0° x=+1000 · i=6 (Cis): 90° z=−1000 · i=12 (Bb): 180° · i=18 (G): 270°
    static func harmonyCodex(chords: [ChordData]) -> WorldPlacement {
        let sequence = ["E","Em","B","Bm","Fis","Fism","Cis","Cism",
                        "Ab","Abm","Eb","Ebm","Bb","Bbm","F","Fm",
                        "C","Cm","G","Gm","D","Dm","A","Am"]
        let n = sequence.count
        let radius: Float = 1000
        var p = WorldPlacement()
        for (i, name) in sequence.enumerated() {
            guard let chord = chords.first(where: { $0.name == name }) else { continue }
            let angle = Float(i) / Float(n) * 2 * .pi
            let x =  radius * cos(angle)
            let z = -radius * sin(angle)   // SceneKit: −Z vorwärts
            p.chords.append(.init(key: "chord_codex_\(name)", chord: chord, position: simd_float3(x, 0, z)))
            if i % 2 == 0 {
                let pc = ((chord.midiNotes[0] % 12) + 12) % 12
                p.portals.append(.init(key: "portal_codex_\(name)", bassNote: 36 + pc,
                                       position: simd_float3(x, -18, z),
                                       rngSeed: UInt64(0xC0DE_C0DE) &+ UInt64(i)))
            }
        }
        p.banner = .init(text: "∞  The Infinite Staircase", fontSize: 1000, extrusion: 15,
                         flatness: 0.3, chamfer: 5,
                         diffuseRGB: SIMD3(0.85, 0.95, 1.0), emissionRGB: SIMD3(0.6, 0.85, 1.0),
                         position: simd_float3(0, 0, -8000), fallbackHalfWidth: 6875,
                         pulseFrom: 0.3, pulseTo: 0.85, pulseDuration: 3.0)
        p.cameraReset = simd_float3(1150, 0, 120)
        return p
    }

    // MARK: – HarmonyWeb 🌐

    struct WebResult {
        let placement: WorldPlacement
        let explicitLayoutCount: Int
        let skippedCount: Int
    }

    /// Nur im aktiven Layer erreichbare Knoten (Phase 3.9.3b). Position:
    /// `layout3D` gewinnt, sonst semantischer Fallback (SemanticHarmonyLayout).
    /// Kamera: Bounding-Box über alle Anker. `nil`, wenn der Layer leer ist.
    static func harmonyWeb(map: HarmonyMap, layer: String) -> WebResult? {
        let activeIDs = map.activeNodeIDs(in: layer)
        let nodes = map.nodes.filter { activeIDs.contains($0.id) }
        guard !nodes.isEmpty else { return nil }
        var p = WorldPlacement()
        var explicit = 0
        for node in nodes {
            if SemanticHarmonyLayout.usesExplicitLayout(node) { explicit += 1 }
            p.chords.append(.init(key: "chord_json_\(node.id)",
                                  chord: ChordData(name: node.id, midiNotes: node.midiNotes),
                                  position: SemanticHarmonyLayout.position(for: node)))
        }
        p.cameraReset = cameraPosition(forAnchors: p.chords.map(\.position))
        return WebResult(placement: p, explicitLayoutCount: explicit,
                         skippedCount: map.nodes.count - nodes.count)
    }

    /// Einfache Bounding-Box-Kamera (Phase 4.1a). Die Kamera behält nach dem
    /// Reset die Identitäts-Orientierung (Blick entlang −Z); zentriert über die
    /// Anker und weicht in Z proportional zur Spannweite zurück.
    static func cameraPosition(forAnchors anchors: [simd_float3]) -> simd_float3 {
        guard var minV = anchors.first else { return simd_float3(0, 30, 240) }
        var maxV = minV
        for a in anchors {
            minV = simd_min(minV, a)
            maxV = simd_max(maxV, a)
        }
        let center = (minV + maxV) * 0.5
        let span   = max(maxV.x - minV.x, maxV.z - minV.z, 40)   // Mindestspanne bei wenigen Nodes
        let margin = span * 0.75 + 60
        return simd_float3(center.x, center.y + 30, maxV.z + margin)
    }
}
