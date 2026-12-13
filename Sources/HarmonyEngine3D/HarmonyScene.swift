import SceneKit
import AppKit
import Combine
import HarmonyShared

// MARK: – ChordPositionEntry / resolveChordPositionMap
//
// Reine, SceneKit-freie Hilfsfunktion für `HarmonyScene.buildChordPositionMap()`
// (Runde 038 / V-00b, Fable-5-Review Finding A8). Existieren mehrere
// sichtbare Instanzen desselben Akkordnamens (Chunk-Streaming erzeugt das
// systematisch), entschied vorher die prozesszufällige Dictionary-
// Iterationsreihenfolge von `chordNodes` per Last-Writer-Wins, welche
// Position gewinnt — dieselbe Eingabe konnte je nach Prozessstart zu einem
// anderen Autopilot-Ziel führen. `resolveChordPositionMap` sortiert die
// Einträge zuerst deterministisch nach `key` (Szenen-eindeutiger Node-
// Schlüssel) und lässt danach den letzten gewinnen — welche Instanz konkret
// gewinnt, ist weiterhin beliebig, aber bei gleicher Eingabe immer
// dieselbe. Keine SceneKit-Abhängigkeit, direkt ohne HarmonyScene-Instanz
// testbar.

struct ChordPositionEntry {
    let key:      String
    let name:     String
    let position: simd_float3
    let visible:  Bool
}

func resolveChordPositionMap(entries: [ChordPositionEntry]) -> [String: simd_float3] {
    var map: [String: simd_float3] = [:]
    for entry in entries.sorted(by: { $0.key < $1.key }) where entry.visible {
        map[entry.name] = entry.position
    }
    return map
}

// MARK: – HarmonyScene

final class HarmonyScene: SCNScene {

    private(set) var cameraNode = SCNNode()

    // ── Dynamische Node-Pools ────────────────────────────────────────────
    private(set) var chordNodes:      [String: SCNNode] = [:]
    private(set) var bassPortalNodes: [String: SCNNode] = [:]
    private(set) var cloudNodes:      [String: SCNNode] = [:]

    // ── Akkord-Anker-Registry (Phase 3.9.3a) ─────────────────────────────
    // Entkoppelt von chordNodes (SCNNode-Referenzen für Rendering).
    // Wird beim Platzieren eines Akkordnodes einmal gesetzt, beim Unload gelöscht.
    // Einzige Quelle für musikalische Akkordpositionen (Trigger, Kandidatenwahl,
    // Magnetziel, Autopilot-Positionsmap). SCNNode.position/simdWorldPosition
    // bleibt für Rendering/Sichtbarkeit erlaubt, ist aber nicht mehr Datenquelle
    // für harmonische Logik — künftige Render-Bewegung/Morphing kann Trigger
    // und Kandidatenwahl damit nicht mehr versehentlich beeinflussen.
    private var chordAnchorPositions: [String: simd_float3] = [:]

    // ── Akkord-Render-Offset-Registry (Phase 3.9.3a, Runde 009) ──────────
    // Rein visueller Versatz zur Anker-Position. Default .zero — für diese
    // Runde wird nirgends ein Nicht-Null-Offset gesetzt, die sichtbare Welt
    // bleibt unverändert. Infrastruktur für künftiges Morphing (Phase 3.9.4+).
    // Musikalische Logik darf hierauf niemals zugreifen — nur die Render-
    // Position-Helfer (chordRenderPosition/applyChordRenderPosition) lesen sie.
    private var chordRenderOffsets: [String: simd_float3] = [:]

    /// Render-Position eines Akkordnodes: Anker + visueller Offset.
    /// nil wenn kein Anker vorhanden (Node nicht/nicht mehr registriert).
    private func chordRenderPosition(for key: String) -> simd_float3? {
        guard let anchor = chordAnchorPositions[key] else { return nil }
        return anchor + (chordRenderOffsets[key] ?? .zero)
    }

    /// Setzt SCNNode.position aus anchor + offset. No-op wenn Node oder Anker fehlt.
    private func applyChordRenderPosition(key: String) {
        guard let node = chordNodes[key], let renderPos = chordRenderPosition(for: key) else { return }
        node.position = SCNVector3(renderPos)
    }

    /// Setzt den visuellen Render-Offset eines Akkordnodes und wendet ihn sofort an.
    private func setChordRenderOffset(_ offset: simd_float3, for key: String) {
        chordRenderOffsets[key] = offset
        applyChordRenderPosition(key: key)
    }

    // ── Harmonischer Impuls + Nachbarschafts-Antwort (Phase 3.9.4a) ──────
    // Erster Verbraucher von chordRenderOffsets: wenn ein Akkord aktiviert wird,
    // bekommen seine gewichteten Nachbarn im aktiven Layer einen kurzen, zerfallenden
    // Render-Offset in Richtung des Impulsursprungs. Rein visuell — Trigger, Distanzen,
    // Kandidatenwahl und Notes lesen ausschließlich chordAnchorPositions und werden von
    // hier nie beeinflusst. Nur im JSON-Web-Modus aktiv (echtes Graph/Layer-Wissen aus
    // jsonWebMap); ohne Map-Info bleibt triggerHarmonicImpulse ein stabiler No-op.
    struct ChordImpulse {
        var amplitude: Float        // 0...1, zerfällt linear auf 0
        var direction: simd_float3  // normiert, vom Nachbarn zum Impulsursprung
    }
    private var chordImpulses: [String: ChordImpulse] = [:]

    private let impulseMaxNeighbors:   Int   = 4      // harte Obergrenze gleichzeitig aktiver Nachbarn
    private let impulseDecayDuration:  Float = 0.9    // Sekunden bis Amplitude 0
    private let impulseMaxOffset:      Float = 6.0    // Einheiten Auslenkung bei Amplitude 1.0

    /// Löst einen Impuls auf die gewichteten Nachbarn von `activatedKey` aus.
    /// Gewichtung aus Graph (Kante vorhanden) + Layer (aktiver Layer) + Relation
    /// (edge.weight) + Distanz. Deterministische Nachbarauswahl bei Gleichstand
    /// (Score absteigend, dann Node-Key aufsteigend).
    private func triggerHarmonicImpulse(from activatedKey: String) {
        guard let map = jsonWebMap,
              let activeAnchor = chordAnchorPositions[activatedKey],
              let activeName   = chordDataMap[activatedKey]?.name
        else { return }   // kein Map-Wissen → stabiler No-op

        struct Scored { let key: String; let score: Float }
        var scored: [Scored] = []
        for edge in map.edges where edge.layers.contains(jsonWebLayer) {
            let neighborName: String?
            if edge.source == activeName {
                neighborName = edge.target
            } else if !edge.directed && edge.target == activeName {
                neighborName = edge.source
            } else {
                neighborName = nil
            }
            guard let nName = neighborName else { continue }
            let neighborKey = "chord_json_\(nName)"
            guard neighborKey != activatedKey,
                  let node = chordNodes[neighborKey], node.opacity > 0.5,
                  let nAnchor = chordAnchorPositions[neighborKey]
            else { continue }

            let dist = simd_distance(activeAnchor, nAnchor)
            guard dist > 0.001 else { continue }
            let score = edge.weight / (1.0 + dist / 100.0)
            scored.append(Scored(key: neighborKey, score: score))
        }

        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.key < $1.key }

