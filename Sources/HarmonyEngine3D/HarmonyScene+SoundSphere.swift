import SceneKit
import AppKit
import HarmonyShared

// MARK: – HarmonyScene: Klangkugel (Pilot, chordVisualMode 5)
//
// Teil von `HarmonyScene`. Gestaltungsregeln: `SoundSphereDesign` (SceneKit-
// frei). Knotenaufbau (Teamübergabe „3DHarmonyEngine-Integration“):
//
//   container (Position, Name — unverändert wie bei allen Stilen)
//   ├─ sphere   Hülle; direktes Kind mit Material, `diffuse` = NSColor —
//   │           Anschluss für Leucht-/Ziel-Effekte (setChordHighlighted, …)
//   ├─ fog      Schlieren auf der Hülle: Maske (Alpha), nur Drehung animiert
//   ├─ volume   Volumennebel im Inneren (Strahlabtastung, 3D-Rauschen, treibt)
//   └─ facing   Billboard im Zentrum (zur Kamera)
//       ├─ motion   Innenleben, feste Neigung ~11°, atmet (8 s)
//       │   └─ ring_<n>  ein Torus je Note des Voicings
//       └─ label    Name + Kategorie, 0,36 R über dem Zentrum, zentriert
//
// Keine festen `renderingOrder`: sonst zeichnet SceneKit eine Schicht aller
// Kugeln vor der nächsten (alle Schriften zuletzt) und entfernte Namen liegen
// über näheren Kugeln. Ohne sie sortiert es je Objekt von hinten nach vorn;
// die additiven Schichten sind ohnehin reihenfolgeunabhängig.
//
// Auslösung bleibt unberührt: Positionen und Radien laufen weiter über
// InteractionRuntime/ProximityTracker; die Animation ist reine Darstellung.

extension HarmonyScene {

    /// Nebelmaske (256 × 128, Alpha = Nebel), einmal geladen.
    static let soundSphereFogMask: NSImage? = {
        guard let url = Bundle.module.url(forResource: "SoundSphereFogMask", withExtension: "png") else {
            print("⚠️  SoundSphereFogMask.png fehlt im Bundle")
            return nil
        }
        return NSImage(contentsOf: url)
    }()

