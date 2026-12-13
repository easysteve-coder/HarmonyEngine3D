import XCTest
import SceneKit
@testable import HarmonyEngine3D
import HarmonyShared

/// Leistungsmessung Klangkugel (nur auf Anforderung, z. B. auf dem Intel-iMac):
///   HE3D_PERF_PROBE=1 swift test -c release --filter SoundSphereCostProbe
/// Gibt ms/Bild aus (enthält das Auslesen des Bildes, ~Grundlast „weit“).
/// 12 Kugeln, Kamera weit / nah / in der Kugel, mit und ohne Volumennebel.
final class SoundSphereCostProbe: XCTestCase {
    func test_frameCost() throws {
        guard ProcessInfo.processInfo.environment["HE3D_PERF_PROBE"] != nil else {
            throw XCTSkip("HE3D_PERF_PROBE nicht gesetzt")
        }
        let scene = HarmonyScene(network: NetworkParser.load(index: 0))
        let c = ChordData(name: "Cmaj7", midiNotes: [60, 64, 67, 71])
        let device = MTLCreateSystemDefaultDevice()
        print("PROBE GPU: \(device?.name ?? "?")")
        for withVolume in [false, true] {
            for (label, z) in [("weit", CGFloat(200)), ("nah", 40), ("innen", 8)] {
                let s = SCNScene(); s.background.contents = NSColor.black
                for i in 0..<12 {
                    let n = scene.makeSoundSphereNode(chord: c, visR: 26, phaseKey: "\(i)")
                    n.position = SCNVector3(CGFloat(i % 4) * 70 - 105, CGFloat(i / 4) * 70 - 70, i == 5 ? 0 : -150)
                    if withVolume, n.childNode(withName: "volume", recursively: false) == nil {
                        n.addChildNode(scene.makeSoundSphereVolume(visR: 26, tint: SoundSphereDesign.rgb(0x51C8EE), phase: 0))
                    }
                    if !withVolume { n.childNode(withName: "volume", recursively: false)?.removeFromParentNode() }
                    s.rootNode.addChildNode(n)
                }
                let cam = SCNNode(); cam.camera = SCNCamera(); cam.camera?.zFar = 4000; cam.camera?.fieldOfView = 80
                cam.position = SCNVector3(-35, 0, z); s.rootNode.addChildNode(cam)
                let r = SCNRenderer(device: device, options: nil); r.scene = s; r.pointOfView = cam
                let size = NSScreen.main.map { $0.frame.size.applying(.init(scaleX: $0.backingScaleFactor, y: $0.backingScaleFactor)) }
                    ?? CGSize(width: 2560, height: 1440)
                _ = r.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
                let t = CFAbsoluteTimeGetCurrent()
                for k in 0..<10 { _ = r.snapshot(atTime: Double(k) / 60, with: size, antialiasingMode: .multisampling4X) }
                print("PROBE \(Int(size.width))×\(Int(size.height)) Volumen=\(withVolume) \(label): \(String(format: "%.1f", (CFAbsoluteTimeGetCurrent() - t) / 10 * 1000)) ms/Bild")
            }
        }
    }
}