        for s in scored.prefix(impulseMaxNeighbors) {
            guard let nAnchor = chordAnchorPositions[s.key] else { continue }
            let direction = simd_normalize(activeAnchor - nAnchor)
            chordImpulses[s.key] = ChordImpulse(amplitude: min(s.score, 1.0), direction: direction)
        }
    }

    /// Zerfall + Anwendung aller aktiven Impulse (Render-Thread, einmal pro Frame).
    /// Erst Updates/Removals sammeln, dann mutieren — lesbarer und robuster als eine
    /// Mutation von `chordImpulses` während der eigenen Iteration (Runde 011, Review-Hinweis).
    private func updateHarmonicImpulses(deltaTime dt: Float) {
        guard !chordImpulses.isEmpty else { return }

        var expired: [String] = []
        var updated: [String: ChordImpulse] = [:]
        for (key, impulse) in chordImpulses {
            let newAmplitude = impulse.amplitude - dt / impulseDecayDuration
            if newAmplitude <= 0 {
                expired.append(key)
            } else {
                updated[key] = ChordImpulse(amplitude: newAmplitude, direction: impulse.direction)
            }
        }

        // morphingIntensity (Phase 3.9.4c) — reiner Render-Multiplikator. Bei 0.0 fällt der
        // Offset auf .zero, der Zerfall selbst (chordImpulses-State) läuft unverändert weiter,
        // damit ein späteres Hochregeln des Reglers ohne Neuauslösung sofort sichtbar wird.
        let morphing = Float(settings.render.morphingIntensity)

        for key in expired {
            chordImpulses.removeValue(forKey: key)
            setChordRenderOffset(.zero, for: key)
        }
        for (key, impulse) in updated {
            chordImpulses[key] = impulse
            setChordRenderOffset(impulse.direction * (impulse.amplitude * impulseMaxOffset * morphing), for: key)
        }
    }

    // ── Licht-Flash bei Akkord-Trigger ───────────────────────────────────
    let chordFlashNode = SCNNode()

    // ── Direktionales Hauptlicht (für Qualitäts-Toggle) ──────────────────
    var directionalLightNode: SCNNode?

    private(set) var chordDataMap:   [String: ChordData] = [:]
    private var portalBassNote:      [String: Int]        = [:]

    // ── Gesendete MIDI-Noten (Phase 3.9.1a) ──────────────────────────────
    // Snapshot der tatsächlich oktavverschobenen, gesendeten Noten – getrennt von
    // chordDataMap/portalBassNote, da CH3 (chordToneProvider) weiterhin die
    // unverschobenen Basisnoten von chordDataMap braucht und selbst verschiebt.
    // noteOff liest ausschließlich hier – nie aus der aktuellen AppSettings-Oktavlage
    // rekonstruiert, da chordOctaveShift/bassOctaveShift sich während eine Note
    // klingt geändert haben könnte (führte sonst zu hängenden Noten).
    // Chord-Snapshot lebt seit Runde 026 / E-06a in interactionRuntime,
    // Bass-Snapshot seit Runde 027 / E-06b ebenfalls (siehe
    // InteractionRuntime.bassOutputNote(forKey:)).

    // ── Bass-Portal-Triggergeometrie ─────────────────────────────────────
    // Entkoppelt von bassPortalNodes (SCNNode-Referenzen für Rendering).
    // Wird beim Platzieren eines Portals geschrieben und beim Unload gelöscht.
    // updatePortalProximity liest ausschließlich hier — kein simdWorldPosition-Zugriff.
    //
    // Inhalt: Weltposition des Ringmittelpunkts (= Container-Origin).
    // Triggerzone: Kugel-Hitbox mit Radius portalTrigger um diesen Punkt.
    // Die visuelle Ringform (SCNTorus) ist bewusst NICHT die Triggergeometrie.
    // Prinzip: innerhalb des Radius = aktiv, außerhalb = inaktiv. Keine Richtungslogik.
    private var bassPortalPositions: [String: simd_float3] = [:]

    // ── Interaction-Runtime (Proximity + Trigger für alle drei Kanäle) ────
    // SceneKit-frei, besitzt TriggerEngine je Kanal + VoiceLeadingEngine
    // (Chord, Runde 026 / E-06a) + MelodyEngine (Cloud, Runde 027 / E-06b).
    // HarmonyScene behält nur noch die Render-/Positions-Datenschicht
    // (chordDataMap/chordAnchorPositions/bassPortalPositions/cloudNodes/
    // portalBassNote) und die SceneKit-Helfer, siehe InteractionRuntime.swift.
    private(set) var interactionRuntime = InteractionRuntime()

    // ── Einstellungen dieses Frames (R8-0a) ──────────────────────────────
    // Eine unveränderliche Kopie pro Frame, geholt in `beginFrame()` am
    // Anfang von `renderer(_:updateAtTime:)`. Alle Lesezugriffe der Szene
    // gehen hierhin, nie live auf `AppSettings` (Main schreibt dort).
    // Geschrieben nur in init und beginFrame (Render-Thread).
    private(set) var settings: SettingsSnapshot = AppSettings.shared.currentSnapshot()

    /// Holt die Einstellungskopie für den kommenden Frame. Einziger Aufrufer:
    /// `SceneKitView.Coordinator.renderer(_:updateAtTime:)`, vor allem anderen;
    /// dieselbe Kopie geht von dort auch an den FlightController.
    ///
    /// Einstellungsabhängige Neuaufbauten, die sofort greifen sollen, leitet
    /// die Szene hier aus dem Vergleich alt/neu ab, statt sie sich von Main
    /// einreihen zu lassen: ein von Main eingereihter Befehl könnte sonst
    /// noch im laufenden Frame mit der alten Kopie verbraucht werden
    /// (Codex-Gegenbeispiel R8-0a, Kanten bleiben aus).
    func beginFrame() {
        // Reihenfolge ist Vertrag: erst die Inbox abholen, dann die Kopie
        // lesen. Jeder abgeholte Befehl wurde vor diesem Lesen eingereiht und
        // sieht damit mindestens die Einstellungen seiner Entstehung (auch ein
        // Chunk-Rebuild, dessen Frame länger als der 400-ms-Debounce stand).
        let incoming = inbox.drain()
        let previous = settings
        settings = AppSettings.shared.currentSnapshot()
        schedule.admit(incoming)
        schedule.admit(Self.renderCommands(settingsChangedFrom: previous, to: settings))
    }

    /// Befehle, die eine Einstellungsänderung zwischen zwei Frame-Kopien sofort
    /// auslöst. Bisher nur die Kantenanzeige; Chunk-Neuaufbauten bleiben bewusst
    /// beim 400-ms-entprellten Publisher (Schieberegler sollen nicht pro Frame
    /// neu bauen).
    static func renderCommands(settingsChangedFrom old: SettingsSnapshot,
                               to new: SettingsSnapshot) -> [RenderCommand] {
        var commands: [RenderCommand] = []
        if new.render.showNetworkEdges != old.render.showNetworkEdges {
            commands.append(.edgeRebuild)
        }
        return commands
    }

    // ── Frame-Treiber (R8-0a) ───────────────────────────────────────────
    // Genau ein Treiber darf die Szene fortschreiben. `runFrame` serialisiert
    // zusätzlich die Frames selbst: ein abgelöster Treiber, dessen Callback
    // gerade läuft, überlappt nie mit dem Frame seines Nachfolgers.
    private let activeFrameDriver = LockedValue<UUID?>(nil)
    private let frameLock = NSLock()

    /// Dauerhaft stillgelegt (Weltwechsel, R8-UI-3); nur unter `frameLock`
    /// geschrieben.
    private let retired = LockedValue(false)

    /// Weltwechsel (Main): wartet einen laufenden Frame ab (dieselbe Sperre
    /// wie `runFrame`), legt die Szene dauerhaft still und beendet ihre Abos.
    /// Danach läuft kein Frame und kein Szenen-Callback dieser Welt mehr.
    func retire() {
        frameLock.lock()
        retired.set(true)
        activeFrameDriver.set(nil)
        frameLock.unlock()
        settingsCancellables.removeAll()
    }

    var isRetired: Bool { retired.get() }

    /// Meldet einen neuen Treiber an; ein bisheriger ist damit abgelöst.
    /// Eine stillgelegte Szene nimmt keinen Treiber mehr an.
    func registerFrameDriver() -> UUID {
        let id = UUID()
        frameLock.lock()
        if !retired.get() { activeFrameDriver.set(id) }
        frameLock.unlock()
        return id
    }

    /// Meldet `id` ab, falls er noch der aktive Treiber ist.
    func releaseFrameDriver(_ id: UUID) {
        activeFrameDriver.mutate { if $0 == id { $0 = nil } }
    }

    /// Führt `body` als Frame aus, wenn `driver` der aktive Treiber ist.
    /// - Returns: false, wenn der Treiber abgelöst ist (nichts ausgeführt).
    @discardableResult
    func runFrame(driver: UUID, _ body: () -> Void) -> Bool {
        frameLock.lock()
        defer { frameLock.unlock() }
        guard !retired.get(), activeFrameDriver.get() == driver else { return false }
        body()
        return true
    }

    /// Ein vollständiger Frame ohne SceneKit-Typen beim Aufrufer: Kopie holen,
    /// Befehle anwenden, Nähe auswerten — dieselbe Reihenfolge wie im
    /// Renderer-Delegate. Für Tests und künftige Treiber ohne SCNView.
    func advanceFrame(cameraPosition: simd_float3, deltaTime: Float) {
        beginFrame()
        updateProximity(cameraPosition: SCNVector3(cameraPosition), deltaTime: deltaTime)
    }

    // ── Chord-Pool + Kanten ──────────────────────────────────────────────
    private var allChords: [ChordData] = []
    private var allEdges:  [EdgeData]  = []   // für Autopilot + Verbindungslinien

    // ── Autopilot-Engine (HarmonyShared, kein SceneKit) ──────────────────
    // private(set): SceneKitView liest targetPosition direkt, ohne SCNVector3-Konvertierung
    private(set) var autopilotEngine = AutopilotEngine()
    /// Name des nächsten Akkords (für HUD)
    var autopilotNextChordName: String { autopilotEngine.targetChordName }

    // ── Netzwerk-Verbindungslinien ────────────────────────────────────────
    private var edgesNode: SCNNode?

    // ── Melodie-Presets ──────────────────────────────────────────────────
    //
    //  MelodyEngine (Presets/Skalen/Voice-Leading) lebt seit Runde 027 /
    //  E-06b in interactionRuntime. Der Wechsel kommt als RenderCommand und
    //  wird auf dem Render-Thread angewendet (R8-0a), danach feuert der Callback.
    //  Umschalten per L1 / R1 am Controller (OutputCoordinator verdrahtet das).

    var currentMelodyPresetName: String { interactionRuntime.currentMelodyPresetName }

    /// Von jedem Thread aufrufbar (L1/R1 kommen auf Main): reiht den Wechsel
    /// nur ein. Ausgeführt wird er beim nächsten Drain auf dem Render-Thread,
    /// dem einzigen Besitzer von `interactionRuntime` (R8-0a).
    func requestMelodyPresetStep(_ delta: Int) {
        submitFromOutside(.melodyPresetStep(delta))
    }

    private func applyMelodyPresetStep(_ delta: Int) {
        guard delta != 0 else { return }
        let name = delta > 0 ? interactionRuntime.nextMelodyPreset()
                             : interactionRuntime.prevMelodyPreset()
        onMelodyPresetChanged?(name)
    }

    // ── Chunk-System ─────────────────────────────────────────────────────
    private(set) var loadedChunks: [ChunkCoord: [SCNNode]] = [:]
    private var lastChunkCenter = ChunkCoord(x: Int.max, y: Int.max, z: Int.max)
    private var chunkLoadQueue: [ChunkCoord] = []   // gestaffelt: max 2 pro Frame

    // Chunk-Berechnungslogik (SceneKit-frei, deterministisch).
    // chunkSize und loadRadius werden zentral hier gehalten.
    private let chunkLogic = ChunkLogic(chunkSize: 160.0, loadRadius: 3)

    // ── Trigger-Radien: live aus AppSettings ─────────────────────────────
    private var chordTrigger:  CGFloat { CGFloat(settings.harmony.chordTrigger)  }
    private var portalTrigger: CGFloat { CGFloat(settings.harmony.portalTrigger) }
    private var cloudTrigger:  CGFloat { CGFloat(settings.harmony.cloudTrigger)  }

    // ── Combine-Abonnements ───────────────────────────────────────────────
    private var settingsCancellables = Set<AnyCancellable>()

    // ── Render-Commands (Runde 025 / E-05, Reihenfolge R8-0a) ─────────────
    // Zwei Wege, streng getrennt:
    //   - `inbox`: einziger Eingang von außen (Main-Sinks, L1/R1), von jedem
    //     Thread über `submitFromOutside(_:)`. Abgeholt genau einmal pro Frame
    //     in `beginFrame()`.
    //   - `schedule`: render-lokale, geordnete Liste des Frames; interne
    //     Kaskaden (reload → visibilityRebuild, Chunk-Load → edgeRebuild)
    //     kommen über `enqueueRenderCommand(_:)` direkt hierher.
    // Siehe RenderCommandSchedule in RenderCommand.swift.
    private let inbox = RenderCommandQueue()
    private var schedule = RenderCommandSchedule()

    /// Nur Render-Thread (oder Aufbau vor dem ersten Frame).
    private func enqueueRenderCommand(_ command: RenderCommand) {
        schedule.admit([command])
    }

    /// Von jedem Thread: Befehl für den nächsten Frame einreihen.
    func submitFromOutside(_ command: RenderCommand) {
        inbox.enqueue(command)
    }

    private var curatedNetworkFilename   = ""             // aktiver kuratierter Layout-Typ
    // Kamera-Reset nach Netzwerkwechsel: SceneKitView liest und wendet auf FlightState an
    private(set) var pendingCameraReset: simd_float3? = nil

    func consumePendingCameraReset() -> simd_float3? {
        defer { pendingCameraReset = nil }
        return pendingCameraReset
    }

    /// Kamera-Reset anfordern und Trigger-Sicherung scharf stellen (Phase 3.9.1d).
    /// Trigger bleiben gesperrt, bis sich die Kamera nach dem Reset um
    /// triggerArmDistance vom neuen Startpunkt entfernt hat. Der eigentliche
    /// pendingCameraReset-Wert wird erst beim Drain von .cameraReset gesetzt
    /// (Runde 025 / E-05) — triggersArmed/armReferencePos bleiben bewusst
    /// synchron mit dem Aufruf, nicht mit dem späteren Drain.
    private func requestCameraReset(_ pos: simd_float3) {
        enqueueRenderCommand(.cameraReset(pos))
        triggersArmed      = false
        armReferencePos    = nil
    }

    // ── Kuratierter Modus (Status Quo Easter Egg) ─────────────────────────
    // Statt unendlichem Raum: feste Bühnen-Aufstellung mit wenigen Objekten
    private(set) var curatedMode       = false
    private let curatedCoord           = ChunkCoord(x: 999999, y: 999999, z: 999999)

    // ── JSON-Web-Modus (Entwicklungsmodus ab v1) ───────────────────────────
    // Wenn eine HarmonyMap übergeben wird, wird die 3D-Welt direkt aus dem
    // JSON erzeugt statt aus dem Chunk-System. Das Chunk-System und der
    // Settings-Netzwerkwechsel werden dann vollständig überbrückt.
    // jsonWebMap = nil → klassischer Chunk-Betrieb (Fallback unberührt).
    private var jsonWebMap:  HarmonyMap? = nil
    private var jsonWebMode: Bool        { jsonWebMap != nil }
    private let jsonWebCoord             = ChunkCoord(x: 888888, y: 888888, z: 888888)

    // Aktiver Layer für den JSON-Web-Modus (Phase 3.9.3b). Bestimmt, welche Nodes
    // der Map überhaupt gebaut/getriggert werden — siehe HarmonyMap.activeNodeIDs(in:).
    private var jsonWebLayer: String = "functional"

    // ── Spawn-Sicherheit (Phase 3.9.1d) ─────────────────────────────────
    // Nach einem Kamera-Reset darf kein Trigger sofort im selben Startzustand
    // feuern, nur weil die neue Position zufällig in einem Trigger-Radius liegt.
    // Gesperrt bis die Kamera sich um triggerArmDistance vom Reset-Punkt entfernt hat.
    private var triggersArmed:    Bool = true
    private var armReferencePos:  simd_float3? = nil
    private let triggerArmDistance: Float = 5.0

    // ── Magnetismus-Ziel (Phase 4.3) ─────────────────────────────────────
    // Einzige Quelle der Wahrheit: die Node-ID der letzten HarmonicDecision.
    // Gesetzt/gelöscht in applyHarmonicDecision(), ausschließlich auf dem Render-Thread.
    // Kein Pending-Flag nötig, da onGraphHook synchron auf dem Render-Thread feuert.
    //
    // magnetTargetPosition ist eine computed property — kein eigener Zustand.
    // Sie liest die Anker-Position aus chordAnchorPositions (Phase 3.9.3a),
    // nicht mehr die live simdWorldPosition des Render-Nodes.
    // Ist der Anker nicht (mehr) vorhanden, liefert sie automatisch nil.
    private var currentMagnetNodeID: String? = nil

    // Statischer (nicht-positionaler) Anteil des aktuellen Magnet-Einflusses (Phase 4.2a,
    // erweitert um fieldKind/relationTypes in Phase 4.2b).
    // Gemeinsam mit currentMagnetNodeID in applyHarmonicDecision() gesetzt/gelöscht.
    // Die Zielposition bleibt weiterhin live aus chordAnchorPositions abgeleitet
    // (siehe magnetInfluence) — hier wird nur das Profil/Score/Feld-Ergebnis der zuletzt
    // gewählten HarmonicCandidate gehalten.
    private var currentMagnetProfile: (
        rateMultiplier: Float, maxAngularSpeedMultiplier: Float,
        score: Float, preset: MagnetProfile.Preset?,
        fieldKind: HarmonicMagnetFieldKind, relationTypes: [RelationType],
        effectiveRange: Float, intensity: Float, isEnabled: Bool
    )? = nil

    /// Aktuelle Magnet-Zielposition — aus chordAnchorPositions abgeleitet, nie gespeichert.
    /// nil wenn kein Ziel aktiv oder der Anker nicht mehr vorhanden ist.
    var magnetTargetPosition: simd_float3? {
        guard let id = currentMagnetNodeID else { return nil }
        return chordAnchorPositions[id]
    }

    /// Aktueller Magnet-Einfluss für FlightController (Phase 4.2a, Feldklassifikation
    /// Phase 4.2b) — bündelt Zielposition (live aus chordAnchorPositions) und die
    /// Profil-/Feld-/Score-Multiplikatoren der zuletzt gewählten HarmonicCandidate in
    /// einem Wert, damit beide nie auseinanderlaufen können.
    /// nil wenn kein Ziel aktiv oder der Anker nicht mehr vorhanden ist.
    var magnetInfluence: HarmonicMagnetInfluence? {
        guard let id = currentMagnetNodeID,
              let pos = chordAnchorPositions[id],
              let profile = currentMagnetProfile else { return nil }
        return HarmonicMagnetInfluence(
            target:                    pos,
            rateMultiplier:            profile.rateMultiplier,
            maxAngularSpeedMultiplier: profile.maxAngularSpeedMultiplier,
            score:                     profile.score,
            preset:                    profile.preset,
            fieldKind:                 profile.fieldKind,
            relationTypes:             profile.relationTypes,
            effectiveRange:            profile.effectiveRange,
            intensity:                 profile.intensity,
            isEnabled:                 profile.isEnabled
        )
    }

    // ── Callbacks ────────────────────────────────────────────────────────
    var onChordActivated:         ((ChordData) -> Void)?
    var onChordDeactivated:       ((ChordData) -> Void)?
    var onBassNoteOn:             ((Int) -> Void)?
    var onBassNoteOff:            ((Int) -> Void)?
    var onMelodyNote:             ((Int) -> Void)?
    var onMelodyNoteWithVelocity: ((Int, UInt8) -> Void)?
    var onMelodyNoteOff:          ((Int) -> Void)?
    var onMelodyPresetChanged:    ((String) -> Void)?

    // Annäherungs-Callbacks: (label, proximity 0…1), feuern jeden Frame
    var onNearestChord:  ((String, Float) -> Void)?
    var onNearestPortal: ((String, Float) -> Void)?
    var onNearestCloud:  ((String, Float) -> Void)?

    // Radar-Snapshot-Callback: kontinuierlich (~10 Hz), nur für Debug-Anzeige.
    // Parameter: (localNodes, playerPosition, magnetTarget).
    // magnetTarget = magnetTargetPosition (computed: currentMagnetNodeID → chordAnchorPositions[id]).
    // Aufgerufen auf dem Render-Thread — AppModel dispatcht auf Main Thread.
    // Kein Inhalt außerhalb des App Layers nutzt diesen Callback.
    var onRadarSnapshot: (([LocalNode], simd_float3, simd_float3?) -> Void)?

    // Frame-Zähler für Radar-Throttle (6 Frames ≈ 10 Hz bei 60 fps)
    private var radarFrameCounter = 0

    // graphSuggest wurde hier als temporärer Test entfernt (3.9.0 → 3.9.1).
    // Harmonische Logik soll lokal auf bestehende Nodes wirken, nicht über
    // verzögerte Neuerzeugung in Chunks. Standardmechanismus: Phase 4.3 (Magnetismus).
    // Bis dahin bleibt die Chunk-Generierung von der GraphEngine unbeeinflusst.

    /// Töne des aktuell aktiven Akkords – für Chord-Tone-Spieler am linken Stick
    private var activeChordNotes: [Int] {
        guard let name = interactionRuntime.activeKey,
              let data = chordDataMap[name] else { return [] }
        return data.midiNotes
    }

    /// Töne des nächsten Akkords (aktiv ODER nur in der Annäherungs-Zone).
    /// Damit ist der linke Stick schon benutzbar bevor der Trigger ausgelöst wird.
    /// Render-Thread-intern; nach außen nur über `publishedNearestChordNotes`.
    private var nearestChordNotesNow: [Int] {
        if let name = interactionRuntime.activeKey,   let data = chordDataMap[name] { return data.midiNotes }
        if let name = interactionRuntime.lastApproachKey, let data = chordDataMap[name] { return data.midiNotes }
        return []
    }

    /// Von der Szene am Ende jedes Frames abgelegte Kopie von
    /// `nearestChordNotesNow` (R8-0a). Der linke Stick (Main) liest nur diese
    /// Kopie, nie `interactionRuntime`/`chordDataMap` direkt.
    private let publishedNearestChordNotes = LockedValue<[Int]>([])

    /// Thread-sicher: Akkordtöne des nächsten Akkords, Stand letzter Frame.
    var nearestChordNotes: [Int] { publishedNearestChordNotes.get() }

    /// Alle aktuell geladenen Akkord-Nodes als SceneKit-freie LocalNode-Liste.
    /// Anker-Position und Spieler-Distanz werden hier berechnet (Phase 3.9.3a:
    /// Position kommt aus chordAnchorPositions, nicht mehr aus dem Render-Node).
    /// Wird von RuntimeHarmonik für die lokale Kandidatenauswahl genutzt.
    /// Aufgerufen auf dem Render-Thread.
    ///
    /// HarmonyScene applies runtime decisions but does not decide harmonic strategy.
    var localChordNodes: [LocalNode] {
        let camPos = cameraNode.simdWorldPosition
        return chordNodes.compactMap { (key, _) in
            guard let chordData = chordDataMap[key], let pos = chordAnchorPositions[key] else { return nil }
            let dist = simd_distance(pos, camPos)
            return LocalNode(id: key, chordName: chordData.name, position: pos, distance: dist)
        }
    }

    // Kandidaten-Glow-Zustand (Logik weiter unten, Weltprojektion).
    private struct CandidateGlow { var amplitude: Float }  // 0...1, zerfällt linear auf 0
    private var chordCandidateGlow: [String: CandidateGlow] = [:]

    // MARK: – RuntimeHarmonik-Schnittstelle

    /// Konsumiert eine HarmonicDecision und setzt currentMagnetNodeID + currentMagnetProfile.
    ///
    /// Aufgerufen auf dem Render-Thread (via onChordActivated → OutputCoordinator → onGraphHook).
    /// HarmonyScene wendet die Entscheidung an — sie trifft keine eigene Harmonieentscheidung.
    ///
    /// Nur Node-ID + Profil-Multiplikatoren werden gespeichert. Die Position wird nie
    /// persistent gehalten — magnetTargetPosition/magnetInfluence leiten sie bei jedem
    /// Zugriff live aus chordAnchorPositions ab.
    func applyHarmonicDecision(_ decision: HarmonicDecision) {
        applyCandidateGlow(candidates: decision.candidates)

        switch decision.strategy {

        case .magnetismCandidate:
            // decision.selectedNodeID ist stets candidates.first?.nodeID (RuntimeHarmonik-Invariante,
            // Phase 3.9.4b) — best trägt daher konsistent die Profil-/Score-Daten desselben Kandidaten.
            guard let nodeID = decision.selectedNodeID,
                  let best = decision.candidates.first, best.nodeID == nodeID else {
                currentMagnetNodeID = nil
                currentMagnetProfile = nil
                print("[Magnetism] cleared (selectedNodeID nil)")
                return
            }
            // Anker ist die alleinige Datenquelle (Phase 3.9.3a) — kein Fallback auf
            // Render-Position. Fehlt der Anker, gilt der Kandidat als nicht vorhanden.
            guard let anchorPos = chordAnchorPositions[nodeID] else {
                currentMagnetNodeID = nil
                currentMagnetProfile = nil
                print("[Magnetism] cleared (no anchor for \(nodeID))")
                return
            }
            currentMagnetNodeID = nodeID
            currentMagnetProfile = (
                rateMultiplier:            best.magnetRateMultiplier,
                maxAngularSpeedMultiplier: best.magnetAngularSpeedMultiplier,
                score:                     best.score,
                preset:                    best.magnetPreset,
                fieldKind:                 best.magnetFieldKind,
                relationTypes:             best.relationTypes,
                effectiveRange:            best.effectiveRange,
                intensity:                 decision.magnetConfig.intensity,
                isEnabled:                 decision.magnetConfig.isEnabled
            )
            let dist = simd_distance(anchorPos, cameraNode.simdWorldPosition)
            let relStr = best.relationTypes.map { $0.rawValue }.joined(separator: "+")
            print("[Magnetism] active  target: \(nodeID)  distance: \(String(format: "%.0f", dist)) m"
                + "  preset: \(best.magnetPreset?.rawValue ?? "–")"
                + "  field: \(best.magnetFieldKind.rawValue) [\(relStr)]"
                + "  rate×\(String(format: "%.2f", best.magnetRateMultiplier))"
                + "  angular×\(String(format: "%.2f", best.magnetAngularSpeedMultiplier))"
                + "  range=\(String(format: "%.1f", best.effectiveRange))m"
                + "  enabled=\(decision.magnetConfig.isEnabled)"
                + "  intensity=\(String(format: "%.2f", decision.magnetConfig.intensity))")

        case .noCandidate, .noSuggestion:
            currentMagnetNodeID = nil
            currentMagnetProfile = nil
            print("[Magnetism] cleared")
        }
    }

    // MARK: – Init

    /// - Parameter curated: Explore mit kuratiertem Netz (eigenes Layout) —
    ///   wie beim Netzwechsel, damit Start und Weltwechsel dieselbe Welt bauen.
    /// Explore-Netz, das die Szene tatsächlich zeigt (nach ausgeführtem
    /// Wechsel im Frame; `nil` = HarmonyWeb/unbekannt). Main liest es für den
    /// Projektschnappschuss — die Einstellung läuft dem Frame voraus
    /// (Codex-Review R8-UI-4, P5).
    let shownNetworkIndex = LockedValue<Int?>(nil)

    init(network: ChordNetwork, harmonyMap: HarmonyMap? = nil, layer: String = "functional",
         curated: (isCurated: Bool, filename: String) = (false, "")) {
        super.init()
        allChords = network.chords
        allEdges  = network.edges
        if harmonyMap == nil {
            curatedMode            = curated.isCurated
            curatedNetworkFilename = curated.filename
        }
        setupBackground()
        setupLighting()
        setupCamera()
        setupStarfield()
        jsonWebMap   = harmonyMap
        jsonWebLayer = layer
        if let map = harmonyMap {
            buildJsonWebLayout(map: map)
        } else if curatedMode {
            // Vor dem ersten Frame (noch kein Render-Thread): wie `loadNetwork`,
            // nur die feste Aufstellung — keine prozeduralen Chunks.
            if curatedNetworkFilename == "network_harmony_codex" { buildHarmonyCodexLayout() }
            else { buildCuratedLayout() }
        } else {
            updateChunks(cameraPosition: cameraNode.position)
        }

        // Chunks neu laden wenn Chunk-relevante Settings geändert werden.
        // Flags werden hier NUR gesetzt – der eigentliche Rebuild passiert
        // am Beginn des nächsten Render-Frames in updateProximity(), damit
        // kein Thread-Konflikt mit dem SceneKit-Render-Thread entsteht.
        //
        // Reihenfolge (R8-0a): Der Publisher ist um 400 ms entprellt. Wenn der
        // Befehl ankommt, ist die neue SettingsSnapshot längst veröffentlicht
        // und jeder Frame, der ihn verbraucht, hat sie bereits in `settings`.
        AppSettings.shared.chunkRebuildPublisher
            .sink { [weak self] in
                self?.submitFromOutside(.lightingUpdate)
                self?.submitFromOutside(.reload)
            }
            .store(in: &settingsCancellables)

        // Netzwerk-Wechsel: neues ChordNetwork laden → Render-Thread führt aus
        AppSettings.shared.$harmony
            .map { $0.networkIndex }
            .removeDuplicates()
            .dropFirst()
            // Nutzlast ist vollständig (geladenes Netz); Laden bleibt auf Main.
            .sink { [weak self] requested in
                // Bestätigt wird nur ein wirklich geladenes Netz; der Demo-
                // Ersatz trägt `index: nil` (keine speicherbare Identität).
                let idx = NetworkParser.clampedIndex(requested)
                let strict = NetworkParser.loadStrict(index: idx)
                let def = NetworkParser.definitions[idx]
                self?.submitFromOutside(.switchNetwork(strict ?? NetworkParser.demo(), isCurated: def.isCurated,
                                                       filename: def.filename, index: strict == nil ? nil : idx))
            }
            .store(in: &settingsCancellables)

        // Verbindungslinien ein-/ausblenden: kein Abo mehr — `beginFrame()`
        // erkennt die Änderung am Kopienvergleich (R8-0a).
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Baut die Szene direkt aus einer WorldSession (Runde 020 / E-01) — die
    /// einzige Datenquelle für Map und aktiven Layer im Map-Preview-
    /// Produktpfad. `allChords`/`allEdges` (Autopilot, Verbindungslinien)
    /// kommen aus `worldSession.snapshot`, NICHT mehr über
    /// `HarmonyMapLoader.toChordNetwork` — dieselbe Kanten-Transformation wie
    /// dort (symmetrische Duplikation ungerichteter Kanten, `EdgeData` kennt
    /// kein `directed`), aber lokal statt über den Legacy-Adapter.
    /// `buildJsonWebLayout` (Anker/Render) liest ohnehin schon direkt aus
    /// `harmonyMap` (Phase 3.9.3a) — unverändert.
    convenience init(worldSession: WorldSession) {
        self.init(
            network:    Self.chordNetwork(from: worldSession.snapshot),
            harmonyMap: worldSession.map,
            layer:      worldSession.activeLayer
        )
    }

    private static func chordNetwork(from snapshot: WorldSession.Snapshot) -> ChordNetwork {
        let chords = snapshot.nodes.map { ChordData(name: $0.id, midiNotes: $0.midiNotes) }
        var edges: [EdgeData] = []
        edges.reserveCapacity(snapshot.edges.count * 2)
        for e in snapshot.edges {
            edges.append(EdgeData(source: e.source, target: e.target, weight: e.weight))
            if !e.directed {
                edges.append(EdgeData(source: e.target, target: e.source, weight: e.weight))
            }
        }
        return ChordNetwork(chords: chords, edges: edges)
    }

    // MARK: – Netzwerk wechseln (auf Render-Thread aufgerufen)

    private func loadNetwork(_ network: ChordNetwork, isCurated: Bool, filename: String) {
        guard !jsonWebMode else { return }   // JSON-Web-Modus: Settings-Netzwerkwechsel ignoriert
        allChords              = network.chords
        allEdges               = network.edges
        curatedMode            = isCurated
        curatedNetworkFilename = filename
        reloadAllChunks()
        if curatedMode {
            if curatedNetworkFilename == "network_harmony_codex" {
                buildHarmonyCodexLayout()
            } else {
                buildCuratedLayout()
            }
        }
    }

}