    func makeSoundSphereNode(chord: ChordData, visR: CGFloat, phaseKey: String) -> SCNNode {
        let root = SCNNode()
        let hullRGB = SoundSphereDesign.hullColor(name: chord.name, midiNotes: chord.midiNotes)
        let hullColor = Self.nsColor(hullRGB)
        let phase = SoundSphereDesign.phase(for: phaseKey)

        // ── Hülle: additiv — dunkle Mitte, Randlicht pow(1 − |N·V|, 3) ─────
        // `diffuse` bleibt die NSColor (Anschluss); die Leucht-/Zieleffekte
        // ändern `emission`, das der Shader mit aufhellt.
        let hull = SCNSphere(radius: visR); hull.segmentCount = 48
        let hullMat = SCNMaterial()
        hullMat.lightingModel = .constant
        hullMat.diffuse.contents = hullColor                       // Anschluss: NSColor
        hullMat.emission.contents = hullColor.withAlphaComponent(0.22)
        hullMat.blendMode = .add
        hullMat.writesToDepthBuffer = false
        // Glow: die Effekte setzen emission = Farbe mit Alpha 0,22 (Ruhe) … 0,95;
        // dieses Alpha ist die Glow-Stärke (Ruhe → Faktor 1).
        hullMat.shaderModifiers = [.fragment: """
            float rim = pow(1.0 - saturate(abs(dot(_surface.normal, _surface.view))), 3.0);
            float glow = 0.62 + _surface.emission.a * 1.75;
            _output.color = float4(_surface.diffuse.rgb * (0.04 + rim * 1.10) * glow, 1.0);
            """]
        hull.materials = [hullMat]
        let sphereNode = SCNNode(geometry: hull)
        sphereNode.name = "sphere"
        root.addChildNode(sphereNode)

        // ── Nebelhülle: Maske, nur Drehung animiert ────────────────────────
        let fog = SCNSphere(radius: visR * 1.005); fog.segmentCount = 48
        let fogMat = SCNMaterial()
        fogMat.lightingModel = .constant
        fogMat.diffuse.contents = Self.nsColor(hullRGB * 0.6 + SIMD3(repeating: 0.4))
        fogMat.transparent.contents = Self.soundSphereFogMask
        fogMat.transparencyMode = .aOne
        fogMat.blendMode = .add
        // Die Maske trägt nur ~3–18 % Deckkraft (Alpha 7…46): auf 0…1 spreizen,
        // dann gedämpft addieren; zum Rand hin stärker (Silhouette).
        fogMat.shaderModifiers = [.fragment: """
            float m = smoothstep(0.03, 0.18, _surface.transparent.a);
            float rim = 1.0 - saturate(abs(dot(_surface.normal, _surface.view)));
            _output.color = float4(_surface.diffuse.rgb * m * (0.05 + 0.25 * rim * rim), 1.0);
            """]
        fogMat.writesToDepthBuffer = false
        fogMat.isDoubleSided = true
        fog.materials = [fogMat]
        let fogNode = SCNNode(geometry: fog)
        fogNode.name = "fog"
        fogNode.addAnimation(Self.swingAnimation(degrees: SoundSphereDesign.fogSwingDegrees, phase: phase),
                             forKey: "fogSwing")
        root.addChildNode(fogNode)

        // ── Volumennebel: Strahlabtastung durch das Kugelinnere ────────────
        // Nur mit High Quality: kostet beim Durchflug ~7 ms/Bild (M1 Pro,
        // 2560×1440); ältere GPUs bleiben bei der Maskenschicht.
        if settings.render.highQualityRendering {
            root.addChildNode(makeSoundSphereVolume(visR: visR, tint: hullRGB, phase: phase))
        }

        // ── Innenleben + Label, zur Kamera gerichtet ───────────────────────
        let facing = SCNNode()
        facing.name = "facing"
        let billboard = SCNBillboardConstraint(); billboard.freeAxes = .all
        facing.constraints = [billboard]
        root.addChildNode(facing)

        let motion = SCNNode()
        motion.name = "motion"
        motion.eulerAngles.x = CGFloat(SoundSphereDesign.interiorTiltDegrees * .pi / 180)
        let breathe = CABasicAnimation(keyPath: "scale")
        breathe.fromValue = SCNVector3(1, 1, 1)
        breathe.toValue = SCNVector3(1.04, 1.10, 1.04)
        breathe.duration = SoundSphereDesign.loopDuration / 2
        breathe.autoreverses = true
        breathe.repeatCount = .infinity
        breathe.timeOffset = phase
        breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        motion.addAnimation(breathe, forKey: "breathe")
        facing.addChildNode(motion)
        buildSoundSphereRings(into: motion, chord: chord, visR: visR)

        let label = SCNNode()
        label.name = "label"
        label.position = SCNVector3(0, visR * CGFloat(SoundSphereDesign.labelHeight), 0)
        facing.addChildNode(label)
        setSoundSphereLabel(label, title: chord.name, category: "AKKORD", visR: visR)

        return root
    }

    /// Volumennebel: Rückseiten der Kugel werden gezeichnet; der Shader tastet
    /// den Sichtstrahl zwischen Eintritt (oder Kamera, wenn sie innen ist) und
    /// Austritt ab und sammelt treibendes 3D-Rauschen (fbm) auf — dichter unter
    /// der Hülle, lockerer innen. Ergebnis additiv.
    func makeSoundSphereVolume(visR: CGFloat, tint: SoundSphereDesign.RGB, phase: Double) -> SCNNode {
        let sphere = SCNSphere(radius: visR * 0.995); sphere.segmentCount = 32
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = Self.nsColor(tint * 0.9 + SIMD3(repeating: 0.1))
        mat.cullMode = .front                 // Rückseiten: auch mit Kamera im Inneren
        // Additiv (leuchtender Nebel): unabhängig von der Zeichenreihenfolge —
        // sich durchdringende Kugeln flackern nicht. Alpha-Ausgaben mischt
        // SceneKit hier nicht verlässlich (Messung 21.11.2026).
        mat.blendMode = .add
        mat.writesToDepthBuffer = false
        mat.readsFromDepthBuffer = true
        mat.shaderModifiers = [.fragment: Self.volumeFogShader]
        mat.setValue(NSNumber(value: Float(visR * 0.995)), forKey: "fogRadius")
        mat.setValue(NSNumber(value: Float(phase)), forKey: "fogPhase")
        mat.setValue(NSNumber(value: 10), forKey: "fogSteps")
        sphere.materials = [mat]
        let node = SCNNode(geometry: sphere)
        node.name = "volume"
        return node
    }

