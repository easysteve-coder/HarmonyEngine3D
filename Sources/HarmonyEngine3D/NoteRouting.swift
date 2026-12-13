import Foundation

// MARK: – Notenziel und Route je Kanal (R8-3d)
//
// Ein Kanal spielt auf genau eine Quelle (eigener Synth oder Instrument-
// Bindung). Jede Quelle hat eigenen Ring + Zeitkern („Ring je Quelle“);
// die Route sagt, welche gerade gilt, und trägt eine Generation. Gebucht
// wird gegen die Route zum Buchungszeitpunkt; die `commandQueue` stellt nur
// zu, wenn die Generation noch gilt (sonst hat ein Quellwechsel die Taste
// bereits gelöst). Die Tabelle liegt außerhalb des Renderpfads (Lock
// zulässig): Main/Aufrufer lesen, die `commandQueue` liest und schreibt.

/// Empfänger der Noten eines Kanals (Aufrufe nur von der `commandQueue`,
/// außer `currentGap`).
protocol NoteTarget: AnyObject, Sendable {
    func noteOn(note: UInt8, velocity: UInt8)
    func noteOff(note: UInt8)
    func noteOn(note: UInt8, velocity: UInt8, strike: UInt32)
    func noteOff(note: UInt8, strike: UInt32)
    func noteOn(note: UInt8, velocity: UInt8, due: Int64, epoch: Int64, strike: UInt32, hold: UInt32,
                replaces: UInt32, gap: UInt32)
    func noteOff(note: UInt8, due: Int64, epoch: Int64, strike: UInt32, gap: UInt32)
    /// Schnitt (alle Noten aus).
    func allNotesOff()
    /// Lücken-Generation (beim Buchen gelesen, threadsicher).
    var currentGap: UInt32 { get }
    /// Schnitt mit Quittung: ID, die der Render nach einem Zyklus bestätigt,
    /// in dem er den Schnitt übergeben hat.
    func requestCutAcked() -> Int64
    func isCutAcked(_ id: Int64) -> Bool
    /// Nimmt noch Noten an? (Gestörte Instrument-Bindung: nein.)
    var acceptsNotes: Bool { get }
}

extension NoteTarget {
    var acceptsNotes: Bool { true }
}

final class RouteTable: @unchecked Sendable {   // Zustand nur unter `lock`
    struct Route: Sendable {
        let target: NoteTarget?
        let generation: UInt64
    }
    private let lock = NSLock()
    private var routes: [Route]

    init(_ targets: [NoteTarget]) {
        routes = targets.map { Route(target: $0, generation: 1) }
    }

    func route(_ channel: Int) -> Route? {
        lock.lock(); defer { lock.unlock() }
        return routes.indices.contains(channel) ? routes[channel] : nil
    }

    func isCurrent(_ channel: Int, _ generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return routes.indices.contains(channel) && routes[channel].generation == generation
            && routes[channel].target?.acceptsNotes == true
    }

    /// Wechsel beginnt: keine Quelle, neue Generation; liefert die alte.
    func beginSwitch(_ channel: Int) -> NoteTarget? {
        lock.lock(); defer { lock.unlock() }
        let old = routes[channel]
        routes[channel] = Route(target: nil, generation: old.generation &+ 1)
        return old.target
    }

    /// Wechsel fertig: neue Quelle unter neuer Generation.
    func finish(_ channel: Int, _ target: NoteTarget) {
        lock.lock(); defer { lock.unlock() }
        routes[channel] = Route(target: target, generation: routes[channel].generation &+ 1)
    }

    /// Ist `t` gerade Quelle eines Kanals?
    func isRouted(_ t: NoteTarget) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return routes.contains { $0.target === t }
    }

    var currentTargets: [NoteTarget] {
        lock.lock(); defer { lock.unlock() }
        return routes.compactMap(\.target)
    }
}

extension InstrumentBinding: NoteTarget {
    func noteOn(note: UInt8, velocity: UInt8) { noteOn(note: note, velocity: velocity, strike: 0) }
    func noteOff(note: UInt8) { noteOff(note: note, strike: 0) }
    func allNotesOff() { requestCut() }
    func requestCutAcked() -> Int64 { requestCut() }
    func isCutAcked(_ id: Int64) -> Bool { isAcked(cut: id) }
    var acceptsNotes: Bool { !isFaulted }
}

/// Ladefehler eines Instruments (Grund für die Anzeige).
struct InstrumentLoadError: Error, Equatable {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

