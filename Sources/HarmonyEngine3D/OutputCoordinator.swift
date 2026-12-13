import Foundation
import HarmonyShared

// MARK: – OutputConfig
//
// Audio-Parameter für den OutputCoordinator.
// Wird als Closure-Snapshot beim Event-Zeitpunkt ausgelesen.
// Kein AppSettings-Zugriff im Coordinator selbst.

struct OutputConfig {
    let chordOctaveShift: Int     // Oktav-Verschiebung Akkord-Kanal – auch für CH3 (chordToneProvider) gebraucht
    let chordVelocity:    Int     // MIDI-Velocity Akkord-Kanal (0…127)
    let bassVelocity:     Int     // MIDI-Velocity Bass-Kanal (0…127)
}

extension OutputConfig {
    init(_ midi: MIDIConfig) {
        self.init(chordOctaveShift: midi.chordOctaveShift,
                  chordVelocity:    Int(midi.chordVelocity),
                  bassVelocity:     Int(midi.bassVelocity))
    }
}

// MARK: – OutputCoordinator
//
// Einzige Stelle im System, an der HarmonyScene-Events und GamepadController-Events
// auf einen AudioOutput-Kanal treffen.
//
// Initialisiert werden:
//   - scene:            Quelle aller Harmonie-Events
//   - flightController: Empfänger von HUD-Updates
//   - ledger:           Notenbuch vor dem AudioOutput (R8-0b). Die Szene schreibt
//                       über `port(.scene)`, das Gamepad über `port(.gamepad)`;
//                       △ und stopAll sind der globale Schnitt `panic()`.
//   - config:           Closure, die beim Event-Zeitpunkt den aktuellen OutputConfig liefert
//                       (nur noch für den CH3-Stickpfad auf Main; Szenen-Events
//                       CH0/CH1 nehmen die Frame-Kopie der Szene, R8-0a)
//
// App-Level-Aktionen (Gamepad-Navigation, UI-Toggle) werden als Closures
// von AppModel nach der Initialisierung gesetzt.
//
// ContentView hat keinen Zugriff auf diesen Koordinator.
// App Layer erstellt und hält ihn für die gesamte Laufzeit.
//
// ── Protokoll-Mapping (Rev. 5) ───────────────────────────────────────────────────
//
// CH0 Akkorde:   noteOn(channel:0, note:n, velocity:)  / noteOff(channel:0, note:n)
//   → onChordActivated / onChordDeactivated tragen chord.midiNotes → gezieltes noteOff möglich.
//
// CH1 Bass:      noteOn(channel:1, note:n, velocity:)  / noteOff(channel:1, note:n)
//   → onBassNoteOff((Int)) trägt Notennummer (portalBassNote[old] in HarmonyScene).
//   → On/Off symmetrisch. Kein Tracking, kein Hard-Kill. Zielzustand erreicht.
//
// CH2 Melodie:   noteOn(channel:2, note:n, velocity:)  / noteOff(channel:2, note:n)
//   → onMelodyNoteOff((Int)) trägt Notennummer aus MelodyEngine.stop().
//   → On/Off symmetrisch. Kein Tracking, kein Hard-Kill. Zielzustand erreicht.
//
// CH3 Chord-Tones: noteOn(channel:3, note:n, velocity:)  / noteOff(channel:3, note:n)
//   → chordToneProvider: Closure, liefert Noten-Array beim NoteOn-Zeitpunkt.
//   → GamepadController fixiert Note in activeChordToneNote (Eingabeschicht-State).
//   → onChordTone(sector, note, vel) / onChordToneOff(sector, note) — vollständige Events.
//   → OutputCoordinator ist reiner Durchreicher. Kein Tracking. Endzustand CH3.

final class OutputCoordinator {

    private let scene:            HarmonyScene
    private let flightController: FlightController
    private let ledger:           NoteLedger
    private let sceneNotes:       NotePort
    /// CH0/CH1 der Szene laufen über den Rasterplaner (R8-2c); bei Raster
    /// `off` reicht er im selben Thread ans Buch durch.
    private let planner:          ScenePlanner
    private let padNotes:         NotePort
    private let config:           () -> OutputConfig

