import Foundation
import simd
import HarmonyShared

// MARK: – SoundSphereDesign (Klangkugel-Pilot, Teamübergabe 21.11.2026)
//
// Reine Gestaltungsregeln der Klangkugel, ohne SceneKit: Farben, Ringe aus
// `ChordData.midiNotes`, Nebelbewegung, Label-Lage. Quelle der Werte:
// `3DHarmonyEngine-Integration.md` (Teamübergabe, Blender-Referenz).
//
// – Hüllenfarbe = Farbe der Grundton-Tonklasse.
// – Je Note ein Ring: Höhe aus der vollständigen MIDI-Nummer (Oktave zählt),
//   Farbe = Hülle gemischt mit der Tonfarbe; Terz und Septime stärker.
// – Nebelhülle: 8-s-Schleife, Schwenk ±11° / ±10° / ±18°, Phase je Kugel fest
//   (aus dem Namen, nicht zufällig — gleiche Welt, gleiches Bild).

enum SoundSphereDesign {

    typealias RGB = SIMD3<Double>   // sRGB 0…1

    // MARK: Farben

    /// Tonklassen-Farben (sRGB) nach Übergabe, Index = Tonklasse (C = 0).
    static let pitchClassColors: [RGB] = {
        // Reihenfolge der Übergabe: Quintenzirkel C G D A E H Fis Cis Gis Dis Ais F
        let fifths = [0, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10, 5]
        let hex: [UInt32] = [0x51C8EE, 0x5E96F4, 0x9180FA, 0xAC7CF7, 0xDF6AC1, 0xDB527F,
                             0xED737C, 0xBE5654, 0xB1C863, 0x80BC68, 0x51AA7D, 0x398B9A]
        var table = [RGB](repeating: .zero, count: 12)
        for (i, pc) in fifths.enumerated() { table[pc] = rgb(hex[i]) }
        return table
    }()

    static func rgb(_ hex: UInt32) -> RGB {
        RGB(Double((hex >> 16) & 0xFF), Double((hex >> 8) & 0xFF), Double(hex & 0xFF)) / 255
    }

    /// Grundton-Tonklasse aus dem Akkordnamen: Buchstabe + `#`/`b`/`is`/`es`
    /// (`C#m7`, `Fism`, `Ebmaj7`, `Bb7`, `Es`). `nil` ohne erkennbaren Grundton.
    static func rootPitchClass(_ name: String) -> Int? {
        let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11, "H": 11]
        guard let first = name.first, let base = letters[first] else { return nil }
        let rest = name.dropFirst()
        var pc = base
        let germanFlat = rest.hasPrefix("es")                                   // Des, Ges
            || ((first == "E" || first == "A") && rest.hasPrefix("s") && !rest.hasPrefix("sus"))  // Es, As — nicht Esus/Asus
        if rest.hasPrefix("#") || rest.hasPrefix("is") { pc += 1 }
        else if germanFlat || rest.hasPrefix("b") { pc -= 1 }
        return (pc % 12 + 12) % 12
    }

    /// Hüllenfarbe: Grundton; ohne erkennbaren Grundton die Farbe der tiefsten Note.
    static func hullColor(name: String, midiNotes: [Int]) -> RGB {
        let pc = rootPitchClass(name) ?? (midiNotes.min().map { (($0 % 12) + 12) % 12 } ?? 0)
        return pitchClassColors[pc]
    }

    // MARK: Ringe

    struct Ring: Equatable {
        let note: Int
        let y: Double          // Höhe relativ zum Kugelradius (−1…1)
        let radius: Double     // Ringradius relativ zum Kugelradius
        let color: RGB
        let isAccent: Bool     // Terz oder Septime
    }

    /// Ringe aus dem Voicing (tatsächliche MIDI-Nummern, auch bei Umkehrungen).
    /// Höhe: Mitte der Ringgruppe liegt unter dem Zentrum (Label darüber);
    /// ein Halbton = 0,022 Radius, absolut ab C4 (60) — tiefere Töne liegen tiefer.
    static func rings(name: String, midiNotes: [Int]) -> [Ring] {
        let hull = hullColor(name: name, midiNotes: midiNotes)
        let root = rootPitchClass(name) ?? (midiNotes.min().map { (($0 % 12) + 12) % 12 } ?? 0)
        return midiNotes.sorted().map { note in
            let y = max(-0.62, min(0.12, -0.30 + Double(note - 60) * 0.022))
            let radius = (1 - y * y).squareRoot() * 0.62
            let interval = ((note - root) % 12 + 12) % 12
            let accent = [3, 4, 10, 11].contains(interval)
            let tone = pitchClassColors[((note % 12) + 12) % 12]
            let w = accent ? 0.80 : 0.45
            return Ring(note: note, y: y, radius: radius, color: hull * (1 - w) + tone * w, isAccent: accent)
        }
    }

    // MARK: Bewegung und Lage

    static let loopDuration: Double = 8.0
    /// Schwenk der Nebelhülle in Grad (x, y, z).
    static let fogSwingDegrees = SIMD3<Double>(11, 10, 18)
    /// Feste Neigung des Innenlebens (Ringebenen sichtbar), Grad.
    static let interiorTiltDegrees: Double = 11
    /// Label-Höhe über dem Zentrum, relativ zum Radius.
    static let labelHeight: Double = 0.36

    /// Startphase je Kugel (0…8 s), stabil aus dem Namen (FNV-1a).
    static func phase(for key: String) -> Double {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return Double(h % 8000) / 1000.0
    }
}