// MARK: – Frame-Ablauf: Render-Befehle abarbeiten, Proximity und Chunk-Update
//
// In dieser Datei, damit die `private(set)`-Zustände (z. B. `chordDataMap`,
// `pendingCameraReset`) nur hier geschrieben werden können.

extension HarmonyScene {

    // MARK: – Render-Commands konsumieren
    //
    // Drei Phasen pro Frame, exakt an den bisherigen Pending-Flag-Konsumpunkten
    // (Runde 025 / E-05): .top vor jeder Chunk-/Proximity-Logik (Netzwerkwechsel/
    // Reload/Lighting/CameraReset), .postChunks direkt nach updateChunks
    // (Edge-Rebuild — braucht die von updateChunks evtl. neu geladenen Nodes,
    // darf also nicht vorher laufen), .end nach den übrigen Proximity-Passes
    // (Visibility — wie zuvor bewusst zuletzt). Jede Phase entnimmt nur ihre
    // fälligen Befehle aus der render-lokalen `schedule`; die übrigen behalten
    // ihren Platz (R8-0a, kein Wiedereinstellen hinten in die Main-Inbox mehr).

    private func drainRenderCommands(phase: RenderCommandPhase, cameraPosition pos: SCNVector3) {
        for command in schedule.take(phase: phase) {
            switch (phase, command) {
            case (.top, .switchNetwork(let network, let isCurated, let filename, let index)):
                // jsonWebMode: Settings-Netzwerkwechsel wird ignoriert (wie vormals pendingNetwork = nil)
                if !jsonWebMode {
                    loadNetwork(network, isCurated: isCurated, filename: filename)
                    shownNetworkIndex.set(index)        // nil = Ersatz/unbekannt
                }
            case (.top, .reload):
                if jsonWebMode {
                    reloadJsonWebLayout()      // JSON-Ring neu aufbauen (ohne Kamera-Reset)
                } else {
                    reloadAllChunks()
                }
            case (.top, .lightingUpdate):
                applyLightingQuality()
            case (.top, .cameraReset(let cameraPos)):
                pendingCameraReset = cameraPos
            case (.top, .melodyPresetStep(let delta)):
                applyMelodyPresetStep(delta)
            case (.postChunks, .edgeRebuild):
                rebuildEdgeLines()
            case (.end, .visibilityRebuild):
                updateChordVisibility(pos)
            default:
                // Unerreichbar: take(phase:) liefert nur Befehle dieser Phase.
                assertionFailure("Befehl \(command) in falscher Phase \(phase)")
            }
        }
    }