    static let volumeFogShader = """
        #pragma arguments
        float fogRadius;
        float fogPhase;
        float fogSteps;

        #pragma declarations
        float he3dHash(float3 p) {
            p = fract(p * 0.3183099 + 0.1); p *= 17.0;
            return fract(p.x * p.y * p.z * (p.x + p.y + p.z));
        }
        float he3dNoise(float3 x) {
            float3 i = floor(x); float3 f = fract(x); f = f * f * (3.0 - 2.0 * f);
            return mix(mix(mix(he3dHash(i), he3dHash(i + float3(1,0,0)), f.x),
                           mix(he3dHash(i + float3(0,1,0)), he3dHash(i + float3(1,1,0)), f.x), f.y),
                       mix(mix(he3dHash(i + float3(0,0,1)), he3dHash(i + float3(1,0,1)), f.x),
                           mix(he3dHash(i + float3(0,1,1)), he3dHash(i + float3(1,1,1)), f.x), f.y), f.z);
        }
        float he3dFbm(float3 p) {
            float a = 0.5; float s = 0.0;
            // Zwei Ebenen: grobkörniger und halb so teuer (Stephan 21.11.2026).
            for (int k = 0; k < 2; k++) { s += a * he3dNoise(p); p = p * 2.03 + float3(1.7, 9.2, 3.1); a *= 0.5; }
            return s;
        }

        #pragma body
        float4x4 inv = scn_node.inverseModelViewTransform;
        float3 o = (inv * float4(0.0, 0.0, 0.0, 1.0)).xyz;
        float3 e = (inv * float4(_surface.position, 1.0)).xyz;
        float3 d = normalize(e - o);
        float R = fogRadius;
        float b = dot(o, d); float c = dot(o, o) - R * R; float h = max(b * b - c, 0.0);
        float t0 = max(-b - sqrt(h), 0.0);
        float t1 = -b + sqrt(h);
        // Nah/innen füllt die Kugel den Bildschirm: Schrittzahl dann senken
        // (Ruckeln beim Durchflug, Stephan 21.11.2026).
        float camR = length(o) / R;
        // Innen (Durchflug) nur 3 Schritte: die Kugel füllt dann das ganze Bild.
        float steps = camR < 1.0 ? 3.0 : fogSteps * mix(0.4, 1.0, smoothstep(1.0, 3.0, camR));
        int n = max(int(steps), 3);
        float dt = max(t1 - t0, 0.0) / float(n);
        float tm = scn_frame.time * 0.05 + fogPhase;
        float T = 1.0; float3 acc = float3(0.0);
        // Verwirbelung einmal je Strahl (nicht je Schritt): halbiert die Rauscharbeit.
        float3 qe = (o + d * t0) / R * 1.7;
        float3 warp = 0.55 * float3(he3dNoise(qe + 4.1), he3dNoise(qe + 8.3), he3dNoise(qe + 1.9));
        // Startversatz je Pixel gegen Stufen bei wenigen Schritten.
        float jitter = he3dHash(float3(_surface.position.xy * 37.0, scn_frame.time));
        for (int i = 0; i < n; i++) {
            float3 p = (o + d * (t0 + dt * (float(i) + jitter))) / R;   // Einheitskugel
            float r = length(p);
            float shell = smoothstep(0.45, 0.95, r);                    // Polster unter der Hülle
            float3 q = p * 2.4 + float3(tm, -tm * 0.6, tm * 0.35) + warp;
            float nv = he3dFbm(q) * 1.15;                               // 2 Ebenen: Spanne angleichen
            float dens = smoothstep(0.48, 0.70, nv) * (0.10 + 1.0 * shell);
            float a = 1.0 - exp(-dens * (dt / R) * 2.2);
            acc += T * a * _surface.diffuse.rgb * (0.6 + 1.2 * nv);
            T *= 1.0 - a;
            if (T < 0.04) { break; }
        }
        _output.color = float4(acc, 1.0);
        """

