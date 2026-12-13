import XCTest
import SceneKit
import simd
@testable import HarmonyEngine3D
import HarmonyShared

// MARK: – Klangkugel-Pilot (Teamübergabe 21.11.2026)
//
// Abnahme laut Übergabe: Cmaj7 und Cm7 nebeneinander — Ringhöhen und
// Tonfarben, Labeländerung zur Laufzeit, Anschluss `sphere` für Glow.
// Bilder: `HE3D_SOUNDSPHERE_PREVIEW=<Verzeichnis>` schreibt Renderings
// (vorn, seitlich, oben).

final class SoundSphereDesignTests: XCTestCase {

    func test_rootPitchClass_readsEnglishAndGermanNames() {
        let cases: [(String, Int?)] = [("Cmaj7", 0), ("Cm7", 0), ("C#m7", 1), ("Fism", 6), ("Cis", 1),
                                       ("Ebmaj7", 3), ("Es", 3), ("As", 8), ("Asus4", 9), ("Bb7", 10),
                                       ("Bm7b5", 11), ("H", 11), ("Des", 1), ("Esus2", 4), ("X", nil)]
        for (name, pc) in cases { XCTAssertEqual(SoundSphereDesign.rootPitchClass(name), pc, name) }
    }

    func test_colorsFollowTheHandoverTable() {
        XCTAssertEqual(SoundSphereDesign.hullColor(name: "Cmaj7", midiNotes: [60]), SoundSphereDesign.rgb(0x51C8EE))
        XCTAssertEqual(SoundSphereDesign.pitchClassColors[4], SoundSphereDesign.rgb(0xDF6AC1), "E magenta")
        XCTAssertEqual(SoundSphereDesign.pitchClassColors[11], SoundSphereDesign.rgb(0xDB527F), "H rubin")
        XCTAssertEqual(SoundSphereDesign.pitchClassColors[3], SoundSphereDesign.rgb(0x80BC68), "Es blattgrün")
        XCTAssertEqual(SoundSphereDesign.pitchClassColors[10], SoundSphereDesign.rgb(0x51AA7D), "B jade")
    }

    func test_cmaj7AndCm7_differInRingHeightsAndAccents() {
        let maj = SoundSphereDesign.rings(name: "Cmaj7", midiNotes: [60, 64, 67, 71])
        let min = SoundSphereDesign.rings(name: "Cm7", midiNotes: [60, 63, 67, 70])
        XCTAssertEqual(maj.count, 4); XCTAssertEqual(min.count, 4)
        XCTAssertEqual(maj.filter(\.isAccent).map(\.note), [64, 71], "Terz und Septime")
        XCTAssertEqual(min.filter(\.isAccent).map(\.note), [63, 70])
        XCTAssertLessThan(min[1].y, maj[1].y, "Es liegt tiefer als E")
        XCTAssertLessThan(min[3].y, maj[3].y, "B liegt tiefer als H")
        XCTAssertEqual(maj[0].y, min[0].y, "gleicher Grundton, gleiche Höhe")
        // Oktave zählt: dieselbe Tonklasse eine Oktave tiefer liegt tiefer.
        let low = SoundSphereDesign.rings(name: "C", midiNotes: [48])
        XCTAssertLessThan(low[0].y, maj[0].y)
    }

    func test_phase_isStablePerName() {
        XCTAssertEqual(SoundSphereDesign.phase(for: "chord_1_2_3"), SoundSphereDesign.phase(for: "chord_1_2_3"))
        XCTAssertNotEqual(SoundSphereDesign.phase(for: "chord_1_2_3"), SoundSphereDesign.phase(for: "chord_1_2_4"))
        XCTAssert((0..<8).contains(SoundSphereDesign.phase(for: "x")))
    }
}

final class SoundSphereNodeTests: XCTestCase {

    private let scene = HarmonyScene(network: NetworkParser.load(index: 0))
    private let cmaj7 = ChordData(name: "Cmaj7", midiNotes: [60, 64, 67, 71])
    private let cm7   = ChordData(name: "Cm7",   midiNotes: [60, 63, 67, 70])

    func test_structure_keepsTheSphereContractAndBuildsRingsAndLabel() throws {
        let node = scene.makeSoundSphereNode(chord: cmaj7, visR: 31, phaseKey: "a")
        let sphere = try XCTUnwrap(node.childNode(withName: "sphere", recursively: false))
        XCTAssertNotNil(sphere.geometry?.firstMaterial?.diffuse.contents as? NSColor, "Glow-Anschluss")
        XCTAssertNotNil(node.childNode(withName: "fog", recursively: false)?.animationPlayer(forKey: "fogSwing"))
        let facing = try XCTUnwrap(node.childNode(withName: "facing", recursively: false))
        XCTAssertTrue(facing.constraints?.first is SCNBillboardConstraint)
        let motion = try XCTUnwrap(facing.childNode(withName: "motion", recursively: false))
        XCTAssertEqual(motion.childNodes.compactMap(\.name).sorted(), ["ring_60", "ring_64", "ring_67", "ring_71"])
        let label = try XCTUnwrap(facing.childNode(withName: "label", recursively: false))
        XCTAssertEqual(label.position.y, 31 * 0.36, accuracy: 0.001)
        XCTAssertEqual((label.childNode(withName: "title", recursively: false)?.geometry as? SCNText)?.string as? String, "Cmaj7")
    }

