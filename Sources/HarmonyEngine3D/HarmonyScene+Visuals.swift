import SceneKit
import AppKit
import Combine
import HarmonyShared

// MARK: – HarmonyScene: Erscheinung der Objekte: Akkord-Kugel, Bass-Portal, Easter-Theme, Melodie-Wolke, Farbhilfen.
//
// Teil von `HarmonyScene` (R8-1: nach Verantwortung zerlegt). Zustand und
// Frame-Vertrag stehen in HarmonyScene.swift.

extension HarmonyScene {

    // MARK: – Visual: Akkord-Kugel

    func makeChordNode(chord: ChordData, position: SCNVector3, uniqueName: String) -> SCNNode {
        let container = SCNNode(); container.position = position; container.name = uniqueName
        let visR = CGFloat(settings.render.chordRadius)
        let hq   = settings.render.highQualityRendering

        // ── Easter Theme: Ostereier (überschreibt alle anderen Modi) ─────────
        if settings.render.easterTheme {
            container.addChildNode(makeEasterEggNode(chord: chord, visR: visR))
            return container
        }

        // ── Klangkugel (Pilot): Teile direkt am Container — `sphere` muss
        // direktes Kind bleiben (Anschluss der Leucht-/Ziel-Effekte).
        if settings.render.chordVisualMode == 5 {
            let built = makeSoundSphereNode(chord: chord, visR: visR, phaseKey: uniqueName)
            for child in built.childNodes { container.addChildNode(child) }
            return container
        }

        // ── Visueller Körper (Kugel / Voxel / Minimalistisch / C64 / Pril) ──
        let visualNode: SCNNode
        switch settings.render.chordVisualMode {
        case 1:  visualNode = makeVoxelBodyNode(chord: chord, visR: visR, hq: hq)
        case 2:  visualNode = makeMinimalistNode(chord: chord, visR: visR)
        case 3:  visualNode = makeC64Node(chord: chord, visR: visR)
        case 4:  visualNode = makePrilFlowerNode(chord: chord, visR: visR)
        default: visualNode = makeSphereVisualNode(chord: chord, visR: visR, hq: hq)
        }
        container.addChildNode(visualNode)

        // Akkord-Namen werden vom Lock-On Targeting Overlay (SwiftUI) angezeigt.
        return container
    }

    // ── Kugel-Visual (klassisch) ──────────────────────────────────────────
    private func makeSphereVisualNode(chord: ChordData, visR: CGFloat, hq: Bool) -> SCNNode {
        let sphere = SCNSphere(radius: visR); sphere.segmentCount = 24
        let mat    = SCNMaterial()
        let color  = chordColor(for: chord.name)
        if hq {
            mat.lightingModel      = .physicallyBased
            mat.roughness.contents = NSNumber(value: 0.28)
            mat.metalness.contents = NSNumber(value: 0.62)
        } else {
            mat.lightingModel     = .phong
            mat.specular.contents = NSColor.white
            mat.shininess         = 70
        }
        mat.diffuse.contents  = color
        mat.emission.contents = color.withAlphaComponent(0.22)
        sphere.materials = [mat]
        let sn = SCNNode(geometry: sphere); sn.name = "sphere"
        sn.castsShadow = hq
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.6; pulse.toValue = 1.0
        pulse.duration = 1.8 + Double.random(in: 0...1.2)
        pulse.autoreverses = true; pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sn.addAnimation(pulse, forKey: "pulse")
        return sn
    }

