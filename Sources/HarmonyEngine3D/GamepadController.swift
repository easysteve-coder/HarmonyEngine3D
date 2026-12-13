import GameController
import Foundation

// MARK: – PS5 DualSense / Xbox / MFi Gamepad-Anbindung
//
//  Achsen-Layout (DualSense):
//   Linker Stick        →  Akkordton spielen (4 Richtungen = Root/Terz/Quinte/Septime)
//                          Magnitude → Velocity  |  L3 = +8va Toggle (bistabil)
//   Rechter Stick  X/Y →  Yaw / Pitch (Blickrichtung)
//   L2 / R2            →  Schub rückwärts / vorwärts
//   L1 / R1            →  Melodie-Preset zurück / vor
//   D-Pad oben         →  Bass-Mode Toggle (Trigger ↔ Hold)
//
//  Chord-Tone-Sektor:
//   Oben   → note[0]  (Root)
//   Rechts → note[1]  (Terz)
//   Unten  → note[2]  (Quinte)
//   Links  → note[3]  (Septime)
//   Magnitude (0.4–1.0) → Velocity 50–127
//
// ── Thread-Vertrag (R8-0a) ─────────────────────────────────────────────────
//
//  Besitzer aller Zustände dieser Klasse ist der Main Thread: Value-Handler
//  laufen auf der Standard-`handlerQueue` (Main, keine andere zugewiesen),
//  Anschluss/Abzug werden auf Main umgeleitet, falls die Notification
//  anderswo ankommt.
//
//  Der Render-Thread liest ausschließlich zwei gelockte Kopien:
//    - `flightInput()`  — Schub, Blick, Bremse (InputProvider)
//    - `sensorInput()`  — Neigung, Rotation, Sensor vorhanden (nur HUD)
//  Er greift nie auf `GCController`/`GCMotion` zu.
//
//  Handler eines abgelösten Controllers (Wechsel A→B, Abzug) verwerfen ihre
//  Werte: jeder Handler prüft, ob sein Controller noch der aktuelle ist.
//
//  Sensor-CCs (Gyro, Rotation) sendet allein der Motion-Handler, gedrosselt
//  auf 20 Hz. Vor R8-0a sendete zusätzlich der Renderpfad pro Frame dieselben
//  CCs — mit anderer Quelle (Beschleunigung statt Schwerkraft auf Bluetooth),
//  wodurch derselbe CC zwischen zwei Werten springen konnte.

final class GamepadController {

    static let shared = GamepadController()

    // L3 gedrückt → Chord-Tones +1 Oktave (bistabil). Nur Main.
    private(set) var stickOctaveUp: Bool = false

    // ── Chord-Tone-Callbacks (linker Stick) ──────────────────────────────
    //  sectorIndex: 0=Root 1=Terz 2=Quinte 3=Septime
    //  velocity:    50–127 (aus Stick-Magnitude)
    //
    //  chordToneProvider: Closure, gesetzt vom OutputCoordinator.
    //    Liefert die aktuellen MIDI-Noten (bereits mit Oktavverschiebung) als UInt8-Array.
    //    Wird genau beim NoteOn (Sektor-Eintritt) abgerufen — nicht beim NoteOff.
    //    Setzt die Note für die Dauer des Tastendrucks fest.
    //
    //  onChordTone:    Stick betritt Sektor → NoteOn     (sectorIndex, note, velocity)
    //  onChordToneOff: Stick verlässt Sektor → NoteOff   (sectorIndex, note — fixiert beim NoteOn)
    //
    //  Die Note wird in activeChordToneNote gespeichert und beim NoteOff
    //  unverändert weitergegeben — unabhängig davon, ob sich der aktive Akkord
    //  zwischen On und Off geändert hat. Kein Tracking im Empfänger nötig.
    var chordToneProvider:    (() -> [UInt8])?
    var onChordTone:          ((Int, UInt8, UInt8) -> Void)?   // (sector, note, velocity)
    var onChordToneOff:       ((Int, UInt8) -> Void)?           // (sector, note)

    // ── Live-Stick-Position (linker Stick, für HUD-Visualisierung) ────────
    //  sector: 0=oben 1=rechts 2=unten 3=links  |  nil = Stick in Mitte
    //  magnitude: 0.0–1.0
    var onLeftStickChanged: ((Int?, Float) -> Void)?