    func test_labelChange_updatesTheSameNodeAndRecenters() throws {
        let node = scene.makeSoundSphereNode(chord: cmaj7, visR: 31, phaseKey: "a")
        let label = try XCTUnwrap(node.childNode(withName: "label", recursively: true))
        let before = try XCTUnwrap(label.childNode(withName: "title", recursively: false)).pivot.m41
        scene.setSoundSphereLabel(label, title: "C7", category: "AKKORD", visR: 31)
        let title = try XCTUnwrap(label.childNode(withName: "title", recursively: false))
        XCTAssertEqual((title.geometry as? SCNText)?.string as? String, "C7")
        XCTAssertNotEqual(title.pivot.m41, before, "neu zentriert (kürzerer Text)")
        XCTAssertEqual(label.childNodes.count, 2)
    }

    func test_voicingChange_rebuildsRings() throws {
        let node = scene.makeSoundSphereNode(chord: cmaj7, visR: 31, phaseKey: "a")
        let motion = try XCTUnwrap(node.childNode(withName: "motion", recursively: true))
        scene.buildSoundSphereRings(into: motion, chord: cm7, visR: 31)
        XCTAssertEqual(motion.childNodes.compactMap(\.name).sorted(), ["ring_60", "ring_63", "ring_67", "ring_70"])
    }

    /// Glow-Anschluss: die Effekte setzen nur `emission` von `sphere`
    /// (wie setChordHighlighted/setChordApproachGlow). Das muss im Bild heller werden.
    func test_glowViaEmission_brightensTheRenderedHull() throws {
        func meanBrightness(emissionAlpha: CGFloat) throws -> Double {
            let node = scene.makeSoundSphereNode(chord: cmaj7, visR: 31, phaseKey: "g")
            let mat = try XCTUnwrap(node.childNode(withName: "sphere", recursively: false)?.geometry?.firstMaterial)
            let col = try XCTUnwrap(mat.diffuse.contents as? NSColor)
            mat.emission.contents = col.withAlphaComponent(emissionAlpha)
            node.childNode(withName: "facing", recursively: false)?.isHidden = true
            node.childNode(withName: "fog", recursively: false)?.isHidden = true
            let s = SCNScene(); s.background.contents = NSColor.black; s.rootNode.addChildNode(node)
            let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zFar = 1000
            cam.position = SCNVector3(0, 0, 90); s.rootNode.addChildNode(cam)
            let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
            r.scene = s; r.pointOfView = cam
            let img = r.snapshot(atTime: 0, with: CGSize(width: 64, height: 64), antialiasingMode: .none)
            let rep = try XCTUnwrap(img.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            var sum = 0.0
            for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
                sum += Double(rep.colorAt(x: x, y: y)?.brightnessComponent ?? 0)
            } }
            return sum / Double(rep.pixelsHigh * rep.pixelsWide)
        }
        let rest = try meanBrightness(emissionAlpha: 0.22)
        let lit = try meanBrightness(emissionAlpha: 0.95)
        XCTAssertGreaterThan(rest, 0.01, "Hülle sichtbar")
        XCTAssertGreaterThan(lit, rest * 1.15, "Glow sichtbar heller (\(rest) → \(lit))")
    }

    /// Bilder für die gestalterische Abnahme (nur mit Umgebungsvariable).
    func test_renderPreview_cmaj7AndCm7_fromThreeDirections() throws {
        guard let dir = ProcessInfo.processInfo.environment["HE3D_SOUNDSPHERE_PREVIEW"] else {
            throw XCTSkip("HE3D_SOUNDSPHERE_PREVIEW nicht gesetzt")
        }
        let preview = SCNScene()
        preview.background.contents = NSColor.black
        let a = scene.makeSoundSphereNode(chord: cmaj7, visR: 31, phaseKey: "chord_a")
        a.position = SCNVector3(-36, 0, 0)
        let b = scene.makeSoundSphereNode(chord: cm7, visR: 31, phaseKey: "chord_b")
        b.position = SCNVector3(36, 0, 0)
        preview.rootNode.addChildNode(a); preview.rootNode.addChildNode(b)

        let camera = SCNNode(); camera.camera = SCNCamera()
        // Wie die App (HarmonyScene+Setup): kein HDR, kein Bloom.
        camera.camera?.zNear = 1; camera.camera?.zFar = 4000
        preview.rootNode.addChildNode(camera)

        let renderer = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        renderer.scene = preview
        renderer.pointOfView = camera
        let views: [(String, SCNVector3)] = [("vorn", SCNVector3(0, 0, 170)),
                                             ("seitlich", SCNVector3(150, 10, 80)),
                                             ("oben", SCNVector3(0, 160, 40))]
        for (label, pos) in views {
            camera.position = pos
            camera.look(at: SCNVector3(0, 0, 0))
            let image = renderer.snapshot(atTime: 2.0, with: CGSize(width: 1280, height: 720),
                                          antialiasingMode: .multisampling4X)
            let rep = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("klangkugel-\(label).png"))
        }
    }
}
