import Foundation
import HarmonyShared

// MARK: – ExploreNetworkConversion (R8-1c)
//
// Überführt die früheren `.txt`-Netze in HarmonyMaps (Schema 1.1). Akkorde
// und Voicings werden 1:1 übernommen (Stephan-Vorgabe: Klangstand bleibt).
// Die Nachbarschaften werden neu aufgebaut (Stephan-Entscheidung 21.11.2026):
//
//   1. Theorie-Regeln für jedes geordnete Akkordpaar (a → b):
//      – V-I:       a dominantisch (7, 7♯5, Dur, übermäßig), b eine Quarte höher,
//                   b kein verminderter Akkord;
//                   ebenso verminderter Leittonakkord → einen Halbton höher
//      – ii-V:      a Moll/halbvermindert, b dominantisch, eine Quarte höher
//      – tritSubst: a Dominantseptakkord → einen Halbton tiefer (Auflösung
//                   der Tritonus-Substitution)
//      – relMajMin: Dur ↔ Moll eine kleine Terz tiefer (ungerichtet)
//      – parallelMajMin: gleicher Grundton, Dur ↔ Moll (ungerichtet)
//      – commonTone: ≥ 3 gemeinsame Töne (Dreiklänge: ≥ 2) UND terzverwandt
//                   (Grundtöne eine kleine oder große Terz auseinander),
//                   ungerichtet — Stephan 21.11.2026: Dichte etwa halbieren
//   2. Beabsichtigte Übergänge je Netz (`Intent`): Stilmerkmale, die keine
//      Regel trägt (Blues IV→I und V→IV, Coltrane-Großterzzyklus, …). Sie
//      bekommen den Typ `curated`, wenn keine Regel denselben Schritt schon
//      typisiert.
//
// Rein und deterministisch: gleiche Eingabe → byte-gleiche Karte.

public enum ExploreNetworkConversion {

    // MARK: – Akkordschreibweise

    /// Grundton (Tonklasse) und Typ aus dem Legacy-Namen, z. B. `F#m7b5`,
    /// `Fism`, `Ebmaj`, `C7s5`. `nil` bei unbekannter Schreibweise.
    public static func spell(_ name: String) -> (pitchClass: Int, type: ChordType)? {
        let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        guard let first = name.first, let base = letters[first] else { return nil }
        var rest = Substring(name.dropFirst())
        var pc = base
        if rest.hasPrefix("is") { pc += 1; rest = rest.dropFirst(2) }        // Fis, Cis
        else if rest.hasPrefix("#") { pc += 1; rest = rest.dropFirst() }
        else if rest.hasPrefix("b") && !rest.hasPrefix("b5") { pc -= 1; rest = rest.dropFirst() }
        let suffixes: [String: ChordType] = [
            "": .maj, "maj": .maj, "m": .min, "7": .dom7, "m7": .m7, "maj7": .maj7,
            "m7b5": .m7b5, "dim7": .dim7, "dim": .dim, "aug": .aug, "7s5": .aug7,
            "sus2": .sus2, "sus4": .sus4, "mMaj7": .mMaj7, "add9": .add9
        ]
        guard let type = suffixes[String(rest)] else { return nil }
        return ((pc % 12 + 12) % 12, type)
    }

    // MARK: – Beabsichtigte Übergänge

    public enum Intent: Equatable {
        /// Alle Paare, deren Grundton von a nach b um `semitones` steigt.
        case interval(Int)
        /// Ein einzelner Schritt.
        case step(String, String)
        /// Eine Folge von Stationen; `cyclic`: letzte → erste.
        case sequence([String], cyclic: Bool)
        /// Tragende Folge: jede Station hat NUR den Folgeschritt als Ausgang
        /// (Regeln und andere Intents für ihre Ausgänge entfallen) — der
        /// Autopilot kann die Folge nicht verlassen (Harmony Codex).
        case path([String], cyclic: Bool)
        /// Diese Regeltypen gelten in diesem Netz nicht (z. B. Modal: keine
        /// dominantische Auflösung). Wirkt vor allen anderen Intents.
        case withoutRules(Set<RelationType>)
    }