    // MARK: – Proximity + Chunk-Update

    func updateProximity(cameraPosition pos: SCNVector3, deltaTime dt: Float = 0) {
        // ── Render-Commands VOR jeder Proximity-Prüfung konsumieren ──────
        // Commands kommen thread-sicher über RenderCommandQueue (Main-Thread-
        // Combine-Sinks oder Render-Thread-interne Kaskaden wie
        // reloadAllChunks() → .visibilityRebuild), hier FIFO und vollständig
        // angewendet (Runde 025 / E-05). Phasenaufteilung entspricht exakt der
        // vormaligen Pending-Flag-Reihenfolge, siehe drainRenderCommands(phase:).
        drainRenderCommands(phase: .top, cameraPosition: pos)
        // kein return oben: updateChunks läuft noch im selben Frame → sofort sichtbar
        if !curatedMode && !jsonWebMode { updateChunks(cameraPosition: pos) }
        drainRenderCommands(phase: .postChunks, cameraPosition: pos)

        // ── Spawn-Sicherheit: Trigger erst nach kleiner echter Bewegung scharf ──
        // Verhindert Sofort-Trigger, wenn der Reset-Punkt zufällig in einem
        // Trigger-Radius landet (siehe requestCameraReset).
        if !triggersArmed {
            let camSimd = simd_float3(Float(pos.x), Float(pos.y), Float(pos.z))
            if let ref = armReferencePos {
                if simd_distance(camSimd, ref) > triggerArmDistance { triggersArmed = true }
            } else {
                armReferencePos = camSimd
            }
        }

        // Harmonischer Magnet-Einfluss bereit für FlightController (Phase 4.2a).
        // SceneKitView liest magnetInfluence nach diesem Aufruf und übergibt es als
        // update(...)-Parameter (Runde 024 / E-04) — Render-Thread-sicher, ein Frame Latenz.

        updateChordProximity(pos)
        updateHarmonicImpulses(deltaTime: dt)
        updateCandidateGlow(deltaTime: dt)
        updatePortalProximity(pos)
        updateCloudProximity(pos)
        updateAutopilotTarget(cameraPos: pos)
        // Duplikat-Unterdrückung: nur bei Chunk-Load/Unload (nie periodisch)
        drainRenderCommands(phase: .end, cameraPosition: pos)
        publishedNearestChordNotes.set(nearestChordNotesNow)

        // ── Radar-Snapshot (kontinuierlich, ~10 Hz) ──────────────────────
        // Throttle: jeder 6. Frame → unabhängig von Akkord-Events.
        // localChordNodes + simdWorldPosition sind auf dem Render-Thread sicher lesbar.
        radarFrameCounter += 1
        if radarFrameCounter % 6 == 0, let snap = onRadarSnapshot {
            let nodes  = localChordNodes
            let camPos = cameraNode.simdWorldPosition
            let magnet = magnetTargetPosition
            snap(nodes, camPos, magnet)
        }
    }

