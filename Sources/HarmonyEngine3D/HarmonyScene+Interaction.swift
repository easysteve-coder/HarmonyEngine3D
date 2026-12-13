import SceneKit
import AppKit
import Combine
import HarmonyShared

// MARK: – HarmonyScene: Interaktions-Rückmeldung: Highlights und Annäherungs-Leuchten.
//
// Teil von `HarmonyScene` (R8-1: nach Verantwortung zerlegt). Zustand und
// Frame-Vertrag stehen in HarmonyScene.swift.

extension HarmonyScene {

    // MARK: – Highlights

    func setChordHighlighted(name: String, active: Bool) {
        guard let node = chordNodes[name] else { return }
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.3
        let s: CGFloat = active ? 1.35 : 1.0; node.scale = SCNVector3(s, s, s)
        if let sn  = node.childNode(withName: "sphere", recursively: false),
           let mat = sn.geometry?.firstMaterial,
           let col = mat.diffuse.contents as? NSColor {
            mat.emission.contents = col.withAlphaComponent(active ? 0.95 : 0.22)
        }
        SCNTransaction.commit()

        // ── Licht-Flash beim Aktivieren ───────────────────────────────
        if active {
            chordFlashNode.position = node.position
            chordFlashNode.light?.intensity = 0
            let flash = CABasicAnimation(keyPath: "light.intensity")
            flash.fromValue  = 700          // Startwert des Blitzes
            flash.toValue    = 0            // auf 0 ausblenden
            flash.duration   = 0.55
            flash.fillMode   = .forwards
            flash.timingFunction = CAMediaTimingFunction(name: .easeOut)
            flash.isRemovedOnCompletion = true
            chordFlashNode.addAnimation(flash, forKey: "chordFlash")
        }
    }

    func setPortalHighlighted(name: String, active: Bool) {
        guard let node = bassPortalNodes[name] else { return }
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.2
        let s: CGFloat = active ? 1.3 : 1.0; node.scale = SCNVector3(s, s, s)
        if let ring = node.childNode(withName: "ring", recursively: false),
           let mat  = ring.geometry?.firstMaterial {
            mat.emission.contents = NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.05,
                                            alpha: active ? 1.0 : 0.65)
        }
        SCNTransaction.commit()
    }

    func setCloudHighlighted(name: String, active: Bool) {
        guard let node = cloudNodes[name] else { return }
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.5
        let s: CGFloat = active ? 1.18 : 1.0; node.scale = SCNVector3(s, s, s)
        SCNTransaction.commit()
    }

    // MARK: – Approach Glows (Annäherungs-Leuchten vor dem Trigger)

    func setChordApproachGlow(name: String, proximity: Float) {
        guard name != interactionRuntime.activeKey,
              let node = chordNodes[name],
              let sn   = node.childNode(withName: "sphere", recursively: false),
              let mat  = sn.geometry?.firstMaterial,
              let col  = mat.diffuse.contents as? NSColor else { return }
        mat.emission.contents = col.withAlphaComponent(CGFloat(0.22 + Double(proximity) * 0.55))
        let s = CGFloat(1.0 + Double(proximity) * 0.22)
        node.scale = SCNVector3(s, s, s)
    }

    func resetChordApproachGlow(_ name: String) {
        guard name != interactionRuntime.activeKey,
              let node = chordNodes[name],
              let sn   = node.childNode(withName: "sphere", recursively: false),
              let mat  = sn.geometry?.firstMaterial,
              let col  = mat.diffuse.contents as? NSColor else { return }
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.5
        mat.emission.contents = col.withAlphaComponent(0.22)
        node.scale = SCNVector3(1, 1, 1)
        SCNTransaction.commit()
    }

    func setPortalApproachGlow(name: String, proximity: Float) {
        guard name != interactionRuntime.portalActiveKey,
              let node = bassPortalNodes[name],
              let ring = node.childNode(withName: "ring", recursively: false),
              let mat  = ring.geometry?.firstMaterial else { return }
        let alpha = CGFloat(0.50 + Double(proximity) * 0.50)
        mat.emission.contents = NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.05, alpha: alpha)
        let s = CGFloat(1.0 + Double(proximity) * 0.20)
        node.scale = SCNVector3(s, s, s)
    }

    func resetPortalApproachGlow(_ name: String) {
        guard name != interactionRuntime.portalActiveKey,
              let node = bassPortalNodes[name],
              let ring = node.childNode(withName: "ring", recursively: false),
              let mat  = ring.geometry?.firstMaterial else { return }
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.5
        mat.emission.contents = NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.05, alpha: 0.65)
        node.scale = SCNVector3(1, 1, 1)
        SCNTransaction.commit()
    }

    func setCloudApproachGlow(name: String, proximity: Float) {
        guard name != interactionRuntime.cloudActiveKey, let node = cloudNodes[name] else { return }
        node.scale = SCNVector3(CGFloat(1.0 + Double(proximity) * 0.18),
                                CGFloat(1.0 + Double(proximity) * 0.18),
                                CGFloat(1.0 + Double(proximity) * 0.18))
    }

    func resetCloudApproachGlow(_ name: String) {
        guard name != interactionRuntime.cloudActiveKey, let node = cloudNodes[name] else { return }
        SCNTransaction.begin(); SCNTransaction.animationDuration = 0.5
        node.scale = SCNVector3(1, 1, 1)
        SCNTransaction.commit()
    }

}