    // ── Voxel-Mob-Visual 🐷 ──────────────────────────────────────────────
    // Akkordtyp → Mob:  maj7=Creeper(grün)  m7=Enderman(schwarz)
    //                   m7b5=Fledermaus(lila)  sonst=Schwein(pink)
    // Körper-/Kopffarbe = kanonische Mob-Farbe
    // Akkordfarbe = Glow/Emission (leuchtet in der Akkordfarbe)
    private func makeVoxelBodyNode(chord: ChordData, visR: CGFloat, hq: Bool) -> SCNNode {
        let container  = SCNNode(); container.name = "sphere"  // ← Glow-Effekte greifen hier an
        let accentColor = chordColor(for: chord.name)          // Akkordfarbe nur für Glow
        let sfx        = chordSuffix(chord.name)
        let s          = visR

        // ── Kanonische Mob-Farben ─────────────────────────────────────────
        let isCreeper  = sfx.contains("maj7") || sfx.contains("maj9")
        let isBat      = sfx.contains("m7b5") || sfx.contains("ø") || sfx.contains("dim")
        let isEnderman = sfx.contains("m7") || sfx.contains("m9")
        // Pig = alles andere

        let bodyColor: NSColor
        let headColor: NSColor
        switch true {
        case isCreeper:
            bodyColor = NSColor(calibratedRed: 0.18, green: 0.60, blue: 0.18, alpha: 1)  // Creeper-Grün
            headColor = NSColor(calibratedRed: 0.22, green: 0.68, blue: 0.22, alpha: 1)
        case isBat:
            bodyColor = NSColor(calibratedRed: 0.22, green: 0.12, blue: 0.30, alpha: 1)  // Dunkelviolett
            headColor = NSColor(calibratedRed: 0.28, green: 0.15, blue: 0.38, alpha: 1)
        case isEnderman:
            bodyColor = NSColor(calibratedRed: 0.08, green: 0.06, blue: 0.12, alpha: 1)  // Fast-Schwarz
            headColor = NSColor(calibratedRed: 0.10, green: 0.08, blue: 0.16, alpha: 1)
        default:
            bodyColor = NSColor(calibratedRed: 0.95, green: 0.62, blue: 0.72, alpha: 1)  // Schweine-Pink
            headColor = NSColor(calibratedRed: 1.00, green: 0.70, blue: 0.78, alpha: 1)
        }

        // Hilfsfunktion: Material – Körperfarbe als diffuse, Akkordfarbe als Glow
        func mat(_ c: NSColor, emitColor: NSColor? = nil, emitA: CGFloat = 0.0) -> SCNMaterial {
            let m = SCNMaterial()
            if hq { m.lightingModel = .physicallyBased
                    m.roughness.contents = NSNumber(value: 0.92)
                    m.metalness.contents = NSNumber(value: 0.02) }
            else  { m.lightingModel = .phong }
            m.diffuse.contents  = c
            let glow = emitColor ?? accentColor
            m.emission.contents = glow.withAlphaComponent(emitA)
            return m
        }
        func addBox(to parent: SCNNode, w: CGFloat, h: CGFloat, d: CGFloat,
                    chamfer: CGFloat = 0, color c: NSColor,
                    emitColor: NSColor? = nil, emitA: CGFloat = 0.0,
                    pos: SCNVector3 = .init(0,0,0), rot: SCNVector3 = .init(0,0,0)) {
            let b = SCNBox(width: w, height: h, length: d, chamferRadius: chamfer)
            b.materials = [mat(c, emitColor: emitColor, emitA: emitA)]
            let n = SCNNode(geometry: b); n.position = pos; n.eulerAngles = rot
            n.castsShadow = hq; parent.addChildNode(n)
        }

        let bW = s * 1.8, bH = s * 2.2, bD = s * 1.2
        let hS = s * 1.6
        let headY = Float(bH / 2 + hS / 2)
        let fZ    = Float(hS / 2) + 1

        // ── Körper (leuchtet dezent in Akkordfarbe) ───────────────────────
        let bodyGeo = SCNBox(width: bW, height: bH, length: bD, chamferRadius: s * 0.04)
        bodyGeo.materials = [mat(bodyColor, emitA: 0.18)]
        let bodyNode = SCNNode(geometry: bodyGeo); bodyNode.castsShadow = hq
        container.addChildNode(bodyNode)

        // ── Kopf ──────────────────────────────────────────────────────────
        addBox(to: container, w: hS, h: hS, d: hS, chamfer: s * 0.03,
               color: headColor, emitA: 0.20, pos: SCNVector3(0, headY, 0))

        // ── Typ-spezifische Gesichtsmerkmale ──────────────────────────────
        if isCreeper {
            // CREEPER – schwarze quadratische Augen + T-Mund
            for xOff: Float in [-Float(s)*0.28, Float(s)*0.28] {
                addBox(to: container, w: hS*0.22, h: hS*0.22, d: s*0.06,
                       color: .black, pos: SCNVector3(xOff, headY + Float(s*0.12), fZ))
            }
            for xi: Float in [-1, 0] { for yi: Float in [0, 1] {
                addBox(to: container, w: hS*0.15, h: hS*0.15, d: s*0.04, color: .black,
                       pos: SCNVector3(xi*Float(s*0.17)+Float(s*0.05),
                                       headY - Float(s*0.10) + yi*Float(s*0.17), fZ))
            }}

        } else if isBat {
            // FLEDERMAUS – leuchtend rote Augen + Flügel in Akkordfarbe
            let eyeC = NSColor(calibratedRed: 1.0, green: 0.05, blue: 0.05, alpha: 1)
            for xOff: Float in [-Float(s)*0.25, Float(s)*0.25] {
                addBox(to: container, w: hS*0.18, h: hS*0.24, d: s*0.05,
                       color: eyeC, emitColor: eyeC, emitA: 0.90,
                       pos: SCNVector3(xOff, headY + Float(s*0.06), fZ))
            }
            for sign: Float in [-1, 1] {
                addBox(to: container, w: s*1.1, h: s*1.5, d: s*0.10,
                       color: bodyColor.blended(withFraction: 0.3, of: .black) ?? bodyColor,
                       emitA: 0.30,
                       pos: SCNVector3(sign * Float(bW/2 + s*0.55), Float(s*0.3), 0),
                       rot: SCNVector3(0, 0, -sign * 0.45))
            }

        } else if isEnderman {
            // ENDERMAN – schmale lila Augen, lange Arme in Akkordfarbe
            let eyeC = NSColor(calibratedRed: 0.55, green: 0.0, blue: 1.0, alpha: 1)
            for xOff: Float in [-Float(s)*0.30, Float(s)*0.30] {
                addBox(to: container, w: hS*0.20, h: hS*0.10, d: s*0.05,
                       color: eyeC, emitColor: eyeC, emitA: 0.95,
                       pos: SCNVector3(xOff, headY + Float(s*0.10), fZ))
            }
            for sign: Float in [-1, 1] {
                addBox(to: container, w: s*0.35, h: bH*0.9, d: s*0.35,
                       color: bodyColor, emitA: 0.12,
                       pos: SCNVector3(sign * Float(bW/2 + s*0.18), -Float(bH*0.05), 0))
            }

        } else {
            // SCHWEIN – pinke Schnaupe, schwarze Augen
            addBox(to: container, w: hS*0.55, h: hS*0.38, d: s*0.10, chamfer: s*0.05,
                   color: headColor, emitA: 0.15,
                   pos: SCNVector3(0, headY - Float(s*0.10), fZ + 1.0))
            for xOff: Float in [-Float(s)*0.13, Float(s)*0.13] {
                addBox(to: container, w: hS*0.13, h: hS*0.12, d: s*0.06,
                       color: NSColor(calibratedRed: 0.28, green: 0.06, blue: 0.06, alpha: 1),
                       pos: SCNVector3(xOff, headY - Float(s*0.10), fZ + 2.5))
            }
            for xOff: Float in [-Float(s)*0.27, Float(s)*0.27] {
                addBox(to: container, w: hS*0.16, h: hS*0.16, d: s*0.05,
                       color: .black, pos: SCNVector3(xOff, headY + Float(s*0.15), fZ))
            }
        }

        // ── Pulse-Animation ───────────────────────────────────────────────
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.6; pulse.toValue = 1.0
        pulse.duration = 1.8 + Double.random(in: 0...1.2)
        pulse.autoreverses = true; pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        container.addAnimation(pulse, forKey: "pulse")
        return container
    }

    // ── Minimalistisch: Drahtgitter-Kugel ────────────────────────────────
    private func makeMinimalistNode(chord: ChordData, visR: CGFloat) -> SCNNode {
        let sphere = SCNSphere(radius: visR)
        sphere.segmentCount = 10        // wenige Segmente → klar sichtbare Kanten
        let color = chordColor(for: chord.name)
        let mat   = SCNMaterial()
        mat.lightingModel     = .constant
        mat.fillMode          = .lines
        mat.diffuse.contents  = color
        mat.emission.contents = color   // Linien leuchten satt
        mat.isDoubleSided     = true
        sphere.materials      = [mat]
        let sn = SCNNode(geometry: sphere); sn.name = "sphere"
        // Langsame Eigenrotation → Drahtgitter dreht sich leise
        let rot = CABasicAnimation(keyPath: "eulerAngles.y")
        rot.fromValue = 0.0; rot.toValue = Double.pi * 2
        rot.duration  = 7.0 + Double.random(in: 0...3.0)
        rot.repeatCount = .infinity
        sn.addAnimation(rot, forKey: "spin")
        return sn
    }