    private func updateChordProximity(_ pos: SCNVector3) {
        let trigR     = Float(chordTrigger)
        let entryR    = trigR * 0.65
        let approachR = trigR * 3.0
        let camSimd   = simd_float3(Float(pos.x), Float(pos.y), Float(pos.z))

        // Kandidaten: ALLE geladenen Chord-Knoten (nicht nur sichtbare!) — die
        // Runtime filtert intern für die Proximity-Auswertung nach `visible`,
        // braucht aber auch unsichtbare Knoten für die Trigger-Deaktivierung
        // (ein Knoten kann im selben Frame unsichtbar werden UND den
        // Trigger-Radius verlassen; chordDataMap kannte solche Knoten schon
        // vorher unabhängig von der Sichtbarkeit). Position aus dem Anker
        // (Phase 3.9.3a).
        // Sortiert nach `key` (Runde 038 / V-00b, Fable-5-Review Finding A8):
        // `chordNodes` ist ein Dictionary, dessen Iterationsreihenfolge pro
        // Prozessstart neu geseedet wird. `ProximityTracker.evaluate` löst
        // Distanzgleichstände über strikten Vergleich (erster Treffer in
        // Array-Reihenfolge gewinnt) auf — ohne stabile Vorsortierung wäre
        // das Ergebnis bei exaktem Gleichstand prozesszufällig statt
        // deterministisch reproduzierbar.
        let candidates: [ChordInteractionCandidate] = chordNodes.compactMap { key, node in
            guard let anchor = chordAnchorPositions[key], let chord = chordDataMap[key] else { return nil }
            return ChordInteractionCandidate(key: key, position: anchor, chord: chord, visible: node.opacity > 0.5)
        }.sorted { $0.key < $1.key }

        let input = ChordInteractionInput(
            candidates:     candidates,
            cameraPosition: camSimd,
            config: ChordInteractionConfig(
                entryRadius:         entryR,
                exitRadius:          trigR,
                approachRadius:      approachR,
                triggersArmed:       triggersArmed,
                voiceLeadingEnabled: settings.harmony.voiceLeadingEnabled,
                chordOctaveShift:    settings.midi.chordOctaveShift
            )
        )

        applyInteractionActions(interactionRuntime.updateChord(input))
    }

    /// Wendet die von `InteractionRuntime.update{Chord,Portal,Cloud}(...)`
    /// gelieferten Actions in exakt der gelieferten Reihenfolge an — die
    /// relative Reihenfolge zwischen RenderEffects und OutputEvents
    /// entspricht dem bisherigen `update*Proximity`-Ablauf (Runde 026 /
    /// E-06a Chord, Runde 027 / E-06b Portal+Cloud).
    private func applyInteractionActions(_ actions: [InteractionAction]) {
        for action in actions {
            switch action {
            case .renderEffect(let effect):
                switch effect {
                case .resetApproachGlow(let key):
                    resetChordApproachGlow(key)
                case .setApproachGlow(let key, let proximity):
                    setChordApproachGlow(name: key, proximity: proximity)
                case .setHighlighted(let key, let active):
                    setChordHighlighted(name: key, active: active)
                case .triggerHarmonicImpulse(let key):
                    triggerHarmonicImpulse(from: key)
                case .updateChordData(let key, let chord):
                    // Voice-geführte (noch nicht oktavverschobene) Noten zurückschreiben:
                    // activeChordNotes/nearestChordNotes lesen chordDataMap direkt und
                    // müssen die aktuell klingende Voicing widerspiegeln.
                    chordDataMap[key] = chord
                case .resetPortalApproachGlow(let key):
                    resetPortalApproachGlow(key)
                case .setPortalApproachGlow(let key, let proximity):
                    setPortalApproachGlow(name: key, proximity: proximity)
                case .setPortalHighlighted(let key, let active):
                    setPortalHighlighted(name: key, active: active)
                case .resetCloudApproachGlow(let key):
                    resetCloudApproachGlow(key)
                case .setCloudApproachGlow(let key, let proximity):
                    setCloudApproachGlow(name: key, proximity: proximity)
                case .setCloudHighlighted(let key, let active):
                    setCloudHighlighted(name: key, active: active)
                }
            case .outputEvent(let event):
                switch event {
                case .nearestChord(let name, let proximity):
                    onNearestChord?(name, proximity)
                case .chordActivated(let chord):
                    onChordActivated?(chord)
                case .chordDeactivated(let chord):
                    onChordDeactivated?(chord)
                case .nearestPortal(let bassNote, let proximity):
                    onNearestPortal?(bassNote.map { noteNameStr($0) } ?? "", proximity)
                case .bassNoteOn(let note):
                    onBassNoteOn?(note)
                case .bassNoteOff(let note):
                    onBassNoteOff?(note)
                case .nearestCloud(let name, let proximity):
                    onNearestCloud?(name, proximity)
                case .melodyNoteWithVelocity(let note, let velocity):
                    onMelodyNoteWithVelocity?(note, velocity)
                case .melodyNoteOff(let note):
                    onMelodyNoteOff?(note)
                }
            }
        }
    }

}

// MARK: – Weltprojektion: Netzlinien, Chunk-Laden/-Entladen, Harmonik-Filter,
// Waisen-Aktivierung, Kandidaten-Glow
//
// In dieser Datei, weil sie die `private(set)`-Weltzustände schreibt
// (`chordNodes`, `chordDataMap`, `bassPortalNodes`, `cloudNodes`, …).

extension HarmonyScene {

    // MARK: – Netzwerk-Verbindungslinien

    /// Zeichnet Verbindungen zwischen geladenen Akkordknoten als dünne Zylinder.
    /// SCNGeometryPrimitiveType.line ist auf Metal/macOS quasi unsichtbar → Zylinder sind zuverlässig.
    private func rebuildEdgeLines() {
        edgesNode?.removeFromParentNode()
        edgesNode = nil
        guard settings.render.showNetworkEdges else { return }

        var byChordName: [String: [SCNNode]] = [:]
        for (key, node) in chordNodes {
            guard let name = chordDataMap[key]?.name else { continue }
            byChordName[name, default: []].append(node)
        }

        let container  = SCNNode()
        let lineColor  = NSColor(calibratedRed: 0.45, green: 0.85, blue: 1.0, alpha: 1.0)
        var seen       = Set<String>()

        for edge in allEdges {
            let key = [edge.source, edge.target].sorted().joined(separator: "↔")
            guard !seen.contains(key) else { continue }
            seen.insert(key)

            guard let srcList = byChordName[edge.source], !srcList.isEmpty,
                  let dstList = byChordName[edge.target], !dstList.isEmpty
            else { continue }

            // Nächstes Paar wählen
            var bestDist = CGFloat.greatestFiniteMagnitude
            var bestSrc  = srcList[0].position
            var bestDst  = dstList[0].position
            for s in srcList { for d in dstList {
                let dist = dist3(s.position, d.position)
                if dist < bestDist { bestDist = dist; bestSrc = s.position; bestDst = d.position }
            }}
            guard bestDist > 1.0 else { continue }

            container.addChildNode(makeEdgeCylinder(from: bestSrc, to: bestDst,
                                                     color: lineColor, weight: edge.weight))
        }

        rootNode.addChildNode(container)
        edgesNode = container
    }

