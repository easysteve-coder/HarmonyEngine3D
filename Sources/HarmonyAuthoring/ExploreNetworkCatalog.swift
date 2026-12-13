import Foundation

// MARK: – ExploreNetworkCatalog (R8-1c)
//
// Die 13 eingebauten Explore-Netze: Karten-ID, Legacy-Datei (Quelle der
// Akkorde/Voicings) und die beabsichtigten Übergänge, die über die
// Theorie-Regeln hinaus den Stil tragen (siehe ExploreNetworkConversion).
// Die erzeugten Karten liegen in `HarmonyShared/Resources/maps/<mapID>.json`.

public enum ExploreNetworkCatalog {

    public struct Entry {
        public let mapID: String
        public let name: String
        public let legacyFile: String   // ohne .txt
        public let intents: [ExploreNetworkConversion.Intent]
        /// Musikalischer Kern, der in der Karte navigierbar sein muss
        /// (Abnahme: je Schritt eine Kante source → target).
        public let expected: [(String, String)]
    }

    public static let codexStations = [
        "E","Em","B","Bm","Fis","Fism","Cis","Cism",
        "Ab","Abm","Eb","Ebm","Bb","Bbm","F","Fm",
        "C","Cm","G","Gm","D","Dm","A","Am"
    ]

    public static let entries: [Entry] = [
        // Jazz in C: Regeln tragen ii-V-I und Zwischendominanten; dazu
        // Moll-Subdominante, ♭VII und ♭III als Modal-Interchange-Farben.
        Entry(mapID: "explore-jazz", name: "Jazz", legacyFile: "network",
              intents: [.step("Fm7", "Cmaj7"), .step("Bbmaj7", "Cmaj7"), .step("Ebmaj7", "Dm7")],
              expected: [("Dm7", "G7"), ("G7", "Cmaj7"), ("A7", "Dm7"), ("Ab7", "G7"), ("Fm7", "Cmaj7")]),
        // Quintenzirkel: Dominante und Subdominante als stärkste Nachbarn —
        // Quarte aufwärts (Regel) und Quinte aufwärts (beabsichtigt).
        Entry(mapID: "explore-quinten", name: "Quintenzirkel", legacyFile: "network_quinten",
              intents: [.interval(7)],
              expected: [("G", "C"), ("C", "G"), ("C", "F"), ("C", "Am"), ("Am", "Em")]),
        Entry(mapID: "explore-diatonisch", name: "Diatonisch", legacyFile: "network_diatonisch",
              intents: [.step("Bbmaj7", "Cmaj7"), .step("Ebmaj7", "Dm7")],
              expected: [("Dm7", "G7"), ("G7", "Cmaj7"), ("Cmaj7", "Am7"), ("E7", "Am7"), ("Bm7b5", "E7")]),
        // Blues: I7–IV7–V7 in allen Tonarten. IV→I (Quinte auf) und V→IV
        // (Ganzton ab, Turnaround) sind beabsichtigt.
        Entry(mapID: "explore-blues", name: "Blues", legacyFile: "network_blues",
              intents: [.interval(7), .interval(10)],
              expected: [("C7", "F7"), ("F7", "C7"), ("G7", "C7"), ("G7", "F7"), ("Db7", "C7")]),
        // Modal: keine dominantische Auflösung; Bewegung in Ganztönen
        // (dorisch i↔♭VII, lydisch I→II, mixolydisch I→♭VII).
        Entry(mapID: "explore-modal", name: "Modal", legacyFile: "network_modal",
              intents: [.withoutRules([.vToI, .tritSubst]), .interval(2), .interval(10)],
              expected: [("Dm7", "Cmaj7"), ("Cmaj7", "Dm7"), ("Fmaj7", "G7"), ("A7", "Gmaj7"), ("Dm7", "G7")]),
        // Romantik: Terzverwandtschaft (kleine und große Terz, beide Richtungen).
        Entry(mapID: "explore-romantik", name: "Romantik", legacyFile: "network_romantic",
              intents: [.interval(3), .interval(4), .interval(8), .interval(9)],
              expected: [("Cmaj7", "Emaj7"), ("Emaj7", "Abmaj7"), ("Abmaj7", "Cmaj7"), ("Cmaj7", "Ebmaj7"), ("Caug", "Eaug")]),
        // Harmonisch Moll: Durdominante und verminderte Leittonakkorde (Regeln).
        Entry(mapID: "explore-harmonisch-moll", name: "Harm. Moll", legacyFile: "network_harmonic_minor",
              intents: [.step("Caug", "Am"), .step("Fmaj", "E")],
              expected: [("E7", "Am"), ("G#dim7", "Am"), ("Bdim", "Cmaj"), ("B7", "Em"), ("Caug", "Am")]),
        // Ganzton: Schritte in großen Sekunden, Klangfarben auf gleichem Grundton.
        Entry(mapID: "explore-ganzton", name: "Ganzton", legacyFile: "network_wholetone",
              intents: [.interval(0), .interval(2), .interval(10)],
              expected: [("Caug", "Daug"), ("Daug", "Caug"), ("Csus2", "Caug"), ("Gsus2", "G7s5"), ("C7s5", "D7s5")]),
        // Status Quo: I–IV–V in A, ♭VII, ii.
        Entry(mapID: "explore-statusquo", name: "Status Quo", legacyFile: "network_statusquo",
              intents: [.interval(7), .interval(2)],
              expected: [("A", "D"), ("D", "A"), ("E", "A"), ("A", "E"), ("G", "D"), ("G", "A"), ("Bm", "E")]),
        // Coltrane: drei Zentren im Großterzabstand, je mit eigener Dominante.
        Entry(mapID: "explore-coltrane", name: "Coltrane", legacyFile: "network_coltrane",
              intents: [.interval(4), .interval(8),
                        .step("Bmaj7", "D7"), .step("Gmaj7", "Bb7"), .step("Ebmaj7", "F#7")],
              expected: [("Bmaj7", "D7"), ("D7", "Gmaj7"), ("Gmaj7", "Bb7"), ("Bb7", "Ebmaj7"),
                         ("Ebmaj7", "F#7"), ("F#7", "Bmaj7"), ("Am7", "D7"), ("Bmaj7", "Gmaj7")]),
        // Bach d-Moll: Funktionsharmonik (Regeln), Neapolitaner → Dominante.
        Entry(mapID: "explore-bach", name: "Bach / Barock", legacyFile: "network_bach",
              intents: [.step("Ebmaj", "A7")],
              expected: [("A7", "Dm"), ("Em7b5", "A7"), ("Ebmaj", "A7"), ("F#dim7", "Gm"), ("C7", "Fmaj7")]),
        // Steven Wilson: Klangfarben auf gleichem Grundton (Line-Cliché
        // Dm → DmMaj7 → Dm7), Ganztonverschiebungen, Medianten.
        Entry(mapID: "explore-steven-wilson", name: "Steven Wilson", legacyFile: "network_steven_wilson",
              intents: [.interval(0), .interval(2), .interval(10),
                        .sequence(["Dm", "DmMaj7", "Dm7"], cyclic: false)],
              expected: [("Dm", "DmMaj7"), ("DmMaj7", "Dm7"), ("Dsus2", "Dadd9"), ("Gsus2", "G"), ("A", "Dmaj7")]),
        // Harmony Codex: die Treppe — Dur → gleichnamiges Moll → Quinte höher, 24 Stationen im Kreis.
        Entry(mapID: "explore-harmony-codex", name: "Harmony Codex", legacyFile: "network_harmony_codex",
              intents: [.path(codexStations, cyclic: true)],
              expected: zip(codexStations, codexStations.dropFirst() + [codexStations[0]]).map { ($0, $1) }),
    ]
}