    // App-level state mutations – werden von AppModel gesetzt.
    // OutputCoordinator delegiert, trifft selbst keine AppSettings-Entscheidung.
    var onBassToggle:  () -> Void = {}
    var onNetworkPrev: () -> Void = {}
    var onNetworkNext: () -> Void = {}
    var onToggleHelp:  () -> Void = {}

    // v1-Netzwerkmodell: Hook für GraphEngine-Beobachtung.
    // Wird von AppModel gesetzt. OutputCoordinator kennt keine Details der Engine.
    // Closure erhält den Namen des aktivierten Akkords.
    var onGraphHook: ((String) -> Void)? = nil

    init(
        scene:            HarmonyScene,
        flightController: FlightController,
        ledger:           NoteLedger,
        planner:          ScenePlanner,
        config:           @escaping () -> OutputConfig
    ) {
        self.planner          = planner
        self.scene            = scene
        self.flightController = flightController
        self.ledger           = ledger
        self.sceneNotes       = ledger.port(for: .scene)
        self.padNotes         = ledger.port(for: .gamepad)
        self.config           = config
    }

    // MARK: – Lebenszyklus je Welt (R8-UI-3)
    //
    // Aufbau bindet nichts: ein Kandidat für einen Weltwechsel bleibt ohne
    // Wirkung, bis `activate()` die Szenen- und Gamepad-Callbacks setzt.
    // `deactivate()` entwertet alles, was noch unterwegs ist — jeder Callback
    // und jeder eingereihte Main-Job prüft `isActive` (gesperrt: Szenen-
    // Callbacks kommen vom Render-Thread, Gamepad und HUD-Jobs von Main).

    private let active = LockedValue(false)
    var isActive: Bool { active.get() }

    func activate() {
        active.set(true)
        setupBindings()
    }

    func deactivate() {
        active.set(false)
    }