    /// Erstellt einen dünnen Zylinder zwischen zwei 3D-Punkten.
    private func makeEdgeCylinder(from a: SCNVector3, to b: SCNVector3,
                                   color: NSColor, weight: Float) -> SCNNode {
        let dx = b.x - a.x; let dy = b.y - a.y; let dz = b.z - a.z
        let len = sqrt(dx*dx + dy*dy + dz*dz)
        guard len > 0.1 else { return SCNNode() }

        // Radius proportional zum Kantengewicht
        let radius = CGFloat(0.6 + weight * 0.9)
        let cyl    = SCNCylinder(radius: radius, height: CGFloat(len))
        cyl.radialSegmentCount = 6   // niedrig-poly genügt

        let mat = SCNMaterial()
        mat.lightingModel      = .constant
        mat.diffuse.contents   = color.withAlphaComponent(0.75)
        mat.emission.contents  = color.withAlphaComponent(0.55)
        mat.writesToDepthBuffer = false
        mat.isDoubleSided      = true
        cyl.materials          = [mat]

        let node     = SCNNode(geometry: cyl)
        node.position = SCNVector3((a.x+b.x)/2, (a.y+b.y)/2, (a.z+b.z)/2)

        // Zylinder-Achse ist Y → zur Richtung a→b rotieren
        // cross(Y, dir) = (dz, 0, -dx) · angle = acos(dy/len)
        let nx = dx/len; let ny = dy/len; let nz = dz/len
        if abs(ny - 1.0) < 0.0001 {
            // Bereits Y-aufwärts – keine Rotation nötig
        } else if abs(ny + 1.0) < 0.0001 {
            node.eulerAngles = SCNVector3(Float.pi, 0, 0)
        } else {
            node.rotation = SCNVector4(nz, 0, -nx, acos(ny))
        }
        return node
    }

    // MARK: – Chunks komplett neu laden (nach Settings-Änderung)

    func reloadAllChunks() {
        // Runde 038 / V-00b, Fable-5-Review Finding A2: NoteOff nutzt
        // ausschließlich den Output-Snapshot, kein Fallback mehr auf
        // `data.midiNotes` (unverschobene, nie gesendete Noten). Der
        // Snapshot ist immer gesetzt, solange `activeKey` nicht nil ist
        // (siehe `InteractionRuntime.updateChord` — Snapshot wird bei
        // jeder Aktivierung geschrieben).
        if let key = interactionRuntime.activeKey, let outputNotes = interactionRuntime.outputNotes(forKey: key) {
            let name = chordDataMap[key]?.name ?? ""
            onChordDeactivated?(ChordData(name: name, midiNotes: outputNotes))
        }
        if let key = interactionRuntime.portalActiveKey, let outputNote = interactionRuntime.bassOutputNote(forKey: key) {
            onBassNoteOff?(outputNote)
        }
        if let offNote = interactionRuntime.stopMelody() { onMelodyNoteOff?(offNote) }
        interactionRuntime.resetAll()
        currentMagnetNodeID = nil
        currentMagnetProfile = nil
        autopilotEngine.reset()
        enqueueRenderCommand(.visibilityRebuild)   // Sichtbarkeit nach Reload neu berechnen
        onNearestChord?("", 0); onNearestPortal?("", 0); onNearestCloud?("", 0)
        for coord in Array(loadedChunks.keys) { unloadChunk(coord) }
        lastChunkCenter = ChunkCoord(x: Int.max, y: Int.max, z: Int.max)
        chunkLoadQueue.removeAll()
        edgesNode?.removeFromParentNode(); edgesNode = nil   // sofort entfernen, nach Reload neu bauen
        // updateChunks wird beim nächsten Frame automatisch aufgerufen
    }

    // MARK: – Chunk laden / entladen

    func updateChunks(cameraPosition pos: SCNVector3) {
        let camSimd = simd_float3(Float(pos.x), Float(pos.y), Float(pos.z))
        let center  = chunkLogic.currentChunk(for: camSimd)

        if center != lastChunkCenter {
            lastChunkCenter = center

            let needed = chunkLogic.neededChunkCoords(around: center)

            for coord in Array(loadedChunks.keys) where !needed.contains(coord) {
                unloadChunk(coord)
            }

            // Neue Chunks nächster-zuerst in Queue einreihen
            let newCoords = needed.filter { loadedChunks[$0] == nil && !chunkLoadQueue.contains($0) }
            chunkLoadQueue.append(contentsOf: chunkLogic.sortedByDistance(from: center, coords: Array(newCoords)))
        }

        // Node-Budgeting: Lastbegrenzung über tatsächlich erzeugte Top-Level-Nodes
        // statt über eine feste Chunk-Anzahl. Ein Cloud-Chunk (teuer) verbraucht
        // mehr Budget als ein leerer Chunk — ehrlichere Begrenzung.
        //
        // Leere Chunks (kein Akkord, kein Portal, keine Cloud → 0 Nodes) zählen
        // als 1, damit das Budget immer fortschreitet und kein Endlos-Loop entsteht.
        var didLoad        = false
        var nodesThisFrame = 0
        let maxNodesPerFrame = 3

        while nodesThisFrame < maxNodesPerFrame, !chunkLoadQueue.isEmpty {
            let coord = chunkLoadQueue.removeFirst()
            guard loadedChunks[coord] == nil else { continue }
            loadChunk(coord)
            didLoad = true
            nodesThisFrame += max(1, loadedChunks[coord]?.count ?? 1)
        }
        if didLoad && settings.render.showNetworkEdges { enqueueRenderCommand(.edgeRebuild) }
    }

    private func loadChunk(_ coord: ChunkCoord) {
        let s = settings

        // ── Peek-RNG: Vorschau auf den Akkord-Dichte-Check ───────────────────
        // Separater RNG mit gleichem Seed wie computeChunkData — kein echter Daten-RNG.
        // Zweck: Filter + Gewichtungsberechnung nur ausführen, wenn dieser Chunk
        // tatsächlich einen Akkord enthalten wird. Stellt das Vor-Sub-Step-B-Verhalten
        // wieder her: die teure allEdges-Iteration entfällt für akkordlose Chunks.
        //
        // Korrektheit: computeChunkData startet seinen eigenen RNG neu (gleicher Seed),
        // ruft rng.i(100) als erste Operation auf und erhält denselben Wert wie peek —
        // der echte Daten-RNG-Flow ist dadurch bit-for-bit unverändert.
        var peek = SeededRNG(seed: chunkLogic.chunkSeed(for: coord))
        let willHaveChord = peek.i(100) < Int(s.harmony.chordDensity)

        // ── Akkord-Pool: Typ-Filter + Key-Center-Filter ───────────────────────
        // Filter und Gewichtung bleiben in HarmonyScene (AppSettings-Zugriff erlaubt).
        // computeChunkData() erhält nur den vorbereiteten, gewichteten Pool.
        // Berechnung erfolgt nur wenn willHaveChord == true (Regression-Fix).
        let weightedChords: [(name: String, weight: Float)]
        if willHaveChord && !allChords.isEmpty {
            let pool = allChords.filter { chord in
                let sfx = chordSuffix(chord.name)
                switch sfx {
                case "m7b5":  if !s.harmony.enableM7b5 { return false }
                case "m7":    if !s.harmony.enableM7   { return false }
                case "maj7":  if !s.harmony.enableMaj7 { return false }
                case "7":     if !s.harmony.enableDom7 { return false }
                case "dim7":  if !s.harmony.enableDim7 { return false }
                case "maj9":  if !s.harmony.enableMaj9 { return false }
                case "9":     if !s.harmony.enable9    { return false }
                case "sus4":  if !s.harmony.enableSus4 { return false }
                case "6":     if !s.harmony.enable6    { return false }
                case "m9":    if !s.harmony.enableM9   { return false }
                default:      break
                }
                if s.harmony.keyCenter >= 0 { return isChordInKey(chord, key: s.harmony.keyCenter) }
                return true
            }
            let chords = pool.isEmpty ? allChords : pool

            // Energie-Gewichtung: Nachbar-Akkorde des aktiven Akkords bevorzugt.
            // Energy 0.0 → starke Nachbar-Bevorzugung (4× Bonus)
            // Energy 1.0 → gleichmäßig zufällig (kein Bonus)
            //
            // Hinweis: Ein früherer GraphEngine-Bias (×2.0 auf empfohlene Akkorde) wurde
            // hier entfernt. Harmonische Logik soll lokal auf bestehende Nodes wirken,
            // nicht über Neuerzeugung in Chunks. Standardmechanismus folgt in Phase 4.3
            // (Magnetismus via RuntimeHarmonik). Chunk-Generierung bleibt bis dahin
            // ausschließlich durch Energie-Gewichtung + EdgeData gesteuert.
            let boost        = Float((1.0 - s.harmony.energyLevel) * 4.0)
            let activeChordN = interactionRuntime.activeKey.flatMap { chordDataMap[$0]?.name }
            weightedChords = chords.map { c in
                guard boost > 0, let active = activeChordN else { return (name: c.name, weight: 1.0) }
                let edgeW = allEdges
                    .filter { $0.source == active && $0.target == c.name }
                    .map    { $0.weight }.max() ?? 0
                return (name: c.name, weight: 1.0 + boost * edgeW)
            }
        } else {
            // Kein Akkord in diesem Chunk: leere Liste → computeChunkData überspringt
            // die Akkord-Auswahl (Guard: !weightedChords.isEmpty bleibt false).
            weightedChords = []
        }

        // Deterministischen Chunk-Inhalt berechnen (kein SceneKit, kein AppSettings)
        let data = chunkLogic.computeChunkData(
            coord:          coord,
            chordDensity:   Int(s.harmony.chordDensity),
            portalDensity:  Int(s.harmony.portalDensity),
            cloudDensity:   Int(s.harmony.cloudDensity),
            weightedChords: weightedChords
        )

        // SceneKit-Nodes bauen und im Szenenbaum registrieren
        buildNodes(from: data)
    }

