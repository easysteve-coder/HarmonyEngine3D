import Foundation

// MARK: – SettingsSnapshot
//
// Unveränderliche Kopie aller Einstellungsgruppen, die außerhalb des Main
// Threads gelesen werden (R8-0a). Der Render-Thread liest `AppSettings`
// nie live: SwiftUI schreibt die `@Published`-Gruppen auf Main, ein
// gleichzeitiger Lesezugriff auf dieselbe Struktur wäre ein Datenwettlauf
// (bei Strukturen mit Strings/Arrays bis zum Absturz).
//
// Vertrag:
//   - Nur `AppSettings` schreibt, und zwar sofort im `didSet` jeder Gruppe — also
//     NACH dem Speichern des neuen Werts. Ein Lesen im `willSet` (dort feuern
//     die Combine-`$`-Publisher) lieferte den alten Wert; genau das war der
//     Fehler der früheren Flight-/MIDI-Snapshots.
//   - Jeder Thread darf `current()` lesen; er erhält immer eine in sich
//     stimmige Kopie aller Gruppen (ein Lock, eine Kopie).
//   - `HarmonyScene` holt pro Frame genau eine Kopie, damit innerhalb eines
//     Frames kein gemischter Einstellungsstand entsteht.
//
// `audio`, `worldSelection`, `midiInput` und `language` fehlen bewusst: sie
// werden ausschließlich auf Main gelesen (`audio` erreicht die AudioEngine
// über den bestehenden Main-Sink und den Audio-Befehlsweg).
//
// Schreibgrenze: `AppSettings` wird nur auf Main geschrieben. Die Mailbox
// schützt nur die abgelegte Kopie, nicht das Auslesen der Nachbargruppen in
// `publishSnapshot()` — darum die Main-Prüfung dort.

struct SettingsSnapshot {
    var flight:         FlightConfig
    var midi:           MIDIConfig
    var render:         RenderConfig
    var harmony:        HarmonyConfig
    var harmonicMagnet: HarmonicMagnetSettings

    /// Werkszustand — nur bis zur ersten Veröffentlichung durch AppSettings.
    static let defaults = SettingsSnapshot(
        flight: FlightConfig(), midi: MIDIConfig(), render: RenderConfig(),
        harmony: HarmonyConfig(), harmonicMagnet: HarmonicMagnetSettings()
    )
}

// MARK: – SettingsMailbox

/// Lockgeschützte Ablage der zuletzt veröffentlichten `SettingsSnapshot`.
/// Kein Audio-Render-Pfad liest hier (dort gilt: kein Lock).
final class SettingsMailbox: @unchecked Sendable {
    // @unchecked Sendable: der einzige veränderliche Zustand `stored` wird
    // ausschließlich unter `lock` gelesen und geschrieben.
    private let lock = NSLock()
    private var stored: SettingsSnapshot
    private var storedGeneration: UInt64 = 0

    init(initial: SettingsSnapshot = .defaults) {
        stored = initial
    }

    func publish(_ snapshot: SettingsSnapshot) {
        lock.lock()
        stored = snapshot
        storedGeneration &+= 1
        lock.unlock()
    }

    func current() -> SettingsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// Zählt Veröffentlichungen — nur für Tests und Diagnose.
    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return storedGeneration
    }
}