    // ── Sonstige Button-Callbacks ─────────────────────────────────────────
    var onMelodyPrev:    (() -> Void)?        // L1
    var onMelodyNext:    (() -> Void)?        // R1
    var onBassToggle:    (() -> Void)?        // D-Pad oben
    var onNetworkPrev:   (() -> Void)?        // D-Pad links  ← Netzwerk zurück
    var onNetworkNext:   (() -> Void)?        // D-Pad rechts ← Netzwerk vor
    var onAllNotesOff:   (() -> Void)?        // △ Dreieck-Taste
    var onToggleHelp:    (() -> Void)?        // OPTIONS (☰) – Steuerungsübersicht
    var onL3Change:      ((Bool) -> Void)?    // L3: Oktave hoch (bistabil – Toggle)
    var onTouchpadChanged: ((Float, Float) -> Void)?  // (x, y) -1…+1 für Touchpad-HUD

    let deadzone: Float = 0.12

    /// Drosselung des Sensor-CC-Versands (20 Hz), gegen MIDI-Datenstau.
    static let sensorCCInterval: TimeInterval = 0.05

    // ── Gelockte Übergaben an den Render-Thread ───────────────────────────
    private let stickInput  = LockedValue(FlightStickInput())
    private let sensorBox   = LockedValue(GamepadSensorInput())

    /// Thread-sicher: Sensor-Stand für das HUD (letzter Motion-Handler-Wert).
    func sensorInput() -> GamepadSensorInput { sensorBox.get() }

    // ── Interner State (nur Main) ─────────────────────────────────────────
    private var controller:           GCController?
    private var lastChordSector:      Int?   = nil    // Debounce für Chord-Tone
    private var activeChordToneNote:  UInt8? = nil    // CH3-Note, festgelegt beim NoteOn
    private var lastMotionSend:       Date   = .distantPast  // Throttle 20 Hz
    private var touchpadSwipeFired:   Bool   = false  // Debounce für Touchpad-Swipe

    private init() {
        connect()
        NotificationCenter.default.addObserver(
            self, selector: #selector(controllerConnected(_:)),
            name: .GCControllerDidConnect,  object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(controllerDisconnected(_:)),
            name: .GCControllerDidDisconnect, object: nil)
    }

    // MARK: – Verbinden

    private func connect() {
        if let c = GCController.controllers().first {
            adopt(c)
        } else {
            print("🎮 Kein Gamepad gefunden – warte auf Verbindung …")
        }
    }

    /// Übernimmt `c` als aktuellen Controller. Ein vorher aktiver Controller
    /// wird zuerst sauber abgelöst (gehaltener CH3-Ton genau einmal gelöst,
    /// neutrale Flug-/Sensorwerte veröffentlicht).
    private func adopt(_ c: GCController) {
        if controller != nil, controller !== c { resetAll() }
        controller = c
        sensorBox.set(GamepadSensorInput(motionAvailable: c.motion != nil))
        setupHandlers(c)
        print("🎮 Gamepad verbunden: \(c.productCategory) – \(c.vendorName ?? "?")")
    }