    // ── buildNodes(from:) ──────────────────────────────────────────────────
    // Erstellt SCNNodes aus ChunkData und registriert sie in den internen Dictionaries.
    // Keine Entscheidungslogik, kein AppSettings-Zugriff — nur Rendering + Registrierung.
    //
    // Visueller RNG: SeededRNG(seed: data.visualSeed)
    //   Separater RNG-Strom, geseeded nach allen Daten-Entscheidungen in computeChunkData.
    //   Akzeptierter Nebeneffekt: visuelle Variation (Knotenerscheinung) ändert sich
    //   einmalig gegenüber der Vorgänger-Implementierung. Positionen, Akkorde,
    //   Bass-Noten und Roots sind davon NICHT betroffen.
    private func buildNodes(from data: ChunkData) {
        var nodes:      [SCNNode] = []
        var visualRNG = SeededRNG(seed: data.visualSeed)
        let coord = data.coord

        // ── Track 1: Akkord ──────────────────────────────────────────────────
        if let chordEntry = data.chord {
            let name = "chord_\(coord.x)_\(coord.y)_\(coord.z)"
            let pos  = SCNVector3(chordEntry.position)
            // ChordData (HarmonyShared) via Name aus dem geladenen Netzwerk nachschlagen
            if let chordData = allChords.first(where: { $0.name == chordEntry.name }) {
                chordDataMap[name] = chordData
                let node = makeChordNode(chord: chordData, position: pos, uniqueName: name)
                chordNodes[name] = node
                chordAnchorPositions[name] = chordEntry.position   // bereits simd_float3
                chordRenderOffsets[name]   = .zero
                applyChordRenderPosition(key: name)
                rootNode.addChildNode(node)
                nodes.append(node)
            }
        }

        // ── Track 2: Bass-Portal ─────────────────────────────────────────────
        if let bassEntry = data.bass {
            let name = "portal_\(coord.x)_\(coord.y)_\(coord.z)"
            let pos  = SCNVector3(bassEntry.position)
            portalBassNote[name]      = bassEntry.note
            let node = makeBassPortalNode(bassNote: bassEntry.note, rng: &visualRNG)
            node.position = pos; node.name = name
            bassPortalNodes[name]     = node
            bassPortalPositions[name] = bassEntry.position   // simd_float3 direkt
            rootNode.addChildNode(node)
            nodes.append(node)
        }

        // ── Track 3: Melodie-Wolke ───────────────────────────────────────────
        if let cloudEntry = data.cloud {
            let name = "cloud_\(coord.x)_\(coord.y)_\(coord.z)"
            let pos  = SCNVector3(cloudEntry.position)
            interactionRuntime.addCloud(key: name, root: cloudEntry.root)
            let node = makeMelodyCloudNode(rng: &visualRNG)
            node.position = pos; node.name = name
            cloudNodes[name] = node
            rootNode.addChildNode(node)
            nodes.append(node)
        }

        loadedChunks[coord] = nodes
    }

    private func unloadChunk(_ coord: ChunkCoord) {
        guard let nodes = loadedChunks[coord] else { return }
        for node in nodes {
            let n = node.name ?? ""
            node.removeFromParentNode()
            chordNodes.removeValue(forKey: n)
            chordAnchorPositions.removeValue(forKey: n)
            chordRenderOffsets.removeValue(forKey: n)
            chordImpulses.removeValue(forKey: n)
            chordCandidateGlow.removeValue(forKey: n)
            bassPortalNodes.removeValue(forKey: n)
            bassPortalPositions.removeValue(forKey: n)
            cloudNodes.removeValue(forKey: n)
            let unloadedChordData        = chordDataMap.removeValue(forKey: n)
            let unloadedChordOutputNotes = interactionRuntime.removeOutputNotes(forKey: n)
            portalBassNote.removeValue(forKey: n)
            let unloadedBassOutputNote   = interactionRuntime.removeBassOutputNote(forKey: n)
            interactionRuntime.removeCloud(n)
            if interactionRuntime.activeKey  == n {
                // Runde 038 / V-00b, Fable-5-Review Finding A2: kein Fallback
                // mehr auf `data.midiNotes` — nur der Output-Snapshot liefert
                // die tatsächlich gesendeten (oktavverschobenen) Noten.
                if let outputNotes = unloadedChordOutputNotes {
                    let name = unloadedChordData?.name ?? ""
                    onChordDeactivated?(ChordData(name: name, midiNotes: outputNotes))
                }
                interactionRuntime.clearActiveTrigger()
            }
            // Finding 062-01 (Runde 063): das Off gilt jetzt fuer JEDE beim
            // Entladen tatsaechlich noch klingende Bassnote, nicht nur die
            // des aktiven Portals — `removeBassOutputNote` liefert den Wert
            // nur zurueck, wenn er wirklich klang. Getrennt vom
            // `portalActiveKey`-Check, damit kein doppeltes Off entsteht.
            if let outputNote = unloadedBassOutputNote { onBassNoteOff?(outputNote) }
            if interactionRuntime.portalActiveKey == n {
                interactionRuntime.clearActivePortalTrigger()
            }
            if interactionRuntime.cloudActiveKey  == n {
                if let offNote = interactionRuntime.stopMelody() { onMelodyNoteOff?(offNote) }
                interactionRuntime.clearActiveCloudTrigger()
            }
            interactionRuntime.clearApproach(ifEquals: n)
            interactionRuntime.clearPortalApproach(ifEquals: n)
            interactionRuntime.clearCloudApproach(ifEquals: n)
        }
        loadedChunks.removeValue(forKey: coord)
    }

    // MARK: – Key-Center Harmonik-Filter

    /// Gibt zurück ob ein Akkord zur angegebenen Dur-Tonart gehört (diatonisch).
    /// Tonart C=0, Db=1 … B=11.  Diatonisches Schema: I=maj7  II/III/VI=m7  V=7  VII=m7b5
    private func isChordInKey(_ chord: ChordData, key: Int) -> Bool {
        let root   = chordChroma(chord.name)
        let suffix = chordSuffix(chord.name)
        let degree = (root - key + 12) % 12
        switch suffix {
        case "maj7", "maj9", "6":       return degree == 0 || degree == 5  // I, IV
        case "m7",   "m9":              return degree == 2 || degree == 4 || degree == 9  // II, III, VI
        case "7",    "9",   "sus4":     return degree == 7   // V
        case "m7b5", "dim7":            return degree == 11  // VII
        default:                        return true
        }
    }

    // Chromatischer Grundton aus Akkordname (C=0 … B=11)
    func chordChroma(_ name: String) -> Int {
        let table: [(String, Int)] = [
            ("F#",6),("Db",1),("Ab",8),("Eb",3),("Bb",10),
            ("C",0),("D",2),("E",4),("F",5),("G",7),("A",9),("B",11)
        ]
        for (pfx, idx) in table { if name.hasPrefix(pfx) { return idx } }
        return 0
    }

    // Suffix (Akkordtyp) aus Akkordname: "maj7", "m7", "7", "m7b5"
    func chordSuffix(_ name: String) -> String {
        let prefixes = ["F#","Db","Ab","Eb","Bb","C","D","E","F","G","A","B"]
        for pfx in prefixes { if name.hasPrefix(pfx) { return String(name.dropFirst(pfx.count)) } }
        return ""
    }

    // MARK: – Chord-Sichtbarkeit: Waise aktivieren

    /// Wird nur bei Chunk-Load/Unload aufgerufen – niemals periodisch.
    /// Prüft für jeden Akkordnamen ob noch eine sichtbare Instanz existiert.
    /// Fehlt eine (weil der sichtbare Knoten gerade entladen wurde), wird die
    /// nächstgelegene verbleibende Instanz sofort auf opacity 1 gesetzt.
    /// Keine Animationen → kein Pop-in, kein plötzliches Erscheinen.
    private func updateChordVisibility(_ cameraPos: SCNVector3) {
        guard !curatedMode else { return }
        let camAnchor = simd3(cameraPos)

        // Instanzen pro Akkordname — Distanz aus dem Anker (Phase 3.9.3a), nicht node.position.
        var byName: [String: [(node: SCNNode, dist: Float)]] = [:]
        for (key, node) in chordNodes {
            guard let name = chordDataMap[key]?.name, let anchor = chordAnchorPositions[key] else { continue }
            byName[name, default: []].append((node, simd_distance(anchor, camAnchor)))
        }

        for (_, instances) in byName {
            let hasVisible = instances.contains { $0.node.opacity > 0.5 }
            guard !hasVisible else { continue }   // mind. eine sichtbar → nichts tun
            // Waise: nächstgelegene Instanz sofort sichtbar machen
            if let nearest = instances.min(by: { $0.dist < $1.dist }) {
                nearest.node.opacity = 1.0
            }
        }
    }

    /// Adapter (Runde 027 / E-06b): baut Portal-Kandidaten aus
    /// `bassPortalPositions`/`portalBassNote`, ruft die Runtime auf und
    /// wendet das Ergebnis an — trifft selbst keine Proximity-/Trigger-
    /// Entscheidung mehr.
    private func updatePortalProximity(_ pos: SCNVector3) {
        let trigR     = Float(portalTrigger)
        let entryR    = trigR * 0.65
        let approachR = trigR * 3.0
        let camSimd   = simd_float3(Float(pos.x), Float(pos.y), Float(pos.z))

        // Triggergeometrie: Kugel-Hitbox um den Ringmittelpunkt.
        // Quelle: bassPortalPositions (gecacht beim Platzieren) — kein simdWorldPosition-Zugriff.
        // Die visuelle SCNTorus-Form ist nicht die Hitbox — Ringform und Triggerzone sind entkoppelt.
        // Sortiert nach `key` — dieselbe Determinismus-Begründung wie bei
        // den Chord-Kandidaten oben (Runde 038 / V-00b, Fable-5-Review
        // Finding A8).
        let candidates: [PortalInteractionCandidate] = bassPortalPositions.map { key, position in
            PortalInteractionCandidate(key: key, position: position, bassNote: portalBassNote[key])
        }.sorted { $0.key < $1.key }

        let input = PortalInteractionInput(
            candidates:     candidates,
            cameraPosition: camSimd,
            config: PortalInteractionConfig(
                entryRadius:    entryR,
                exitRadius:     trigR,
                approachRadius: approachR,
                triggersArmed:  triggersArmed,
                bassHoldMode:    settings.midi.bassHoldMode,
                bassOctaveShift: settings.midi.bassOctaveShift
            )
        )

        applyInteractionActions(interactionRuntime.updatePortal(input))
    }

    /// Adapter (Runde 027 / E-06b): baut Cloud-Kandidaten frisch aus
    /// `cloudNodes` (kein Positions-Cache wie bei Chord/Portal — identisch
    /// zum bisherigen Verhalten), ruft die Runtime auf und wendet das
    /// Ergebnis an.
    private func updateCloudProximity(_ pos: SCNVector3) {
        let trigR     = Float(cloudTrigger)
        let entryR    = trigR * 0.65
        let approachR = trigR * 3.0
        let camSimd   = simd_float3(Float(pos.x), Float(pos.y), Float(pos.z))

        // Sortiert nach `key` — dieselbe Determinismus-Begründung wie bei
        // den Chord-Kandidaten oben (Runde 038 / V-00b, Fable-5-Review
        // Finding A8).
        let candidates: [CloudInteractionCandidate] = cloudNodes.map { key, node in
            CloudInteractionCandidate(key: key, position: node.simdWorldPosition)
        }.sorted { $0.key < $1.key }

        let s = settings
        let input = CloudInteractionInput(
            candidates:     candidates,
            cameraPosition: camSimd,
            config: CloudInteractionConfig(
                entryRadius:    entryR,
                exitRadius:     trigR,
                approachRadius: approachR,
                triggersArmed:  triggersArmed,
                melodyTempo:    s.midi.melodyTempo,
                melodyVelMax:   Float(s.midi.melodyVelMax),
                energyLevel:    Float(s.harmony.energyLevel),
                now:            Date().timeIntervalSinceReferenceDate
            )
        )

        applyInteractionActions(interactionRuntime.updateCloud(input))
    }