    /// Ringe neu aus dem Voicing (auch für einen Wechsel des Voicings zur Laufzeit).
    func buildSoundSphereRings(into motion: SCNNode, chord: ChordData, visR: CGFloat) {
        motion.childNodes.filter { $0.name?.hasPrefix("ring_") == true }.forEach { $0.removeFromParentNode() }
        for ring in SoundSphereDesign.rings(name: chord.name, midiNotes: chord.midiNotes) {
            let torus = SCNTorus(ringRadius: visR * CGFloat(ring.radius),
                                 pipeRadius: visR * (ring.isAccent ? 0.018 : 0.012))
            torus.ringSegmentCount = 64; torus.pipeSegmentCount = 8
            let mat = SCNMaterial()
            mat.lightingModel = .constant
            let c = Self.nsColor(ring.color)
            mat.diffuse.contents = NSColor.black
            mat.emission.contents = c
            mat.blendMode = .add
            mat.writesToDepthBuffer = false
            torus.materials = [mat]
            let node = SCNNode(geometry: torus)
            node.name = "ring_\(ring.note)"
            node.position = SCNVector3(0, visR * CGFloat(ring.y), 0)
            motion.addChildNode(node)
        }
    }

    /// Setzt oder ändert den Text des Labels und zentriert neu (z. B. Cmaj7 → C7).
    func setSoundSphereLabel(_ label: SCNNode, title: String, category: String, visR: CGFloat) {
        label.childNodes.forEach { $0.removeFromParentNode() }
        let titleNode = Self.centeredText(title, size: visR * 0.30, weight: .medium, alpha: 0.95)
        let categoryNode = Self.centeredText(category, size: visR * 0.085, weight: .semibold, alpha: 0.70)
        categoryNode.position.y -= visR * 0.17
        titleNode.name = "title"; categoryNode.name = "category"
        label.addChildNode(titleNode)
        label.addChildNode(categoryNode)
    }

    // MARK: – Hilfen

    private static func centeredText(_ string: String, size: CGFloat, weight: NSFont.Weight, alpha: CGFloat) -> SCNNode {
        let text = SCNText(string: string, extrusionDepth: 0)
        text.font = NSFont.systemFont(ofSize: 10, weight: weight)   // Glyphen in 10 pt, dann skaliert
        text.flatness = 0.1
        let mat = SCNMaterial()
        mat.lightingModel = .constant
        mat.diffuse.contents = NSColor(white: 1, alpha: alpha)
        mat.writesToDepthBuffer = false
        text.materials = [mat]
        let node = SCNNode(geometry: text)
        let (mn, mx) = text.boundingBox
        let scale = size / 10
        node.scale = SCNVector3(scale, scale, scale)
        node.pivot = SCNMatrix4MakeTranslation((mn.x + mx.x) / 2, (mn.y + mx.y) / 2, 0)
        return node
    }

    private static func swingAnimation(degrees: SIMD3<Double>, phase: Double) -> CAAnimation {
        let rad = degrees * .pi / 180
        let anim = CAKeyframeAnimation(keyPath: "eulerAngles")
        // Lissajous-artiger Schwenk über eine 8-s-Schleife, glatt geschlossen.
        let steps = 16
        anim.values = (0...steps).map { i -> NSValue in
            let t = Double(i) / Double(steps) * 2 * .pi
            return NSValue(scnVector3: SCNVector3(rad.x * sin(t), rad.y * sin(2 * t + 0.7), rad.z * sin(t + 1.9)))
        }
        anim.duration = SoundSphereDesign.loopDuration
        anim.repeatCount = .infinity
        anim.timeOffset = phase
        anim.calculationMode = .cubic
        return anim
    }

    static func nsColor(_ c: SoundSphereDesign.RGB) -> NSColor {
        NSColor(srgbRed: CGFloat(max(0, min(1, c.x))), green: CGFloat(max(0, min(1, c.y))),
                blue: CGFloat(max(0, min(1, c.z))), alpha: 1)
    }
}