    @objc private func controllerConnected(_ note: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.controllerConnected(note) }
            return
        }
        guard let c = note.object as? GCController else { return }
        adopt(c)
    }

    @objc private func controllerDisconnected(_ note: Notification) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.controllerDisconnected(note) }
            return
        }
        // Nur der aktuelle Controller darf den Zustand löschen; der Abzug eines
        // abgelösten Geräts ändert nichts (vorher: ungeprüft, Codex-Befund).
        guard let c = note.object as? GCController, c === controller else { return }
        print("🎮 Gamepad getrennt")
        resetAll()
        controller = nil
    }

    // MARK: – Linker Stick → CH3

    private func handleLeftStick(x: Float, y: Float) {
        let mag = sqrt(x*x + y*y)

        if mag < 0.40 {
            // Stick in Mitte → Off für den aktiven Sektor senden, dann Zustand löschen.
            if let old = self.lastChordSector, let note = self.activeChordToneNote {
                self.onChordToneOff?(old, note)
                self.activeChordToneNote = nil
            }
            self.lastChordSector = nil
            self.onLeftStickChanged?(nil, 0)
            return
        }

        let sector = self.dominantSector(x: x, y: y)

        // Live-HUD: immer feuern (auch wenn Sektor gleich bleibt)
        self.onLeftStickChanged?(sector, mag)

        guard sector != self.lastChordSector else { return }   // kein Doppel-Trigger

        // Sektorwechsel: Off für den alten Sektor vor On für den neuen.
        if let old = self.lastChordSector, let note = self.activeChordToneNote {
            self.onChordToneOff?(old, note)
            self.activeChordToneNote = nil
        }
        self.lastChordSector = sector

        // Note beim NoteOn fixieren: Provider jetzt abrufen (nicht beim Off).
        // Velocity: Magnitude 0.4–1.0 → 50–127
        let vel = UInt8(50 + Int(((mag - 0.4) / 0.6).clamped(to: 0...1) * 77))
        if let notes = self.chordToneProvider?(), !notes.isEmpty {
            let note = notes[min(sector, notes.count - 1)]
            self.activeChordToneNote = note
            self.onChordTone?(sector, note, vel)
        }
    }

    /// Weltwechsel (R8-UI-3, nach Panic): die gespeicherte CH3-Note ist
    /// gelöst, der Sektor vergessen; ein gehaltener Stick wird sofort neu
    /// ausgewertet (neue Welt, neuer Akkordton) statt bis zur nächsten
    /// Bewegung stumm zu bleiben. Kein Off: Panic hat die Note schon gelöst.
    func restartChordTone() {
        precondition(Thread.isMainThread)
        activeChordToneNote = nil
        lastChordSector = nil
        if let stick = controller?.extendedGamepad?.leftThumbstick {
            handleLeftStick(x: stick.xAxis.value, y: stick.yAxis.value)
        }
    }

    /// true, wenn `c` noch der aktuelle Controller ist. Handler eines
    /// abgelösten Controllers verwerfen damit ihre Werte.
    private func isCurrent(_ c: GCController?) -> Bool {
        c != nil && c === controller
    }

    // MARK: – Handler registrieren

    private func setupHandlers(_ c: GCController) {
        guard let pad = c.extendedGamepad else {
            print("⚠️  Gamepad unterstützt kein extendedGamepad-Profil"); return
        }

        // ── Linker Stick → Chord-Tones ────────────────────────────────────
        pad.leftThumbstick.valueChangedHandler = { [weak self, weak c] _, x, y in
            guard let self, self.isCurrent(c) else { return }
            self.handleLeftStick(x: x, y: y)
        }

        // ── Rechter Stick → Blickrichtung ─────────────────────────────────
        pad.rightThumbstick.valueChangedHandler = { [weak self, weak c] _, x, y in
            guard let self, self.isCurrent(c) else { return }
            let lx = self.apply(deadzone: x), ly = self.apply(deadzone: y)
            self.stickInput.mutate { $0.lookX = lx; $0.lookY = ly }
        }

        // ── Trigger: Schub ────────────────────────────────────────────────
        pad.rightTrigger.valueChangedHandler = { [weak self, weak c] _, v, _ in
            guard let self, self.isCurrent(c) else { return }
            self.stickInput.mutate { $0.thrustFwd = v }
        }
        pad.leftTrigger.valueChangedHandler  = { [weak self, weak c] _, v, _ in
            guard let self, self.isCurrent(c) else { return }
            self.stickInput.mutate { $0.thrustBwd = v }
        }

        // ── L3: Chord-Tone Oktave +1 (bistabil – Toggle) ─────────────────
        pad.leftThumbstickButton?.valueChangedHandler = { [weak self, weak c] _, _, pressed in
            guard let self, self.isCurrent(c) else { return }
            if pressed {
                self.stickOctaveUp.toggle()
                self.onL3Change?(self.stickOctaveUp)
            }
        }

        // ── R3: Vollbremse ────────────────────────────────────────────────
        pad.rightThumbstickButton?.valueChangedHandler = { [weak self, weak c] _, _, pressed in
            guard let self, self.isCurrent(c) else { return }
            self.stickInput.mutate { $0.braking = pressed }
        }

        // ── L1 / R1: Melodie-Preset ───────────────────────────────────────
        pad.leftShoulder.valueChangedHandler  = { [weak self, weak c] _, _, p in
            guard let self, self.isCurrent(c), p else { return }
            self.onMelodyPrev?()
        }
        pad.rightShoulder.valueChangedHandler = { [weak self, weak c] _, _, p in
            guard let self, self.isCurrent(c), p else { return }
            self.onMelodyNext?()
        }

        // ── D-Pad oben: Bass-Mode Toggle ──────────────────────────────────
        pad.dpad.up.valueChangedHandler = { [weak self, weak c] _, _, pressed in
            guard let self, self.isCurrent(c), pressed else { return }
            self.onBassToggle?()
        }
        // ── D-Pad links/rechts: Netzwerk wechseln ─────────────────────────
        pad.dpad.left.valueChangedHandler  = { [weak self, weak c] _, _, p in
            guard let self, self.isCurrent(c), p else { return }
            self.onNetworkPrev?()
        }
        pad.dpad.right.valueChangedHandler = { [weak self, weak c] _, _, p in
            guard let self, self.isCurrent(c), p else { return }
            self.onNetworkNext?()
        }

        // ── △ Dreieck: All Notes Off ───────────────────────────────────────
        pad.buttonY.valueChangedHandler = { [weak self, weak c] _, _, pressed in
            guard let self, self.isCurrent(c), pressed else { return }
            self.onAllNotesOff?()
        }

        // ── OPTIONS (☰): Steuerungsübersicht ein/ausblenden ───────────────
        pad.buttonMenu.valueChangedHandler = { [weak self, weak c] _, _, pressed in
            guard let self, self.isCurrent(c), pressed else { return }
            self.onToggleHelp?()
        }

        // ── Touchpad X/Y → MIDI CC (via physicalInputProfile) ───────────────
        if let dualSense = c.physicalInputProfile as? GCDualSenseGamepad {
            dualSense.touchpadPrimary.valueChangedHandler = { [weak self, weak c] (_, x, y) in
                guard let self, self.isCurrent(c) else { return }
                // HUD immer aktualisieren
                self.onTouchpadChanged?(Float(x), Float(y))
                // Swipe-Erkennung für Netzwerkwechsel (alternativ zu D-Pad)
                let fx = Float(x)
                if fx > 0.55, !self.touchpadSwipeFired {
                    self.touchpadSwipeFired = true
                    self.onNetworkNext?()
                } else if fx < -0.55, !self.touchpadSwipeFired {
                    self.touchpadSwipeFired = true
                    self.onNetworkPrev?()
                } else if abs(fx) < 0.15 {
                    self.touchpadSwipeFired = false   // Finger zur Mitte → Reset
                }
                // MIDI nur wenn aktiv
                let s = AppSettings.shared
                guard s.midi.sensorEnabled, s.midi.touchpadEnabled else { return }
                let xCC = Self.sensorCCValue(Float(x))
                let yCC = Self.sensorCCValue(Float(y))
                MIDIManager.shared.sendCC(channel: s.midi.sensorMidiChannel, cc: s.midi.touchpadXCC, value: xCC)
                MIDIManager.shared.sendCC(channel: s.midi.sensorMidiChannel, cc: s.midi.touchpadYCC, value: yCC)
            }
            print("👆 Touchpad verfügbar (physicalInputProfile)")
        } else {
            print("👆 Kein DualSense-Profil – Touchpad nicht verfügbar")
        }

        // ── GCMotion: Neigung + Rotation → HUD-Kopie, gedrosselt → MIDI CC ──
        //  Zuerst wird die Sensor-Kopie für Flug/HUD veröffentlicht (jeder
        //  Handler-Aufruf), erst danach greift die 20-Hz-Drossel für die CCs.
        if let motion = c.motion {
            motion.sensorsActive = true
            print("🔄 GCMotion verfügbar – sensorsActive gesetzt")
            motion.valueChangedHandler = { [weak self, weak c] m in
                guard let self, self.isCurrent(c) else { return }
                let tilt = Self.tilt(
                    hasGravity:   m.hasGravityAndUserAcceleration,
                    gravity:      SIMD2(Float(m.gravity.x), Float(m.gravity.y)),
                    acceleration: SIMD2(Float(m.acceleration.x), Float(m.acceleration.y))
                )
                let r = m.rotationRate
                let rotation = Self.rotationMagnitude(Float(r.x), Float(r.y), Float(r.z))
                self.sensorBox.set(GamepadSensorInput(
                    motionAvailable: true, tilt: tilt, rotationMagnitude: rotation
                ))

                let now = Date()
                guard now.timeIntervalSince(self.lastMotionSend) >= Self.sensorCCInterval else { return }
                self.lastMotionSend = now
                let midi = AppSettings.shared.midi
                for cc in Self.sensorCCs(tilt: tilt, rotationMagnitude: rotation, config: MidiRuntimeConfigSnapshot(midi)) {
                    MIDIManager.shared.sendCC(channel: midi.sensorMidiChannel, cc: cc.cc, value: cc.value)
                }
            }
            print("🔄 Motion-Sensor aktiv: Gyro + Beschleunigung verfügbar")
        } else {
            print("⚠️  c.motion ist nil – Gyro nicht verfügbar (USB-Kabel statt Bluetooth?)")
            print("    Controller: \(c.productCategory) / \(c.vendorName ?? "?")")
        }
    }

    // MARK: – Sensorberechnung (rein, testbar)

    /// Neigungsvektor für HUD und Gyro-CC. Sensor-Fusion (USB/neueres
    /// Framework) liefert die Schwerkraft; DualSense über Bluetooth liefert
    /// `hasGravityAndUserAcceleration == false`, dann ist die Gesamt-
    /// beschleunigung im Ruhezustand ≈ Schwerkraft. Nullvektor → kein Wert.
    static func tilt(hasGravity: Bool, gravity: SIMD2<Float>, acceleration: SIMD2<Float>) -> SIMD2<Float>? {
        if hasGravity { return gravity }
        return (acceleration.x != 0 || acceleration.y != 0) ? acceleration : nil
    }

    /// Betrag der Rotationsrate – 0.0 = still, 1.0 = schnell (~3 rad/s).
    static func rotationMagnitude(_ x: Float, _ y: Float, _ z: Float) -> Float {
        min(1.0, sqrt(x*x + y*y + z*z) / 3.0)
    }

    /// Bipolarer Wert −1…+1 → CC 0…127.
    static func sensorCCValue(_ v: Float) -> Int {
        max(0, min(127, Int((v + 1.0) / 2.0 * 127.0)))
    }

    /// Sensor-CCs eines Motion-Takts. Gyro und Rotation haben je einen eigenen
    /// Schalter; Rotation scheitert nicht an fehlendem Neigungswert.
    static func sensorCCs(tilt: SIMD2<Float>?, rotationMagnitude: Float,
                          config: MidiRuntimeConfigSnapshot) -> [(cc: Int, value: Int)] {
        guard config.sensorEnabled else { return [] }
        var out: [(cc: Int, value: Int)] = []
        if config.gyroEnabled, let t = tilt {
            let roll  = max(-1.0, min(1.0, t.x * config.gyroSensitivity))
            let pitch = max(-1.0, min(1.0, t.y * config.gyroSensitivity))
            out.append((config.gyroRollCC,  sensorCCValue(roll)))
            out.append((config.gyroPitchCC, sensorCCValue(pitch)))
        }
        if config.rotationEnabled {
            out.append((config.rotationCC, max(0, min(127, Int(rotationMagnitude * 127.0)))))
        }
        return out
    }

    // MARK: – Hilfsfunktionen

    /// Dominante Richtung des Sticks als Sektor 0–3
    /// 0=oben(Root)  1=rechts(Terz)  2=unten(Quinte)  3=links(Septime)
    private func dominantSector(x: Float, y: Float) -> Int {
        if abs(y) >= abs(x) {
            return y > 0 ? 0 : 2   // Oben / Unten
        } else {
            return x > 0 ? 1 : 3   // Rechts / Links
        }
    }

    private func apply(deadzone value: Float) -> Float {
        abs(value) < deadzone ? 0 : value
    }

    /// Neutralzustand bei Abzug oder Wechsel: gehaltener CH3-Ton genau einmal
    /// mit der beim On fixierten Note gelöst, Flug- und Sensorkopie neutral.
    private func resetAll() {
        stickInput.set(FlightStickInput())
        sensorBox.set(GamepadSensorInput())
        stickOctaveUp = false   // Toggle zurücksetzen beim Trennen
        onL3Change?(false)
        if let old = lastChordSector, let note = activeChordToneNote {
            onChordToneOff?(old, note)
        }
        lastChordSector     = nil
        activeChordToneNote = nil
        touchpadSwipeFired  = false
    }
}

// MARK: – GamepadSensorInput

/// Sensor-Stand des aktuellen Controllers, gelockt an den Render-Thread
/// übergeben (nur HUD; CCs sendet der Motion-Handler selbst).
struct GamepadSensorInput: Equatable {
    var motionAvailable:   Bool = false
    var tilt:              SIMD2<Float>? = nil
    var rotationMagnitude: Float? = nil
}

// MARK: – InputProvider-Conformance

extension GamepadController: InputProvider {
    /// Thread-sicher: eine stimmige Kopie aller Flugwerte (R8-0a).
    func flightInput() -> FlightStickInput { stickInput.get() }
}

// MARK: – Float-Clamp Hilfsfunktion
private extension Float {
    func clamped(to range: ClosedRange<Float>) -> Float {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