    // MARK: – wrapCamera (No-op – Raum ist unendlich)

    func wrapCamera(_ node: SCNNode) {}

    // ── Kandidatenbetonung (Phase 3.9.4a/3.9.4b, Runde 011) ──────────────
    // Render-only Hervorhebung der HarmonicDecision.candidates im Raum. Nutzt denselben
    // Zerfallspfad wie die Nachbarschafts-Impulse (impulseDecayDuration), aber einen
    // eigenen Zustand (chordCandidateGlow) und -Emission-Helfer — unabhängig davon,
    // ob morphingIntensity 0 ist (Kandidaten-Glow ist keine Positionsverschiebung,
    // siehe applyCandidateGlow: bewusst NICHT an morphingIntensity gekoppelt, damit die
    // harmonische Entscheidung auch mit deaktiviertem Morphing lesbar bleibt).

    /// Setzt/ersetzt die Kandidaten-Glow-Zustände für eine neue HarmonicDecision.
    /// Kandidaten, die in der neuen Entscheidung nicht mehr vorkommen, werden sofort
    /// zurückgesetzt statt weiter auszulaufen ("Reset ... beim nächsten Akkord").
    /// Bester Kandidat (candidates.first) bekommt volle Amplitude 1.0, weitere Kandidaten
    /// eine anteilige Amplitude aus ihrem Score relativ zum besten Kandidaten.
    private func applyCandidateGlow(candidates: [HarmonicCandidate]) {
        let newIDs = Set(candidates.map { $0.nodeID })
        for key in chordCandidateGlow.keys where !newIDs.contains(key) {
            resetChordApproachGlow(key)
        }
        chordCandidateGlow = chordCandidateGlow.filter { newIDs.contains($0.key) }

        let bestScore = candidates.first?.score ?? 0
        for (i, c) in candidates.enumerated() {
            let relative: Float = bestScore > 0 ? c.score / bestScore : 0
            let amplitude: Float = i == 0 ? 1.0 : (0.15 + 0.45 * relative)
            chordCandidateGlow[c.nodeID] = CandidateGlow(amplitude: amplitude)
        }
    }

    /// Zerfall + Anwendung aller aktiven Kandidaten-Glows (Render-Thread, einmal pro Frame).
    /// Erst Updates/Removals sammeln, dann mutieren (siehe updateHarmonicImpulses).
    private func updateCandidateGlow(deltaTime dt: Float) {
        guard !chordCandidateGlow.isEmpty else { return }

        var expired: [String] = []
        var updated: [String: CandidateGlow] = [:]
        for (key, glow) in chordCandidateGlow {
            let newAmplitude = glow.amplitude - dt / impulseDecayDuration
            if newAmplitude <= 0 {
                expired.append(key)
            } else {
                updated[key] = CandidateGlow(amplitude: newAmplitude)
            }
        }

        for key in expired {
            chordCandidateGlow.removeValue(forKey: key)
            resetChordApproachGlow(key)
        }
        for (key, glow) in updated {
            chordCandidateGlow[key] = glow
            guard key != interactionRuntime.activeKey,
                  let node = chordNodes[key],
                  let sn   = node.childNode(withName: "sphere", recursively: false),
                  let mat  = sn.geometry?.firstMaterial,
                  let col  = mat.diffuse.contents as? NSColor else { continue }
            mat.emission.contents = col.withAlphaComponent(CGFloat(0.22 + Double(glow.amplitude) * 0.65))
        }
    }

}

// MARK: – Weltprojektion: Aufstellungen (Status Quo, Harmony Codex, JSON-Web), Autopilot-Ziel
//
// In dieser Datei, weil die Aufstellungen die `private(set)`-Weltzustände
// direkt schreiben. Folgeschritt R8-1b: Aufstellungen als reine Funktionen
// (Positionen rein, Szene übernimmt), dann eigene Datei.

extension HarmonyScene {

    // MARK: – Feste Aufstellungen (Status Quo, Harmony Codex, HarmonyWeb)
    //
    // Die Aufstellungen selbst sind reine Funktionen (WorldPlacement.swift);
    // hier wird nur übernommen.

    private func buildCuratedLayout() {
        apply(CuratedLayouts.statusQuo(chords: allChords), at: curatedCoord)
    }

    private func buildHarmonyCodexLayout() {
        apply(CuratedLayouts.harmonyCodex(chords: allChords), at: curatedCoord)
    }

    /// - Parameter resetCamera: beim Reload (reloadJsonWebLayout) `false`,
    ///   damit die Spielerposition erhalten bleibt.
    private func buildJsonWebLayout(map: HarmonyMap, resetCamera: Bool = true) {
        guard let web = CuratedLayouts.harmonyWeb(map: map, layer: jsonWebLayer) else { return }
        apply(web.placement, at: jsonWebCoord, resetCamera: resetCamera)
        if settings.render.showNetworkEdges { enqueueRenderCommand(.edgeRebuild) }
        let n = web.placement.chords.count
        print("[JsonWebLayout] ✅ \(n) Nodes im Layer '\(jsonWebLayer)' platziert"
            + " (\(web.explicitLayoutCount) mit layout3D, \(n - web.explicitLayoutCount) semantischer Fallback"
            + (web.skippedCount > 0 ? ", \(web.skippedCount) Node(s) außerhalb des Layers übersprungen" : "") + ")")
    }

    /// Räumt bestehende JSON-Web-Nodes auf und baut das Layout neu.
    /// Kamera-Reset wird unterdrückt – Spielerposition bleibt erhalten.
    private func reloadJsonWebLayout() {
        guard let map = jsonWebMap else { return }
        reloadAllChunks()
        buildJsonWebLayout(map: map, resetCamera: false)
    }

    /// Einziger Übernahmepfad einer Aufstellung in den Szenenbaum. Alle Knoten
    /// werden als ein Pseudo-Chunk unter `coord` registriert, damit
    /// `reloadAllChunks()` sie aufräumt. Nur Render-Thread (oder Aufbau).
    private func apply(_ placement: WorldPlacement, at coord: ChunkCoord, resetCamera: Bool = true) {
        var nodes: [SCNNode] = []

        for item in placement.chords {
            chordDataMap[item.key] = item.chord
            // Position nur als Startwert — einziger Render-Schreibpfad bleibt
            // applyChordRenderPosition (Anker + Offset).
            let node = makeChordNode(chord: item.chord, position: SCNVector3(item.position), uniqueName: item.key)
            chordNodes[item.key] = node
            chordAnchorPositions[item.key] = item.position
            chordRenderOffsets[item.key]   = .zero
            applyChordRenderPosition(key: item.key)
            rootNode.addChildNode(node)
            nodes.append(node)
        }

        for item in placement.portals {
            var rng = SeededRNG(seed: item.rngSeed)
            let portal = makeBassPortalNode(bassNote: item.bassNote, rng: &rng)
            portal.position = SCNVector3(item.position)
            portal.name     = item.key
            portalBassNote[item.key]      = item.bassNote
            bassPortalNodes[item.key]     = portal
            bassPortalPositions[item.key] = item.position
            rootNode.addChildNode(portal)
            nodes.append(portal)
        }

        if let b = placement.banner {
            let text      = SCNText(string: b.text, extrusionDepth: b.extrusion)
            text.font     = NSFont.systemFont(ofSize: b.fontSize, weight: .bold)
            text.flatness = b.flatness; text.chamferRadius = b.chamfer
            let mat = SCNMaterial()
            mat.lightingModel     = .constant
            mat.diffuse.contents  = NSColor(calibratedRed: b.diffuseRGB.x, green: b.diffuseRGB.y, blue: b.diffuseRGB.z, alpha: 1)
            mat.emission.contents = NSColor(calibratedRed: b.emissionRGB.x, green: b.emissionRGB.y, blue: b.emissionRGB.z, alpha: 1)
            text.materials = [mat]
            let container = SCNNode()
            container.position = SCNVector3(b.position)
            let bb = SCNBillboardConstraint(); bb.freeAxes = []
            container.constraints = [bb]
            let textNode = SCNNode(geometry: text)
            let (bMin, bMax) = text.boundingBox
            let halfW: CGFloat = (bMax.x - bMin.x) > 1.0 ? (bMax.x - bMin.x) / 2.0 : b.fallbackHalfWidth
            textNode.position = SCNVector3(-halfW, 0, 0)
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = b.pulseFrom; pulse.toValue = b.pulseTo; pulse.duration = b.pulseDuration
            pulse.autoreverses = true; pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            container.addAnimation(pulse, forKey: "pulse")
            container.addChildNode(textNode)
            rootNode.addChildNode(container)
            nodes.append(container)
        }

        loadedChunks[coord] = nodes
        if resetCamera, let cam = placement.cameraReset {
            requestCameraReset(cam)   // SceneKitView übernimmt auf FlightState
        }
    }

    // MARK: – Autopilot-Ziel

    /// Autopilot-Navigation: rein distanzbasiert, unabhängig vom MIDI-System.
    ///
    /// Prinzip: Das Schiff fliegt das aktuelle Ziel-Zentrum konsequent an.
    /// Sobald es nah genug am Zentrum ist (passThru-Radius), wird sofort das
    /// nächste Ziel über Netzwerk-Kanten bestimmt – einmalig, ohne Schwanken.
    /// "Kein aktiver Akkord" spielt für die Navigation keine Rolle mehr.
    func updateAutopilotTarget(cameraPos: SCNVector3) {
        guard settings.flight.autopilotEnabled else {
            autopilotEngine.reset()
            return
        }

        let camF = simd_float3(Float(cameraPos.x), Float(cameraPos.y), Float(cameraPos.z))
        let passThru = Float(settings.render.chordRadius) * 2.0

        // Noch weit vom Ziel → keine Arbeit nötig
        if let target = autopilotEngine.targetPosition,
           simd_distance(camF, target) >= passThru { return }

        autopilotEngine.update(
            cameraPos:      camF,
            passThruRadius: passThru,
            maxReach:       Float(settings.harmony.chordTrigger) * 15.0,
            edges:          allEdges,
            positions:      buildChordPositionMap()
        )
    }

    /// Sichtbare Akkord-Instanz je Name → simd_float3 (für AutopilotEngine)
    /// Position aus chordAnchorPositions (Phase 3.9.3a) — Sichtbarkeit weiterhin über node.opacity.
    private func buildChordPositionMap() -> [String: simd_float3] {
        let entries: [ChordPositionEntry] = chordNodes.compactMap { key, node in
            guard let name   = chordDataMap[key]?.name,
                  let anchor = chordAnchorPositions[key] else { return nil }
            return ChordPositionEntry(key: key, name: name, position: anchor, visible: node.opacity > 0.5)
        }
        return resolveChordPositionMap(entries: entries)
    }

}