    /// Main-Job, der nach `deactivate` nichts mehr bewirkt.
    private func onMain(after delay: Double = 0, _ body: @escaping () -> Void) {
        let job = { [weak self] in
            guard let self, self.isActive else { return }
            body()
        }
        if delay > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: job) }
        else { DispatchQueue.main.async(execute: job) }
    }

    // MARK: – Alle Verdrahtungen

    private func setupBindings() {
        bindSceneEvents()
        bindGamepadEvents()
    }

    // MARK: – Scene-Events → Output + HUD

    private func bindSceneEvents() {

        // ── CH 0: Akkord-Kugeln ────────────────────────────────────────────
        scene.onChordActivated = { [weak self] chord in
            guard let self, self.isActive else { return }
            let tonesArray = chord.midiNotes.map { Self.noteNameShort($0) }
            // Guard: ChordMapping nur setzen wenn Töne vorhanden.
            // Leere midiNotes (z. B. defekte ChordData) → kein Update, altes Mapping bleibt.
            guard !tonesArray.isEmpty else { return }
            let mapping = ChordMapping(name: chord.name, tones: tonesArray)
            self.onMain {
                // soundingChordName: klingender Akkord (wird bei Deaktivierung geleert).
                self.flightController.soundingChordName = chord.name
                // mappingChord: atomares Update – Name und Töne immer gemeinsam.
                self.flightController.mappingChord = mapping
                self.flightController.ch0Active    = true
            }
            // Noten kommen von HarmonyScene bereits oktavverschoben (Phase 3.9.1a) –
            // OutputCoordinator wendet chordOctaveShift hier nicht mehr an.
            // Render-Thread: Velocity aus der Frame-Kopie der Szene (R8-0a).
            let cfg = OutputConfig(self.scene.settings.midi)
            let vel = UInt8(max(0, min(cfg.chordVelocity, 127)))
            // Ein Akkord ist ein Schnitt im Notenbuch (Panic trifft ihn ganz
            // oder gar nicht, R8-0b).
            let notes = chord.midiNotes.map { UInt8(max(0, min($0, 127))) }
            self.planner.noteOn(channel: 0, notes: notes, velocity: vel)
            // v1-Netzwerkmodell: GraphEngine-Hook aufrufen (rein beobachtend).
            // Kein Einfluss auf Akkordauswahl, Trigger oder Audio.
            self.onGraphHook?(chord.name)
        }

        scene.onChordDeactivated = { [weak self] chord in
            guard let self, self.isActive else { return }
            self.onMain {
                // Nur soundingChordName leeren – mappingChord* bleiben als CH3-Quelle erhalten.
                if self.flightController.soundingChordName == chord.name {
                    self.flightController.soundingChordName = ""
                }
                self.flightController.ch0Active = false
            }
            // CH0: noteOff pro Note – chord.midiNotes trägt bereits die exakten,
            // beim NoteOn gesendeten (oktavverschobenen) Notennummern (Phase 3.9.1a).
            let notes = chord.midiNotes.map { UInt8(max(0, min($0, 127))) }
            self.planner.noteOff(channel: 0, notes: notes)
        }

        // ── CH 1: Bass-Portale ─────────────────────────────────────────────
        scene.onBassNoteOn = { [weak self] note in
            guard let self, self.isActive else { return }
            self.onMain { self.flightController.ch1Active = true }
            // Note kommt von HarmonyScene bereits oktavverschoben (Phase 3.9.1a).
            // Render-Thread: Velocity aus der Frame-Kopie der Szene (R8-0a).
            let cfg = OutputConfig(self.scene.settings.midi)
            let n   = UInt8(max(0, min(note, 127)))
            let vel = UInt8(max(0, min(cfg.bassVelocity, 127)))
            self.planner.noteOn(channel: 1, notes: [n], velocity: vel)
        }

        scene.onBassNoteOff = { [weak self] note in
            guard let self, self.isActive else { return }
            self.onMain { self.flightController.ch1Active = false }

            // CH1 – Symmetrisches noteOff (Zielzustand).
            //
            // Die Notennummer kommt bereits fertig oktavverschoben aus dem
            // bassOutputNotes-Snapshot der Eventquelle (HarmonyScene, Phase 3.9.1a) –
            // kein erneutes Anwenden von bassOctaveShift hier, da sich der Wert
            // seit dem NoteOn geändert haben könnte. Kein Tracking im Coordinator.
            let n = UInt8(max(0, min(note, 127)))
            self.planner.noteOff(channel: 1, notes: [n])
        }

        // ── CH 2: Melodie-Wolken ───────────────────────────────────────────
        scene.onMelodyNoteWithVelocity = { [weak self] note, velocity in
            guard let self, self.isActive else { return }
            self.onMain {
                self.flightController.ch2Active = true
                self.onMain(after: 0.3) {
                    self.flightController.ch2Active = false
                }
            }
            let n = UInt8(max(0, min(note, 127)))
            self.sceneNotes.noteOn(channel: 2, note: n, velocity: velocity)
        }

        scene.onMelodyNoteOff = { [weak self] note in
            guard let self, self.isActive else { return }
            // CH2 – Symmetrisches noteOff (Zielzustand).
            //
            // Die Notennummer kommt direkt aus MelodyEngine.stop() via HarmonyScene.
            // Kein Tracking im Coordinator. Gleiche Semantik wie CH1.
            // Ersetzt die frühere allNotesOff(channel: 2)-Zwischenlösung vollständig.
            let n = UInt8(max(0, min(note, 127)))
            self.sceneNotes.noteOff(channel: 2, note: n)
        }

        // ── Melodie-Preset-Name → HUD ──────────────────────────────────────
        scene.onMelodyPresetChanged = { [weak self] name in
            guard let self, self.isActive else { return }
            self.onMain { self.flightController.melodyPresetName = name }
        }

        // ── Annäherungs-Radar → HUD ───────────────────────────────────────
        scene.onNearestChord = { [weak self] label, prox in
            guard let self, self.isActive else { return }
            self.onMain {
                self.flightController.approachChordLabel = label
                self.flightController.approachChordProx  = prox
            }
        }

        scene.onNearestPortal = { [weak self] label, prox in
            guard let self, self.isActive else { return }
            self.onMain {
                self.flightController.approachBassLabel = label
                self.flightController.approachBassProx  = prox
            }
        }

        scene.onNearestCloud = { [weak self] _, prox in
            guard let self, self.isActive else { return }
            self.onMain {
                self.flightController.approachMelodyProx = prox
            }
        }
    }

    // MARK: – Gamepad-Events → Output + Navigation + HUD

    private func bindGamepadEvents() {
        let gp = GamepadController.shared

        // ── Melodie-Preset (L1 / R1) ──────────────────────────────────────
        // Nur einreihen: der Render-Thread besitzt den Melodie-Zustand (R8-0a).
        gp.onMelodyNext = { [weak self] in guard let self, self.isActive else { return }; self.scene.requestMelodyPresetStep(+1) }
        gp.onMelodyPrev = { [weak self] in guard let self, self.isActive else { return }; self.scene.requestMelodyPresetStep(-1) }

        // ── D-Pad oben: Bass-Mode Toggle (delegiert an AppModel) ──────────
        gp.onBassToggle = { [weak self] in guard let self, self.isActive else { return }; self.onBassToggle() }

        // ── D-Pad links/rechts: Netzwerk wechseln (delegiert an AppModel) ─
        gp.onNetworkPrev = { [weak self] in guard let self, self.isActive else { return }; self.onNetworkPrev() }
        gp.onNetworkNext = { [weak self] in guard let self, self.isActive else { return }; self.onNetworkNext() }

        // ── △ Dreieck: Panic über alle Quellen (R8-0b) ────────────────────
        gp.onAllNotesOff = { [weak self] in
            self?.ledger.panicHoldingSilence()
        }

        // ── OPTIONS (☰): Steuerungsübersicht (delegiert an AppModel) ──────
        gp.onToggleHelp = { [weak self] in guard let self, self.isActive else { return }; self.onToggleHelp() }

        // ── Linker Stick: Live-Position → HUD ─────────────────────────────
        gp.onLeftStickChanged = { [weak self] sector, _ in
            guard let self, self.isActive else { return }
            self.onMain { self.flightController.leftStickSector = sector }
        }

        // ── L3: Oktave hoch (momentary) → HUD ────────────────────────────
        gp.onL3Change = { [weak self] pressed in
            guard let self, self.isActive else { return }
            self.onMain { self.flightController.stickOctaveUp = pressed }
        }

        // ── CH3: Provider setzen (Mapping-Quelle für GamepadController) ──────
        //
        // Wird genau beim NoteOn von GamepadController abgerufen.
        // Berechnet Noten aus nearestChordNotes zum Zeitpunkt des Sektor-Eintritts.
        // Die Note lebt danach in GamepadController.activeChordToneNote —
        // der OutputCoordinator selbst trackt nichts.
        gp.chordToneProvider = { [weak self] in
            guard let self else { return [] }
            let cfg      = self.config()
            let octBoost = GamepadController.shared.stickOctaveUp ? 12 : 0
            return self.scene.nearestChordNotes.map {
                UInt8(max(0, min($0 + cfg.chordOctaveShift * 12 + octBoost, 127)))
            }
        }

        // ── Linker Stick: Akkordton spielen (CH 3) ────────────────────────
        //
        // GamepadController fixiert die Note beim NoteOn (via chordToneProvider).
        // OutputCoordinator ist reiner Durchreicher — kein Tracking, keine Berechnung.
        gp.onChordTone = { [weak self] _, note, velocity in
            guard let self, self.isActive else { return }
            self.padNotes.noteOn(channel: 3, note: note, velocity: velocity)
            self.onMain {
                self.flightController.ch3Active = true
                self.onMain(after: 0.25) {
                    self.flightController.ch3Active = false
                }
            }
        }

        gp.onChordToneOff = { [weak self] _, note in
            guard let self, self.isActive else { return }
            // CH3 – Reiner Durchreicher.
            // Die Note kommt fix von GamepadController (activeChordToneNote beim NoteOn gespeichert).
            // Kein Tracking im Coordinator. Endzustand für CH3.
            self.padNotes.noteOff(channel: 3, note: note)
        }

        // ── Touchpad → HUD ────────────────────────────────────────────────
        gp.onTouchpadChanged = { [weak self] x, y in
            guard let self, self.isActive else { return }
            self.onMain {
                self.flightController.touchpadX = x
                self.flightController.touchpadY = y
            }
        }
    }

    // MARK: – Hilfsmethoden

    /// Panic über alle Quellen (UI-Button, △): ein Schnitt im Notenbuch,
    /// schließt die Noten des MIDI-Eingangs ein (R8-0b).
    func stopAll() {
        ledger.panicHoldingSilence()
    }

    // Notennamen für HUD (war static func auf ContentView)
    private static func noteNameShort(_ midi: Int) -> String {
        let names = ["C","Db","D","Eb","E","F","F#","G","Ab","A","Bb","B"]
        return names[((midi % 12) + 12) % 12]
    }
}
