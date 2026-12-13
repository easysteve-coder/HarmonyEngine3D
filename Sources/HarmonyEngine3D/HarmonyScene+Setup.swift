import SceneKit
import AppKit
import Combine
import HarmonyShared

// MARK: – HarmonyScene: Grundaufbau der Szene: Hintergrund, Licht, Kamera, Sternenhimmel.
//
// Teil von `HarmonyScene` (R8-1: nach Verantwortung zerlegt). Zustand und
// Frame-Vertrag stehen in HarmonyScene.swift.

extension HarmonyScene {

    // MARK: – Szene-Grundaufbau

    func setupBackground() {
        background.contents = NSColor(calibratedRed: 0.012, green: 0.012, blue: 0.055, alpha: 1.0)
    }

    func setupLighting() {
        // ── Ambient (schwach, nur Grundhelligkeit) ────────────────────
        let ambient = SCNLight(); ambient.type = .ambient
        ambient.color = NSColor(white: 0.04, alpha: 1.0)
        let an = SCNNode(); an.light = ambient; rootNode.addChildNode(an)

        // ── Omni: weiches Fill-Licht ohne Schatten ────────────────────
        let omni = SCNLight(); omni.type = .omni
        omni.color = NSColor(white: 0.28, alpha: 1.0)
        omni.attenuationStartDistance = 80
        omni.attenuationEndDistance   = 3000
        let on = SCNNode(); on.light = omni; rootNode.addChildNode(on)

        // ── Directional: Hauptlicht mit weichen Schatten ──────────────
        let dir = SCNLight(); dir.type = .directional
        dir.color                = NSColor(calibratedRed: 0.95, green: 0.90, blue: 1.00, alpha: 1.0)
        dir.intensity            = 900
        dir.castsShadow          = settings.render.highQualityRendering
        dir.shadowMode           = .deferred
        dir.shadowSampleCount    = 4            // 4 = weich, performant
        dir.shadowRadius         = 12
        dir.shadowColor          = NSColor.black.withAlphaComponent(0.50)
        dir.shadowMapSize        = CGSize(width: 2048, height: 2048)
        let dn = SCNNode(); dn.light = dir
        dn.eulerAngles = SCNVector3(-Float.pi * 0.38, Float.pi * 0.18, 0) // schräg von oben-rechts
        rootNode.addChildNode(dn)
        directionalLightNode = dn           // Referenz für späteren Toggle

        // ── Licht-Flash (Akkord-Trigger) ──────────────────────────────
        let flash = SCNLight(); flash.type = .omni; flash.intensity = 0
        flash.color = NSColor(calibratedRed: 0.85, green: 0.75, blue: 1.0, alpha: 1.0)
        flash.attenuationStartDistance = 30; flash.attenuationEndDistance = 500
        chordFlashNode.light = flash; rootNode.addChildNode(chordFlashNode)
    }

    /// Schaltet Schatten am Direktionallicht je nach highQualityRendering-Flag.
    /// Wird beim Start und beim Toggle aufgerufen (ohne Chunk-Rebuild).
    func applyLightingQuality() {
        let hq = settings.render.highQualityRendering
        directionalLightNode?.light?.castsShadow = hq
    }

    // MARK: – Starfield (statisch, 350 Sterne auf großer Kugel)

    func setupStarfield() {
        var rng = SeededRNG(seed: 0xC0FFEE_AFFE_1234)
        let starR: Float = 2600
        for _ in 0..<350 {
            // Gleichmäßige Kugelverteilung (Marsaglia-Methode)
            var u: Float = 0; var v: Float = 0; var s: Float = 2
            while s >= 1 { u = rng.f(in: -1...1); v = rng.f(in: -1...1); s = u*u + v*v }
            let sq = sqrt(1 - s)
            let x  = 2 * u * sq * starR
            let y  = 2 * v * sq * starR
            let z  = (1 - 2 * s) * starR

            let size  = CGFloat(rng.f(in: 0.7...3.2))
            let bright = 0.45 + Double(rng.f()) * 0.55
            // Leichte Farbtönung für Abwechslung
            let tint   = rng.i(5)
            let color: NSColor
            switch tint {
            case 0:  color = NSColor(calibratedRed: bright,       green: bright*0.85, blue: bright,       alpha: 1)  // leicht blau
            case 1:  color = NSColor(calibratedRed: bright,       green: bright,      blue: bright*0.82,  alpha: 1)  // leicht warm
            default: color = NSColor(white: bright, alpha: 1)
            }

            let sphere = SCNSphere(radius: size); sphere.segmentCount = 4
            let mat = SCNMaterial()
            mat.diffuse.contents  = color
            mat.emission.contents = color
            mat.lightingModel     = .constant
            sphere.materials      = [mat]

            let node = SCNNode(geometry: sphere)
            node.position = SCNVector3(x, y, z)
            rootNode.addChildNode(node)
        }
    }

    func setupCamera() {
        let cam = SCNCamera()
        cam.zNear = 1.0; cam.zFar = 4000; cam.fieldOfView = 80
        cameraNode.camera   = cam
        cameraNode.position = SCNVector3(0, 0, 0)
        rootNode.addChildNode(cameraNode)
    }

}