    // ── C64-Hommage: Pixel-Sprite mit C64-Farbpalette ────────────────────
    private func makeC64Node(chord: ChordData, visR: CGFloat) -> SCNNode {
        let color = c64PaletteColor(for: chord.name)
        // Haupt-Sprite-Block (der "Körper")
        let block = SCNBox(width: visR * 1.6, height: visR * 1.4, length: visR * 0.45,
                           chamferRadius: 0)
        let mat = SCNMaterial()
        mat.lightingModel     = .constant
        mat.diffuse.contents  = color
        mat.emission.contents = color.withAlphaComponent(0.55)
        block.materials = [mat]
        let sn = SCNNode(geometry: block); sn.name = "sphere"

        // Zwei Pixel-Augen (schwarze Quadrate)
        let eyeColor = NSColor(white: 0.0, alpha: 1.0)
        for xOff: CGFloat in [-visR * 0.38, visR * 0.38] {
            let eye = SCNBox(width: visR * 0.28, height: visR * 0.28,
                             length: visR * 0.50, chamferRadius: 0)
            let em  = SCNMaterial(); em.lightingModel = .constant
            em.diffuse.contents = eyeColor; eye.materials = [em]
            let en  = SCNNode(geometry: eye)
            en.position = SCNVector3(xOff, visR * 0.16, 0)
            sn.addChildNode(en)
        }
        // Mund (ein horizontaler Pixel-Balken)
        let mouth = SCNBox(width: visR * 0.72, height: visR * 0.18,
                           length: visR * 0.50, chamferRadius: 0)
        let mm = SCNMaterial(); mm.lightingModel = .constant
        mm.diffuse.contents = eyeColor; mouth.materials = [mm]
        let mn = SCNNode(geometry: mouth)
        mn.position = SCNVector3(0, -visR * 0.28, 0)
        sn.addChildNode(mn)

        // C64-typisches Blinken (Cursor-Rhythmus)
        let blink = CAKeyframeAnimation(keyPath: "opacity")
        blink.values   = [1.0, 1.0, 0.05, 1.0, 1.0]
        blink.keyTimes = [0.0, 0.82, 0.88, 0.94, 1.0]
        blink.duration = 3.2 + Double.random(in: 0...2.5)
        blink.repeatCount = .infinity
        sn.addAnimation(blink, forKey: "blink")
        return sn
    }

    // C64-Farbpalette: 16 Farben, auf Akkordtypen gemappt
    private func c64PaletteColor(for name: String) -> NSColor {
        let sfx = chordSuffix(name)
        if sfx.contains("maj9")                               { return NSColor(calibratedRed: 0.67, green: 1.00, blue: 0.40, alpha: 1) } // Hellgrün
        if sfx.contains("maj7")                               { return NSColor(calibratedRed: 0.93, green: 0.93, blue: 0.47, alpha: 1) } // Gelb
        if sfx.contains("m9")                                 { return NSColor(calibratedRed: 0.00, green: 0.53, blue: 1.00, alpha: 1) } // Hellblau
        if sfx.contains("m7b5") || sfx.contains("ø")         { return NSColor(calibratedRed: 0.80, green: 0.27, blue: 0.80, alpha: 1) } // Lila
        if sfx.contains("dim7") || sfx == "dim"               { return NSColor(calibratedRed: 0.20, green: 0.20, blue: 0.20, alpha: 1) } // Dunkelgrau
        if sfx.contains("m7")                                 { return NSColor(calibratedRed: 0.00, green: 0.00, blue: 0.67, alpha: 1) } // Blau
        if sfx == "7" || sfx == "9"                           { return NSColor(calibratedRed: 0.87, green: 0.53, blue: 0.33, alpha: 1) } // Orange
        if sfx.contains("sus")                                { return NSColor(calibratedRed: 0.67, green: 1.00, blue: 0.93, alpha: 1) } // Cyan
        if sfx == "6" || sfx == "add9"                        { return NSColor(calibratedRed: 0.00, green: 0.80, blue: 0.33, alpha: 1) } // Grün
        if sfx == "m"                                         { return NSColor(calibratedRed: 0.53, green: 0.00, blue: 0.00, alpha: 1) } // Rot
        if sfx == "aug" || sfx.contains("s5")                 { return NSColor(calibratedRed: 0.87, green: 0.27, blue: 0.53, alpha: 1) } // Pink
        return NSColor(calibratedRed: 0.93, green: 0.93, blue: 0.93, alpha: 1)    // Weiß
    }

    // ── Pril-Blume: 70er-Retro-Blume mit Mittelpunkt + 6 Blütenblättern ──
    private func makePrilFlowerNode(chord: ChordData, visR: CGFloat) -> SCNNode {
        let color = chordColor(for: chord.name)

        // Mittelpunkt-Scheibe (flacher Zylinder, Achse zeigt nach vorne = Z)
        let disc = SCNCylinder(radius: visR * 0.52, height: visR * 0.20)
        let cm   = SCNMaterial()
        cm.lightingModel     = .constant
        cm.diffuse.contents  = color
        cm.emission.contents = color.withAlphaComponent(0.45)
        cm.isDoubleSided     = true
        disc.materials       = [cm]
        let sn = SCNNode(geometry: disc); sn.name = "sphere"
        // Zylinder-Achse ist Y → 90° um X drehen damit die Scheibe in der XY-Ebene liegt
        sn.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)

        // 6 Blütenblätter im Kreis
        let petalDist: CGFloat = visR * 0.88
        let petalR:    CGFloat = visR * 0.33
        // Alternierend zwei Farbtöne (70er Zweifarbigkeit)
        let petalA = color.blended(withFraction: 0.30, of: NSColor.white) ?? color
        let petalB = color.blended(withFraction: 0.20, of: NSColor.black) ?? color
        for i in 0..<6 {
            let angle  = CGFloat(i) * .pi * 2.0 / 6.0
            let petal  = SCNSphere(radius: petalR)
            petal.segmentCount = 10
            let pm = SCNMaterial()
            pm.lightingModel     = .constant
            pm.diffuse.contents  = i % 2 == 0 ? petalA : petalB
            pm.emission.contents = (i % 2 == 0 ? petalA : petalB).withAlphaComponent(0.35)
            petal.materials = [pm]
            let pn = SCNNode(geometry: petal)
            pn.position = SCNVector3(cos(angle) * petalDist, sin(angle) * petalDist, 0)
            pn.scale    = SCNVector3(1.0, 1.0, 0.45)   // flach drücken = Blütenblatt
            sn.addChildNode(pn)
        }
        // Kleiner weißer Kern in der Mitte (das Pril-Zentrum)
        let core  = SCNCylinder(radius: visR * 0.20, height: visR * 0.22)
        let corem = SCNMaterial(); corem.lightingModel = .constant
        corem.diffuse.contents  = NSColor.white
        corem.emission.contents = NSColor.white.withAlphaComponent(0.70)
        core.materials = [corem]
        sn.addChildNode(SCNNode(geometry: core))