    // MARK: – Karte bauen

    public static let layerID = "explore"
    public static let schemaVersion = "1.1"

    private static let weights: [RelationType: Float] = [
        .vToI: 1.0, .iiToV: 0.9, .curated: 0.85, .relMajMin: 0.75,
        .tritSubst: 0.7, .parallelMajMin: 0.7, .commonTone: 0.5
    ]

    private static let dominantish: Set<ChordType> = [.dom7, .aug7, .maj, .aug]
    private static let minorish:    Set<ChordType> = [.min, .m7, .m7b5]
    private static let majorQuality: Set<ChordType> = [.maj, .maj7, .add9, .dom7]
    private static let minorQuality: Set<ChordType> = [.min, .m7, .mMaj7]
    private static let diminished:  Set<ChordType> = [.dim, .dim7, .m7b5]

    public enum ConversionError: Error, Equatable {
        case unknownSpelling(String)
        case intentUnknownChord(String)
    }

    /// Baut die HarmonyMap eines Netzes. `chords` in der Reihenfolge, die die
    /// Karte tragen soll (Legacy: nach Name sortiert).
    public static func map(id: String, name: String, chords: [ChordData],
                           intents: [Intent]) throws -> HarmonyMap {
        let spelled = try chords.map { c -> (ChordData, Int, ChordType) in
            guard let s = spell(c.name) else { throw ConversionError.unknownSpelling(c.name) }
            return (c, s.pitchClass, s.type)
        }
        let index = Dictionary(uniqueKeysWithValues: spelled.enumerated().map { ($1.0.name, $0) })
        let n = spelled.count

        // rel[a][b] = Beziehungstypen a → b
        var rel = Array(repeating: Array(repeating: Set<RelationType>(), count: n), count: n)
        func add(_ a: Int, _ b: Int, _ t: RelationType, symmetric: Bool = false) {
            guard a != b else { return }
            rel[a][b].insert(t)
            if symmetric { rel[b][a].insert(t) }
        }

        for a in 0..<n {
            let (ca, pa, ta) = spelled[a]
            for b in 0..<n where a != b {
                let (cb, pb, tb) = spelled[b]
                let up = ((pb - pa) % 12 + 12) % 12
                if dominantish.contains(ta), up == 5, !diminished.contains(tb) { add(a, b, .vToI) }
                if (ta == .dim7 || ta == .dim), up == 1, !diminished.contains(tb) { add(a, b, .vToI) }
                if minorish.contains(ta), dominantish.contains(tb), up == 5 { add(a, b, .iiToV) }
                if ta == .dom7 || ta == .aug7, up == 11, !diminished.contains(tb) { add(a, b, .tritSubst) }
                if majorQuality.contains(ta), ta != .dom7, minorQuality.contains(tb), up == 9 {
                    add(a, b, .relMajMin, symmetric: true)
                }
                if up == 0, majorQuality.contains(ta), minorQuality.contains(tb) {
                    add(a, b, .parallelMajMin, symmetric: true)
                }
                let shared = Set(ca.midiNotes.map { $0 % 12 }).intersection(cb.midiNotes.map { $0 % 12 }).count
                let smaller = min(Set(ca.midiNotes.map { $0 % 12 }).count, Set(cb.midiNotes.map { $0 % 12 }).count)
                let thirdRelated = [3, 4, 8, 9].contains(up)
                if shared >= max(2, smaller - 1), thirdRelated { add(a, b, .commonTone, symmetric: true) }
            }
        }

        for intent in intents {
            guard case .withoutRules(let excluded) = intent else { continue }
            for a in 0..<n { for b in 0..<n { rel[a][b].subtract(excluded) } }
        }

        // Beabsichtigte Übergänge: `curated`, wenn keine gerichtete Regel den
        // Schritt schon trägt.
        func intend(_ a: Int, _ b: Int) {
            guard a != b else { return }
            let directedRule: Set<RelationType> = [.vToI, .iiToV, .tritSubst]
            if rel[a][b].isDisjoint(with: directedRule) { rel[a][b].insert(.curated) }
        }
        for intent in intents {
            switch intent {
            case .interval(let semis):
                let s = (semis % 12 + 12) % 12
                for a in 0..<n { for b in 0..<n where ((spelled[b].1 - spelled[a].1) % 12 + 12) % 12 == s { intend(a, b) } }
            case .step(let x, let y):
                guard let a = index[x] else { throw ConversionError.intentUnknownChord(x) }
                guard let b = index[y] else { throw ConversionError.intentUnknownChord(y) }
                intend(a, b)
            case .sequence(let names, let cyclic):
                let ids = try names.map { nm -> Int in
                    guard let i = index[nm] else { throw ConversionError.intentUnknownChord(nm) }
                    return i
                }
                for (i, a) in ids.enumerated() where i + 1 < ids.count || cyclic {
                    intend(a, ids[(i + 1) % ids.count])
                }
            case .path, .withoutRules:
                break   // .path nach allen anderen Intents, .withoutRules davor
            }
        }
        for intent in intents {
            guard case .path(let names, let cyclic) = intent else { continue }
            let ids = try names.map { nm -> Int in
                guard let i = index[nm] else { throw ConversionError.intentUnknownChord(nm) }
                return i
            }
            for (i, a) in ids.enumerated() {
                let next: Int? = (i + 1 < ids.count || cyclic) ? ids[(i + 1) % ids.count] : nil
                for b in 0..<n where b != next { rel[a][b].removeAll() }
                if let b = next { intend(a, b) }
            }
        }

        // Kanten: ein Paar mit gleichen Typen in beiden Richtungen → eine
        // ungerichtete Kante; sonst je Richtung eine gerichtete.
        func ordered(_ s: Set<RelationType>) -> [RelationType] { RelationType.allCases.filter(s.contains) }
        func weight(_ s: Set<RelationType>) -> Float { s.compactMap { weights[$0] }.max() ?? 0.5 }
        var edges: [HarmonyEdge] = []
        for a in 0..<n {
            for b in (a + 1)..<max(a + 1, n) {
                let ab = rel[a][b], ba = rel[b][a]
                let na = spelled[a].0.name, nb = spelled[b].0.name
                if !ab.isEmpty && ab == ba {
                    edges.append(edge(na, nb, ordered(ab), directed: false, weight: weight(ab)))
                } else {
                    if !ab.isEmpty { edges.append(edge(na, nb, ordered(ab), directed: true, weight: weight(ab))) }
                    if !ba.isEmpty { edges.append(edge(nb, na, ordered(ba), directed: true, weight: weight(ba))) }
                }
            }
        }

        let used = RelationType.allCases.filter { t in edges.contains { $0.relationTypes.contains(t) } }
        let nodes = spelled.map { (c, pc, type) -> HarmonyNode in
            let root = c.midiNotes.filter { $0 % 12 == pc }.min() ?? (60 + pc)
            return HarmonyNode(id: c.name, root: root, type: type, function: .ambiguous,
                               midiNotes: c.midiNotes, tags: [], layout3D: nil, layers: nil)
        }
        return HarmonyMap(schemaVersion: schemaVersion, id: id, name: name,
                          layers: [HarmonyLayer(id: layerID, name: "Explore", relationTypes: used)],
                          nodes: nodes, edges: edges, layout: nil)
    }

    private static func edge(_ s: String, _ t: String, _ types: [RelationType],
                             directed: Bool, weight: Float) -> HarmonyEdge {
        HarmonyEdge(id: directed ? "\(s)->\(t)" : "\(s)-\(t)", source: s, target: t,
                    relationTypes: types, directed: directed, layers: [layerID],
                    weight: weight, magnetProfile: nil, bridgesTo: nil)
    }
}
