import Foundation

// MARK: – InputProvider
//
// Minimales Protokoll für Flug-Eingabequellen.
//
// Transportiert exakt die Rohwerte, die der FlightController für
// Flugphysik und Kameraorientierung (buildInputState) benötigt.
//
// Bewusst ausgeschlossen:
//   · Sensor-Telemetrie (Gyro, Touchpad → MIDI CC)
//     → bleibt direkt in GamepadController/FlightController.processSensors()
//   · Chord-Tone-Callbacks, Melodie-Preset, Netzwerk-Navigation
//     → Audio-Output-Layer, nicht Flugsteuerung
//   · Tastatur (WASDQE) + Maus-Drag
//     → macOS-lokale Eingaben, bleiben im FlightController selbst
//
// Erweiterungspunkt: Ein späterer TouchInputProvider für iPhone
// implementiert dieses Protokoll. FlightController bleibt dabei unverändert.

// Thread-Vertrag (R8-0a): `flightInput()` wird einmal pro Frame vom
// Render-Thread gerufen und liefert eine in sich stimmige Kopie. Die Quelle
// schreibt ihre Werte auf ihrem eigenen Thread (Gamepad: Main) und legt sie
// gelockt ab; einzelne, getrennt gelesene Properties gibt es nicht mehr.

/// Flug-Rohwerte einer Eingabequelle für genau einen Frame.
struct FlightStickInput: Equatable {
    /// Schub vorwärts: R2-Trigger (0 … 1)
    var thrustFwd: Float = 0
    /// Schub rückwärts: L2-Trigger (0 … 1)
    var thrustBwd: Float = 0
    /// Yaw-Achse des Blick-Sticks: rechter Stick X (-1 … +1)
    var lookX: Float = 0
    /// Pitch-Achse des Blick-Sticks: rechter Stick Y (-1 … +1)
    var lookY: Float = 0
    /// Vollbremse: R3 gedrückt
    var braking: Bool = false
}

protocol InputProvider: AnyObject {
    /// Von jedem Thread aufrufbar; liefert den zuletzt abgelegten Stand.
    func flightInput() -> FlightStickInput
}