        // Sanfte Eigenrotation (die Blume dreht sich gemächlich)
        let spin = CABasicAnimation(keyPath: "eulerAngles.y")
        spin.fromValue  = 0.0
        spin.toValue    = Double.pi * 2
        spin.duration   = 14.0 + Double.random(in: 0...5.0)
        spin.repeatCount = .infinity
        sn.addAnimation(spin, forKey: "spin")
        return sn
    }

    // MARK: – Visual: Bass-Portal (Diamant, Radius aus AppSettings)
    //
    // Geometrie: zwei SCNPyramid Rücken an Rücken → Oktaeder-/Diamantform.
    // Ersetzt den früheren SCNTorus (Mode 0/1/2) und Kugelkranz (Mode 4).
    // Kostenvorteil: ~6 Dreiecke pro Pyramide (12 gesamt) statt ~1152 (Torus)
    // bzw. ~3200 (16 Kugeln × segmentCount 10).
    // Triggerlogik, Proximitiy-Hitbox, Positionen und Namen: unverändert.

    func makeBassPortalNode(bassNote: Int, rng: inout SeededRNG) -> SCNNode {
        let container = SCNNode()
        let mode  = settings.render.chordVisualMode
        let rr    = CGFloat(settings.render.portalRadius)
        let hq    = settings.render.highQualityRendering
        let amber = NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.05, alpha: 1.0)

        // ── Easter Theme: Möhre statt Diamant ────────────────────────────────
        if settings.render.easterTheme {
            return makeCarrotNode(rr: rr, rng: &rng)
        }

        // ── Diamant-Dimensionen ────────────────────────────────────────────
        // dw/dl: Basis-Breite/-Tiefe (vergleichbar mit früherem Torus-Durchmesser)
        // dh: Höhe pro Pyramide; gesamt: 2×dh von Spitze zu Spitze
        let dw = rr * 0.35
        let dh = rr * 0.30
        let dl = rr * 0.35

        // ── Material je nach Modus ─────────────────────────────────────────
        let mat = SCNMaterial()
        switch mode {
        case 1: // Voxel – mattig orange
            mat.lightingModel     = .phong
            mat.diffuse.contents  = NSColor(calibratedRed: 0.82, green: 0.40, blue: 0.10, alpha: 1)
            mat.emission.contents = NSColor(calibratedRed: 0.82, green: 0.40, blue: 0.10, alpha: 0.30)
            mat.specular.contents = NSColor.white; mat.shininess = 12
        case 2: // Minimal – Drahtgitter
            mat.lightingModel     = .constant; mat.fillMode = .lines
            mat.diffuse.contents  = amber; mat.emission.contents = amber
            mat.isDoubleSided     = true
        case 3: // C64 – retro orange
            mat.lightingModel     = .constant
            let c = NSColor(calibratedRed: 0.87, green: 0.53, blue: 0.33, alpha: 1)
            mat.diffuse.contents  = c; mat.emission.contents = c.withAlphaComponent(0.6)
        case 4: // Pril – leuchtendes Gelb-Orange
            mat.lightingModel     = .constant
            let c = NSColor(calibratedHue: 0.10, saturation: 0.90, brightness: 1.0, alpha: 1)
            mat.diffuse.contents  = c; mat.emission.contents = c.withAlphaComponent(0.60)
        default: // 0 – Amber, PBR oder Phong
            if hq {
                mat.lightingModel      = .physicallyBased
                mat.roughness.contents = NSNumber(value: 0.15)
                mat.metalness.contents = NSNumber(value: 0.88)
            } else {
                mat.lightingModel      = .phong
                mat.specular.contents  = NSColor.white; mat.shininess = 55
            }
            mat.diffuse.contents  = amber
            mat.emission.contents = amber.withAlphaComponent(0.55)
        }

        // ── Obere Pyramide: Basis bei y=0, Spitze nach oben (+y) ──────────
        let topGeo = SCNPyramid(width: dw, height: dh, length: dl)
        topGeo.materials = [mat]
        let top = SCNNode(geometry: topGeo)
        top.name = "diamond_top"
        top.castsShadow = hq && mode == 0
        container.addChildNode(top)

        // ── Untere Pyramide: um X-Achse gespiegelt, Spitze nach unten (−y) ─
        let botGeo = SCNPyramid(width: dw, height: dh, length: dl)
        botGeo.materials = [mat]
        let bot = SCNNode(geometry: botGeo)
        bot.name = "diamond_bot"
        bot.eulerAngles = SCNVector3(Float.pi, 0, 0)
        bot.castsShadow = hq && mode == 0
        container.addChildNode(bot)

        // Basstonname wird über das SwiftUI-HUD (approachBassLabel) angezeigt.

        // ── Pulse: unveränderter Opacity-Sweep, passt zum Diamanten ──────────
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.50; pulse.toValue = 1.0
        pulse.duration = 2.8 + Double(rng.f(in: 0...1.5))
        pulse.autoreverses = true; pulse.repeatCount = .infinity
        container.addAnimation(pulse, forKey: "pulse")
        return container
    }

    // MARK: – Visual: Easter Theme

    // ── Osterei (Akkord-Knoten) ───────────────────────────────────────────────
    // Nur aktiv wenn settings.render.easterTheme == true.
    // Geometrie: SCNSphere mit Y-Skalierung 1.35 → Ei-Form + dekoratives Äquatorband.
    // Node-Name "sphere": Scale-Effekt bei Akkord-Aktivierung bleibt aktiv (wie Voxel-Modus).
    // Glow-Effekt greift nicht (kein Geometry am "sphere"-Container) — harmonisch unkritisch.
    // Hitbox, Position, Trigger-Logik: unverändert.

    private func makeEasterEggNode(chord: ChordData, visR: CGFloat) -> SCNNode {
        // Wrapper heißt "sphere" — Glow-Lookup childNode(withName:"sphere") findet ihn,
        // geometry=nil → Emission-Update schlägt still fehl, Scale-Update greift.
        let wrapper = SCNNode(); wrapper.name = "sphere"

        // Pastellfarbe: Akkordfarbe + 45 % Weiß → weiche Oster-Tönung
        let baseColor = chordColor(for: chord.name)
        let pastel    = baseColor.blended(withFraction: 0.45, of: .white) ?? baseColor

        // Ei-Körper: Kugel mit Y-Skalierung
        let sphere = SCNSphere(radius: visR); sphere.segmentCount = 20
        let bodyMat = SCNMaterial()
        bodyMat.lightingModel     = .phong
        bodyMat.diffuse.contents  = pastel
        bodyMat.emission.contents = pastel.withAlphaComponent(0.20)
        bodyMat.specular.contents = NSColor.white; bodyMat.shininess = 65
        sphere.materials = [bodyMat]
        let eggNode = SCNNode(geometry: sphere)
        eggNode.scale = SCNVector3(1.0, 1.35, 1.0)
        wrapper.addChildNode(eggNode)

        // Dekoband: dünner Zylinder um den Äquator (unabhängig von Egg-Y-Scale)
        let band = SCNCylinder(radius: visR * 1.06, height: visR * 0.13)
        band.radialSegmentCount = 18
        let bandMat = SCNMaterial()
        bandMat.lightingModel     = .constant
        let stripe = baseColor.blended(withFraction: 0.18, of: .white) ?? baseColor
        bandMat.diffuse.contents  = stripe
        bandMat.emission.contents = stripe.withAlphaComponent(0.45)
        bandMat.isDoubleSided     = true
        band.materials = [bandMat]
        wrapper.addChildNode(SCNNode(geometry: band))

        // Sanfte Dauerrotation (schräge Achse für organische Wirkung)
        eggNode.runAction(.repeatForever(
            .rotateBy(x: 0, y: .pi * 2, z: CGFloat(Float.pi * 0.05),
                      duration: 14.0 + Double.random(in: 0...5))
        ))

        // Pulse
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.65; pulse.toValue = 1.0
        pulse.duration  = 1.9 + Double.random(in: 0...1.2)
        pulse.autoreverses = true; pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        wrapper.addAnimation(pulse, forKey: "pulse")

        return wrapper
    }

    // ── Möhre (Bass-Portal) ──────────────────────────────────────────────────
    // Nur aktiv wenn easterTheme == true.
    // Körper: invertierte SCNPyramid (Spitze nach unten), orange.
    // Blattwerk: 3 kleine grüne SCNPyramid-Knospen am Kopf, leicht gespreizt.
    // Pulse: identisch mit Diamant-Portal. Hitbox, Basslogik: unverändert.

    private func makeCarrotNode(rr: CGFloat, rng: inout SeededRNG) -> SCNNode {
        let container = SCNNode()
        let carrotH   = rr * 0.55
        let carrotW   = rr * 0.22

        // Möhrenkörper: Pyramide, Spitze nach unten
        let bodyGeo = SCNPyramid(width: carrotW, height: carrotH, length: carrotW)
        let bodyMat = SCNMaterial()
        bodyMat.lightingModel     = .phong
        bodyMat.diffuse.contents  = NSColor(calibratedRed: 1.0,  green: 0.50, blue: 0.05, alpha: 1)
        bodyMat.emission.contents = NSColor(calibratedRed: 1.0,  green: 0.40, blue: 0.05, alpha: 0.30)
        bodyMat.specular.contents = NSColor.white; bodyMat.shininess = 45
        bodyGeo.materials = [bodyMat]
        let bodyNode = SCNNode(geometry: bodyGeo)
        // SCNPyramid: Basis bei y=0, Spitze bei y=+carrotH → π-Kipp für Spitze nach unten
        bodyNode.eulerAngles = SCNVector3(Float.pi, 0, 0)
        // Verschiebung: Basis (jetzt unten) bei y=0, Spitze bei y=carrotH → Mitte bei carrotH/2
        bodyNode.position = SCNVector3(0, Float(carrotH) * 0.5, 0)
        container.addChildNode(bodyNode)

        // Grünes Blattwerk: 3 Pyramiden-Knospen am Kopf, gleichmäßig gespreizt
        let leafGreen = NSColor(calibratedRed: 0.18, green: 0.68, blue: 0.12, alpha: 1)
        let leafMat   = SCNMaterial()
        leafMat.lightingModel     = .phong
        leafMat.diffuse.contents  = leafGreen
        leafMat.emission.contents = leafGreen.withAlphaComponent(0.28)
        let leafH  = rr * 0.28
        let leafW  = rr * 0.09
        let angles: [Float] = [0, Float.pi * 2/3, Float.pi * 4/3]
        for angle in angles {
            let leafGeo = SCNPyramid(width: leafW, height: leafH, length: leafW * 0.6)
            leafGeo.materials = [leafMat]
            let leafNode = SCNNode(geometry: leafGeo)
            leafNode.eulerAngles = SCNVector3(-Float.pi * 0.18, angle, 0)
            leafNode.position    = SCNVector3(
                sin(angle) * Float(carrotW) * 0.22,
                Float(carrotH),
                cos(angle) * Float(carrotW) * 0.22
            )
            container.addChildNode(leafNode)
        }

        // Pulse: identisch mit Diamant-Portal
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.50; pulse.toValue = 1.0
        pulse.duration  = 2.8 + Double(rng.f(in: 0...1.5))
        pulse.autoreverses = true; pulse.repeatCount = .infinity
        container.addAnimation(pulse, forKey: "pulse")

        return container
    }

    // ── Osterglocken-Cluster / Narzissen (Melodie-Wolke) ─────────────────────
    // Nur aktiv wenn easterTheme == true.
    // 1 Hauptblume + 3–4 kleinere Satelliten-Narzissen.
    // Jede Narzisse: gelbe Trompete (SCNSphere) + 6 abgeflachte Blütenblätter (SCNSphere).
    // Animation: sanftes Wackeln + langsame Y-Rotation (wie Nebula-Wolke).
    // Hitbox, Position, Melodielogik: unverändert.

    private func makeEasterBellNode(rng: inout SeededRNG, cr: CGFloat) -> SCNNode {
        let container = SCNNode()

        // Farbvariante: zufällig crème-gelb oder reinweiß
        let isYellow    = rng.i(2) == 0
        let petalColor  = isYellow
            ? NSColor(calibratedRed: 1.00, green: 0.97, blue: 0.72, alpha: 1)  // Crème-Gelb
            : NSColor(calibratedRed: 0.97, green: 0.96, blue: 0.90, alpha: 1)  // Reinweiß
        let trumpetColor = NSColor(calibratedRed: 1.0, green: 0.78, blue: 0.08, alpha: 1) // Dottergelb

        // Materialien einmalig erstellen (werden geteilt)
        let tMat = SCNMaterial()
        tMat.lightingModel     = .phong
        tMat.diffuse.contents  = trumpetColor
        tMat.emission.contents = trumpetColor.withAlphaComponent(0.50)
        tMat.specular.contents = NSColor.white; tMat.shininess = 55

        let pMat = SCNMaterial()
        pMat.lightingModel     = .phong
        pMat.diffuse.contents  = petalColor
        pMat.emission.contents = petalColor.withAlphaComponent(0.12)
        pMat.specular.contents = NSColor.white; pMat.shininess = 30

        // Hilfsfunktion: eine einzelne Narzisse als SCNNode
        func makeNarcissus(scale s: CGFloat) -> SCNNode {
            let flower = SCNNode()

            // Trompete: gelbe Kugel im Zentrum
            let tGeo = SCNSphere(radius: cr * 0.16 * s); tGeo.segmentCount = 10
            tGeo.materials = [tMat]
            flower.addChildNode(SCNNode(geometry: tGeo))

            // 6 Blütenblätter, gleichmäßig im Ring, leicht abgeflacht
            let petalR = cr * 0.17 * s
            let dist   = cr * 0.27 * s
            for i in 0..<6 {
                let angle = Double(i) / 6.0 * .pi * 2
                let pGeo  = SCNSphere(radius: petalR); pGeo.segmentCount = 8
                pGeo.materials = [pMat]
                let pNode = SCNNode(geometry: pGeo)
                pNode.scale    = SCNVector3(1.0, 0.42, 1.0)
                pNode.position = SCNVector3(
                    Float(cos(angle) * dist), 0, Float(sin(angle) * dist)
                )
                flower.addChildNode(pNode)
            }
            return flower
        }

        // Hauptblume in der Mitte
        container.addChildNode(makeNarcissus(scale: 1.0))

        // 3–4 kleinere Satellitenblumen im Volumen
        let count = 3 + rng.i(2)
        for _ in 0..<count {
            let fx = CGFloat(rng.f(in: -Float(cr) * 0.44...Float(cr) * 0.44))
            let fy = CGFloat(rng.f(in: -Float(cr) * 0.22...Float(cr) * 0.22))
            let fz = CGFloat(rng.f(in: -Float(cr) * 0.44...Float(cr) * 0.44))
            let s  = CGFloat(rng.f(in: 0.46...0.80))
            let mini = makeNarcissus(scale: s)
            mini.position = SCNVector3(fx, fy, fz)
            container.addChildNode(mini)
        }

        // Sanftes Wackeln (wie Nebula-Wolke)
        let drift = CGFloat(rng.f(in: 4...10))
        let dur   = Double(rng.f(in: 4...9))
        let up   = SCNAction.moveBy(x: 0, y: drift,  z: 0, duration: dur)
        let down = SCNAction.moveBy(x: 0, y: -drift, z: 0, duration: dur)
        up.timingMode = .easeInEaseOut; down.timingMode = .easeInEaseOut
        container.runAction(.repeatForever(.sequence([up, down])))
        container.runAction(.repeatForever(
            .rotateBy(x: 0, y: .pi * 2, z: 0, duration: Double(rng.f(in: 22...38)))
        ))

        return container
    }

    // MARK: – Visual: Melodie-Wolke (modus-abhängig)

    func makeMelodyCloudNode(rng: inout SeededRNG) -> SCNNode {
        let cr   = CGFloat(settings.render.cloudRadius)
        // ── Easter Theme: Osterglocken statt Wolken ───────────────────────────
        if settings.render.easterTheme { return makeEasterBellNode(rng: &rng, cr: cr) }
        switch settings.render.chordVisualMode {
        case 2:  return makeMelodyCloudMinimal(rng: &rng, cr: cr)
        case 3:  return makeMelodyCloudC64(rng: &rng, cr: cr)
        case 4:  return makeMelodyCloudPril(rng: &rng, cr: cr)
        default: return makeMelodyCloudNebula(rng: &rng, cr: cr)  // 0 + 1
        }
    }

    // Modus 0+1: klassische Nebula-Wolke
    private func makeMelodyCloudNebula(rng: inout SeededRNG, cr: CGFloat) -> SCNNode {
        let container = SCNNode()

        let hue  = Double(rng.f(in: 0.40...0.82))
        let hue2 = (hue + 0.14).truncatingRemainder(dividingBy: 1.0)
        let sat  = 0.60 + Double(rng.f()) * 0.28
        let color  = NSColor(calibratedHue: hue,  saturation: sat,        brightness: 1.0, alpha: 1.0)
        let color2 = NSColor(calibratedHue: hue2, saturation: sat * 0.75, brightness: 1.0, alpha: 1.0)

        addCloudLayer(to: container, color: color,  radius: cr,        diffA: 0.028, emitA: 0.042, seg: 20)
        addCloudLayer(to: container, color: color2, radius: cr * 0.60, diffA: 0.055, emitA: 0.085, seg: 16)
        addCloudLayer(to: container, color: color,  radius: cr * 0.30, diffA: 0.100, emitA: 0.160, seg: 14)
        addCloudLayer(to: container, color: color,  radius: cr * 0.08, diffA: 1.000, emitA: 0.950, seg: 12)

        for _ in 0..<10 {
            var u: Float = 0; var v: Float = 0; var s: Float = 2
            while s >= 1 { u = rng.f(in: -1...1); v = rng.f(in: -1...1); s = u*u + v*v }
            let sq = sqrt(1 - s)
            let d  = CGFloat(rng.f(in: Float(cr) * 0.22...Float(cr) * 0.84))
            let r  = CGFloat(rng.f(in: Float(cr) * 0.04...Float(cr) * 0.15))
            let blob = SCNSphere(radius: r); blob.segmentCount = 8
            let bm = SCNMaterial()
            let bc = rng.i(2) == 0 ? color : color2
            bm.diffuse.contents  = bc.withAlphaComponent(0.06 + CGFloat(rng.f()) * 0.09)
            bm.emission.contents = bc.withAlphaComponent(0.09 + CGFloat(rng.f()) * 0.12)
            bm.isDoubleSided = true; blob.materials = [bm]
            let bn = SCNNode(geometry: blob)
            bn.position = SCNVector3(CGFloat(2*u*sq)*d, CGFloat(2*v*sq)*d, CGFloat(1-2*s)*d)
            container.addChildNode(bn)
        }
        for _ in 0..<7 {
            let angle = Double(rng.f()) * Double.pi * 2
            let dist  = CGFloat(rng.f()) * cr * 0.28
            let r     = CGFloat(rng.f(in: 1.2...3.2))
            let fy    = CGFloat(rng.f(in: -Float(cr) * 0.20...Float(cr) * 0.20))
            let spark = SCNSphere(radius: r); spark.segmentCount = 4
            let sm = SCNMaterial()
            sm.diffuse.contents = color.withAlphaComponent(0.9)
            sm.emission.contents = color; sm.lightingModel = .constant
            spark.materials = [sm]
            let sn = SCNNode(geometry: spark)
            sn.position = SCNVector3(CGFloat(cos(angle))*dist, fy, CGFloat(sin(angle))*dist)
            container.addChildNode(sn)
        }
        let drift = CGFloat(rng.f(in: 5...13)); let duration = Double(rng.f(in: 5...11))
        let up   = SCNAction.moveBy(x: 0, y: drift,  z: 0, duration: duration)
        let down = SCNAction.moveBy(x: 0, y: -drift, z: 0, duration: duration)
        up.timingMode = .easeInEaseOut; down.timingMode = .easeInEaseOut
        container.runAction(.repeatForever(.sequence([up, down])))
        if let outerShell = container.childNodes.first {
            let rotDur = Double(rng.f(in: 22...42))
            outerShell.runAction(.repeatForever(
                .rotateBy(x: CGFloat(rng.f(in: -0.4...0.4)),
                          y: .pi * 2,
                          z: CGFloat(rng.f(in: -0.3...0.3)),
                          duration: rotDur)
            ))
        }
        return container
    }

    // Modus 2: Minimal – rotierende Drahtgitter-Kugel
    private func makeMelodyCloudMinimal(rng: inout SeededRNG, cr: CGFloat) -> SCNNode {
        let container = SCNNode()
        let hue   = Double(rng.f(in: 0.40...0.82))
        let color = NSColor(calibratedHue: hue, saturation: 0.90, brightness: 1.0, alpha: 1)
        // Äußere Drahtgitter-Kugel
        let sphere = SCNSphere(radius: cr); sphere.segmentCount = 12
        let m = SCNMaterial(); m.lightingModel = .constant; m.fillMode = .lines
        m.diffuse.contents = color; m.emission.contents = color; m.isDoubleSided = true
        sphere.materials = [m]
        let sn = SCNNode(geometry: sphere); container.addChildNode(sn)
        // Leuchtender Kern
        let core  = SCNSphere(radius: cr * 0.07); core.segmentCount = 6
        let cm    = SCNMaterial(); cm.lightingModel = .constant
        cm.diffuse.contents = color; cm.emission.contents = color; core.materials = [cm]
        container.addChildNode(SCNNode(geometry: core))
        // Langsame Rotation
        let rot = CABasicAnimation(keyPath: "eulerAngles.y")
        rot.fromValue = 0.0; rot.toValue = Double.pi * 2
        rot.duration = 8.0 + Double(rng.f(in: 0...4)); rot.repeatCount = .infinity
        sn.addAnimation(rot, forKey: "spin")
        // Drift-Bob
        let drift = CGFloat(rng.f(in: 4...10)); let dur = Double(rng.f(in: 4...9))
        let up = SCNAction.moveBy(x: 0, y: drift, z: 0, duration: dur)
        let dn = SCNAction.moveBy(x: 0, y: -drift, z: 0, duration: dur)
        up.timingMode = .easeInEaseOut; dn.timingMode = .easeInEaseOut
        container.runAction(.repeatForever(.sequence([up, dn])))
        return container
    }

    // Modus 3: C64 – Pixel-Grid aus SCNBox-Blöcken
    private func makeMelodyCloudC64(rng: inout SeededRNG, cr: CGFloat) -> SCNNode {
        let container = SCNNode()
        let palette: [NSColor] = [
            NSColor(calibratedRed: 0.93, green: 0.93, blue: 0.47, alpha: 1), // Gelb
            NSColor(calibratedRed: 0.00, green: 0.53, blue: 1.00, alpha: 1), // Hellblau
            NSColor(calibratedRed: 0.00, green: 0.80, blue: 0.33, alpha: 1), // Grün
            NSColor(calibratedRed: 0.67, green: 1.00, blue: 0.93, alpha: 1), // Cyan
            NSColor(calibratedRed: 0.80, green: 0.27, blue: 0.80, alpha: 1), // Lila
        ]
        let gridN  = 7
        let pxSize = cr * 0.28
        let step   = pxSize + cr * 0.04
        let offset = -step * CGFloat(gridN - 1) / 2.0
        for row in 0..<gridN {
            for col in 0..<gridN {
                guard rng.i(10) > 2 else { continue }
                let c   = palette[rng.i(palette.count)]
                let box = SCNBox(width: pxSize, height: pxSize, length: pxSize * 0.4, chamferRadius: 0)
                let mat = SCNMaterial(); mat.lightingModel = .constant
                mat.diffuse.contents = c; mat.emission.contents = c.withAlphaComponent(0.55)
                box.materials = [mat]
                let n = SCNNode(geometry: box)
                n.position = SCNVector3(offset + step * CGFloat(col),
                                        offset + step * CGFloat(row), 0)
                container.addChildNode(n)
            }
        }
        // C64-Cursor-Blinken
        let blink = CAKeyframeAnimation(keyPath: "opacity")
        blink.values   = [1.0, 1.0, 0.1, 1.0]
        blink.keyTimes = [0.0, 0.85, 0.90, 1.0]
        blink.duration = 2.8 + Double(rng.f(in: 0...2)); blink.repeatCount = .infinity
        container.addAnimation(blink, forKey: "blink")
        // Drift
        let drift = CGFloat(rng.f(in: 3...8)); let dur = Double(rng.f(in: 4...8))
        let up = SCNAction.moveBy(x: 0, y: drift, z: 0, duration: dur)
        let dn = SCNAction.moveBy(x: 0, y: -drift, z: 0, duration: dur)
        up.timingMode = .easeInEaseOut; dn.timingMode = .easeInEaseOut
        container.runAction(.repeatForever(.sequence([up, dn])))
        return container
    }

    // Modus 4: Pril – konzentrische Kugelringe (Blüten-Cluster)
    private func makeMelodyCloudPril(rng: inout SeededRNG, cr: CGFloat) -> SCNNode {
        let container = SCNNode()
        let hue = Double(rng.f(in: 0.0...1.0))
        let layers: [(numP: Int, dist: CGFloat, r: CGFloat, hOff: Double)] = [
            (8, cr * 0.72, cr * 0.20, 0.00),
            (6, cr * 0.42, cr * 0.28, 0.15),
            (4, cr * 0.16, cr * 0.35, 0.30),
        ]
        for layer in layers {
            let h     = (hue + layer.hOff).truncatingRemainder(dividingBy: 1.0)
            let color = NSColor(calibratedHue: h, saturation: 0.85, brightness: 1.0, alpha: 1)
            for i in 0..<layer.numP {
                let a = Double(i) * .pi * 2 / Double(layer.numP)
                let s = SCNSphere(radius: layer.r); s.segmentCount = 10
                let m = SCNMaterial(); m.lightingModel = .constant
                m.diffuse.contents = color; m.emission.contents = color.withAlphaComponent(0.45)
                s.materials = [m]
                let n = SCNNode(geometry: s)
                n.position = SCNVector3(CGFloat(cos(a)) * layer.dist,
                                        CGFloat(sin(a)) * layer.dist,
                                        CGFloat(rng.f(in: -Float(cr)*0.12...Float(cr)*0.12)))
                container.addChildNode(n)
            }
        }
        container.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0,
                                                      duration: Double(rng.f(in: 12...22)))))
        let drift = CGFloat(rng.f(in: 5...12)); let dur = Double(rng.f(in: 5...10))
        let up = SCNAction.moveBy(x: 0, y: drift, z: 0, duration: dur)
        let dn = SCNAction.moveBy(x: 0, y: -drift, z: 0, duration: dur)
        up.timingMode = .easeInEaseOut; dn.timingMode = .easeInEaseOut
        container.runAction(.repeatForever(.sequence([up, dn])))
        return container
    }

    // MARK: – Hilfsfunktionen

    private func addCloudLayer(to node: SCNNode, color: NSColor,
                               radius: CGFloat, diffA: CGFloat, emitA: CGFloat, seg: Int) {
        let sphere = SCNSphere(radius: radius)
        sphere.segmentCount = seg
        let mat = SCNMaterial()
        mat.diffuse.contents  = color.withAlphaComponent(diffA)
        mat.emission.contents = color.withAlphaComponent(emitA)
        mat.isDoubleSided     = true
        sphere.materials      = [mat]
        node.addChildNode(SCNNode(geometry: sphere))
    }

    func dist3(_ a: SCNVector3, _ b: SCNVector3) -> CGFloat {
        let dx = a.x - b.x; let dy = a.y - b.y; let dz = a.z - b.z
        return sqrt(dx*dx + dy*dy + dz*dz)
    }

    func noteNameStr(_ midi: Int) -> String {
        let names = ["C","Db","D","Eb","E","F","F#","G","Ab","A","Bb","B"]
        let octave = midi / 12 - 1
        return "\(names[((midi % 12) + 12) % 12])\(octave)"
    }

    private func chordColor(for name: String) -> NSColor {
        switch settings.render.chordColorMode {
        case 0:  return chordColorFifths(for: name)
        default: return chordColorQuality(for: name)
        }
    }

    // ── Modus 1: Qualitäts-Farben (vivid, nach Akkordtyp) ────────────────
    private func chordColorQuality(for name: String) -> NSColor {
        let sfx = chordSuffix(name)
        // Reihenfolge wichtig: spezifischste Suffixe zuerst
        if sfx == "maj9"                            { return .init(calibratedHue: 0.130, saturation: 0.85, brightness: 1.0, alpha: 1) } // weiches Gold
        if sfx.contains("maj7")                    { return .init(calibratedHue: 0.140, saturation: 1.00, brightness: 1.0, alpha: 1) } // Gold
        if sfx.contains("m7b5") || sfx.contains("ø") { return .init(calibratedHue: 0.780, saturation: 1.00, brightness: 0.90, alpha: 1) } // Violett
        if sfx == "m9"                              { return .init(calibratedHue: 0.640, saturation: 0.90, brightness: 0.90, alpha: 1) } // Tiefblau
        if sfx.contains("m7")                      { return .init(calibratedHue: 0.620, saturation: 0.85, brightness: 1.00, alpha: 1) } // Elektrisch Blau
        if sfx.contains("dim7") || sfx == "°7"     { return .init(calibratedHue: 0.020, saturation: 1.00, brightness: 0.72, alpha: 1) } // Dunkelrot
        if sfx.contains("dim")  || sfx == "°"      { return .init(calibratedHue: 0.000, saturation: 0.85, brightness: 0.62, alpha: 1) } // Scharlach
        if sfx.contains("aug")  || sfx.hasSuffix("+") { return .init(calibratedHue: 0.510, saturation: 1.00, brightness: 1.00, alpha: 1) } // Cyan
        if sfx.contains("sus")                     { return .init(calibratedHue: 0.240, saturation: 0.90, brightness: 1.00, alpha: 1) } // Gelbgrün
        if sfx.contains("6")                       { return .init(calibratedHue: 0.380, saturation: 0.85, brightness: 1.00, alpha: 1) } // Smaragd
        if sfx == "9"  || sfx.contains("13")       { return .init(calibratedHue: 0.060, saturation: 1.00, brightness: 1.00, alpha: 1) } // Rotoran.
        if sfx == "7"  || sfx.hasSuffix("7")       { return .init(calibratedHue: 0.076, saturation: 1.00, brightness: 1.00, alpha: 1) } // Orange
        if sfx.hasSuffix("m")                      { return .init(calibratedHue: 0.675, saturation: 0.80, brightness: 0.85, alpha: 1) } // Indigo
        return .init(calibratedHue: 0.08, saturation: 0.12, brightness: 1.0, alpha: 1)  // Warm-Weiß (Major)
    }

    // ── Modus 0: Quintenzirkel-Farben (Grundton → Hue, Typ → Helligkeit) ─
    private func chordColorFifths(for name: String) -> NSColor {
        let chroma = chordChroma(name)
        let sfx    = chordSuffix(name)
        // C G D A E B F# Db Ab Eb Bb F → Positionen 0…11 im Quintenzirkel
        let order: [Int] = [0, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10, 5]
        let pos = order.firstIndex(of: ((chroma % 12) + 12) % 12) ?? 0
        let hue = Double(pos) / 12.0
        let (sat, bri): (Double, Double) = {
            if sfx.contains("maj7") || sfx.contains("maj9") { return (0.85, 1.00) }
            if sfx.contains("m7b5") || sfx.contains("ø")    { return (1.00, 0.62) }
            if sfx.contains("m7")   || sfx.contains("m9")   { return (0.88, 0.78) }
            if sfx.contains("dim")                           { return (0.95, 0.50) }
            if sfx.hasSuffix("7") || sfx.contains("9")      { return (1.00, 0.95) }
            return (0.70, 0.92)
        }()
        return NSColor(calibratedHue: hue, saturation: sat, brightness: bri, alpha: 1)
    }
}
