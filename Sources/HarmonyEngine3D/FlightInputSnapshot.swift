import simd

// MARK: – FlightConfigSnapshot
//
// Wert-Snapshot der für FlightController.update(...) relevanten AppSettings.flight-
// Werte (Runde 024 / E-04). Seit R8-0a gebaut aus der Frame-Kopie der Szene
// (`SettingsSnapshot`), nie aus einem Live-Lesezugriff auf AppSettings.

struct FlightConfigSnapshot: Equatable {
    let thrustForce:              Float
    let maxSpeed:                 Float
    let autopilotEnabled:         Bool
    let autopilotSpeed:           Float
    let invertPitch:              Bool
    let gamepadYawSensitivity:    Float
    let gamepadPitchSensitivity:  Float
    let magnetStrength:           Float
    let magnetRadius:             Float

    /// Aus der zuletzt veröffentlichten SettingsSnapshot (thread-sicher).
    static func current() -> FlightConfigSnapshot {
        FlightConfigSnapshot(AppSettings.shared.currentSnapshot().flight)
    }

    init(thrustForce: Float, maxSpeed: Float, autopilotEnabled: Bool, autopilotSpeed: Float,
         invertPitch: Bool, gamepadYawSensitivity: Float, gamepadPitchSensitivity: Float,
         magnetStrength: Float, magnetRadius: Float) {
        self.thrustForce = thrustForce; self.maxSpeed = maxSpeed
        self.autopilotEnabled = autopilotEnabled; self.autopilotSpeed = autopilotSpeed
        self.invertPitch = invertPitch
        self.gamepadYawSensitivity = gamepadYawSensitivity
        self.gamepadPitchSensitivity = gamepadPitchSensitivity
        self.magnetStrength = magnetStrength; self.magnetRadius = magnetRadius
    }

    init(_ f: FlightConfig) {
        self.init(
            thrustForce:             Float(f.thrustForce),
            maxSpeed:                Float(f.maxSpeed),
            autopilotEnabled:        f.autopilotEnabled,
            autopilotSpeed:          Float(f.autopilotSpeed),
            invertPitch:             f.invertPitch,
            gamepadYawSensitivity:   Float(f.gamepadYawSensitivity),
            gamepadPitchSensitivity: Float(f.gamepadPitchSensitivity),
            magnetStrength:          Float(f.magnetStrength),
            magnetRadius:            Float(f.magnetRadius)
        )
    }
}

// MARK: – MidiRuntimeConfigSnapshot
//
// Wert-Snapshot der für FlightController.processSensors() relevanten
// AppSettings.shared.midi-Werte (Runde 025 / E-05). Wie FlightConfigSnapshot
// seit R8-0a aus einer `SettingsSnapshot` bzw. einem übergebenen MIDIConfig
// gebaut, nie aus einem Live-Lesezugriff vom Render-Thread.

struct MidiRuntimeConfigSnapshot: Equatable {
    let gyroSensitivity:   Float
    let sensorEnabled:     Bool
    let gyroEnabled:       Bool
    let rotationEnabled:   Bool
    let sensorMidiChannel: Int
    let gyroRollCC:        Int
    let gyroPitchCC:       Int
    let rotationCC:        Int

    /// Aus der zuletzt veröffentlichten SettingsSnapshot (thread-sicher).
    static func current() -> MidiRuntimeConfigSnapshot {
        MidiRuntimeConfigSnapshot(AppSettings.shared.currentSnapshot().midi)
    }

    init(gyroSensitivity: Float, sensorEnabled: Bool, gyroEnabled: Bool, rotationEnabled: Bool,
         sensorMidiChannel: Int, gyroRollCC: Int, gyroPitchCC: Int, rotationCC: Int) {
        self.gyroSensitivity = gyroSensitivity; self.sensorEnabled = sensorEnabled
        self.gyroEnabled = gyroEnabled; self.rotationEnabled = rotationEnabled
        self.sensorMidiChannel = sensorMidiChannel
        self.gyroRollCC = gyroRollCC; self.gyroPitchCC = gyroPitchCC; self.rotationCC = rotationCC
    }

    init(_ m: MIDIConfig) {
        self.init(
            gyroSensitivity:   Float(m.gyroSensitivity),
            sensorEnabled:     m.sensorEnabled,
            gyroEnabled:       m.gyroEnabled,
            rotationEnabled:   m.rotationEnabled,
            sensorMidiChannel: m.sensorMidiChannel,
            gyroRollCC:        m.gyroRollCC,
            gyroPitchCC:       m.gyroPitchCC,
            rotationCC:        m.rotationCC
        )
    }
}

// MARK: – FlightInputSnapshot
//
// Immutables Bündel aller Eingaben, die FlightController.update(...) für einen
// Frame braucht (Runde 024 / E-04). Wird ausschließlich innerhalb von
// FlightController.update(...) (Renderloop-Aufrufer) aus dem aktuellen
// Input-/Ziel-Zustand gebaut – Input-Callbacks (Maus, Tastatur) schreiben nur
// noch Inputzustand, FlightState selbst wird außerhalb des Renderloops nicht
// mehr mutiert.
//
// harmonicMagnetInfluence/magnetTarget: zwei getrennte Mechanismen (siehe
// FlightController.applyMagneticForce) – harmonicMagnetInfluence liefert eine
// sanfte, profil-/score-modulierte Richtungskorrektur (keine Kraft), magnetTarget
// einen Velocity-Nudge (Kraft proportional zur Distanz). Bewusst nicht
// zusammengeführt, um die bestehende Trennung nicht zu verwischen.

struct FlightInputSnapshot {
    var keyForward:  Float = 0   // WASD-abgeleitete Translationsabsicht, additiv, -1…+1
    var keyStrafe:   Float = 0
    var keyVertical: Float = 0

    var mouseDeltaX: Float = 0   // seit dem letzten Snapshot akkumuliert, danach 0
    var mouseDeltaY: Float = 0

    var gamepadThrustFwd: Float = 0
    var gamepadThrustBwd: Float = 0
    var gamepadLookX:     Float = 0
    var gamepadLookY:     Float = 0
    var gamepadBraking:   Bool  = false

    var autopilotTarget:         simd_float3?             = nil
    var harmonicMagnetInfluence: HarmonicMagnetInfluence?  = nil
    var magnetTarget:            simd_float3?              = nil

    var config: FlightConfigSnapshot = FlightConfigSnapshot(
        thrustForce: 165.0, maxSpeed: 144.0,
        autopilotEnabled: false, autopilotSpeed: 0,
        invertPitch: false,
        gamepadYawSensitivity: 0, gamepadPitchSensitivity: 0,
        magnetStrength: 0, magnetRadius: 0
    )
}

// MARK: – FlightHUDSnapshot
//
// Immutables Bündel aller HUD-relevanten Werte, die FlightController.update(...)
// am Ende eines Frames einmalig (statt mehrerer einzelner Dispatches) auf den
// Main Thread überführt (Runde 024 / E-04, Scope C).
//
// gyroRoll/gyroPitch sind optional: nil bedeutet "diesen Frame keine neuen
// Gyro-Daten verfügbar" (GamepadController.motionGravity == nil) – der bisherige
// HUD-Wert bleibt dann unverändert, statt überschrieben zu werden (identisch zum
// bisherigen Verhalten, das in diesem Fall einfach nicht dispatchte).
//
// debugInput bewusst nicht Teil dieses Snapshots: es wird ausschließlich aus dem
// Tastatur-Callback gesetzt (nicht pro Frame), ist dort bereits Main-Thread-sicher
// (eigener DispatchQueue.main.async) und hat keinen Bezug zum Renderloop-Takt.

struct FlightHUDSnapshot {
    let currentSpeed:       Float
    let autopilotNextChord: String
    let gyroRoll:            Float?
    let gyroPitch:           Float?
    let motionAvail:         Bool
    let rotationMag:         Float
}
