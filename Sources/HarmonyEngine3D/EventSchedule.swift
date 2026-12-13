import Foundation

// MARK: – EventSchedule (R8-2b)
//
// Warteliste geplanter Ereignisse eines `SynthNode` — nur der Audio-Thread
// (Rendercallback) liest und schreibt sie. Feste Kapazität, Speicher in
// `init`; im Callback keine Allokation, kein Lock.
//
// Ordnung: nach Fälligkeit (Sample), bei gleicher Fälligkeit in Ankunfts-
// reihenfolge (stabil) — der Produzent legt ein Off vor einen Neuanschlag
// derselben Taste, diese Reihenfolge bleibt erhalten.
//
// Löseweg (Codex-Planreview R8-2):
//   – Liste voll: ein geplanter Start wird abgelehnt (`rejectedStarts`), nie
//     eingeschoben; ein Off, das nicht mehr hineinpasst, wirkt sofort und
//     storniert ausstehende Starts derselben Note (`forcedOffs`) — kein Off
//     läuft vor seinem On, kein On bleibt offen.
//   – Ein sofortiges Off storniert ausstehende Starts derselben Note
//     (Loslassen vor Fälligkeit = Anschlag entfällt).
//   – Notaus (Cut, All-Off) leert die Liste.
//   – Neue Epoche oder ungültige Sampelzeit: `flushStale` — Starts verworfen,
//     Offs sofort.
//   – Offs mit Anschlag-ID lösen nur ihren eigenen Anschlag (`StrikeTable`):
//     das Off eines stornierten oder abgelehnten Starts bleibt wirkungslos.
//   – Schon fällige geplante Ereignisse aus dem Ring kommen mit Fälligkeit =
//     Blockanfang in die Liste, nicht direkt in den Synth — so bleibt die
//     Reihenfolge zu früher Eingereihten an derselben Stelle stabil.

final class EventSchedule: @unchecked Sendable {   // nur Audio-Thread (Tests: nach dem Render)

    static let defaultCapacity = 256

    let capacity: Int
    private let slots: UnsafeMutablePointer<NoteEvent>
    private(set) var count = 0

    // Diagnose (nur Audio-Thread schreibt; Tests lesen nach dem Render).
    private(set) var lateEvents = 0
    private(set) var rejectedStarts = 0
    private(set) var forcedOffs = 0
    private(set) var cancelledStarts = 0
    private(set) var staleStarts = 0

    init(capacity: Int = EventSchedule.defaultCapacity) {
        self.capacity = max(1, capacity)
        slots = .allocate(capacity: self.capacity)
        slots.initialize(repeating: NoteEvent(kind: .allOff, note: 0, velocity: 0), count: self.capacity)
    }

    deinit {
        slots.deinitialize(count: capacity)
        slots.deallocate()
    }

    var firstDue: Int64? { count > 0 ? slots[0].due : nil }

    /// Stabil einsortieren. `false` = voll.
    func insert(_ e: NoteEvent) -> Bool {
        guard count < capacity else { return false }
        var i = count
        while i > 0 && slots[i - 1].due > e.due {
            slots[i] = slots[i - 1]
            i -= 1
        }
        slots[i] = e
        count += 1
        return true
    }

    func popFirst() -> NoteEvent {
        let e = slots[0]
        for i in 1..<max(1, count) { slots[i - 1] = slots[i] }
        count -= 1
        return e
    }

    /// Entfernt ausstehende Starts dieser Note: mit `strike` ≠ 0 nur die
    /// dieses Anschlags (ein altes Off trifft keinen jüngeren), mit 0 alle.
    func cancelPendingStarts(note: UInt8, strike: UInt32 = 0) {
        var w = 0
        for r in 0..<count {
            let e = slots[r]
            if e.kind == .noteOn && e.note == note && (strike == 0 || e.strike == strike) {
                cancelledStarts += 1
                continue
            }
            slots[w] = e
            w += 1
        }
        count = w
    }

    func clear() { count = 0 }

    /// Zeitbasis verfallen: Starts verwerfen, Offs an `applyOff` (sofort).
    func flushStale(dropStart: (NoteEvent) -> Void = { _ in }, _ applyOff: (NoteEvent) -> Void) {
        for i in 0..<count {
            let e = slots[i]
            if e.kind == .noteOn { staleStarts += 1; dropStart(e) } else { applyOff(e) }
        }
        count = 0
    }

    func noteStaleStart() { staleStarts += 1 }

    func noteLate() { lateEvents += 1 }
    func noteRejectedStart() { rejectedStarts += 1 }
    func noteForcedOff() { forcedOffs += 1 }
}

// MARK: – RenderEpochTracker (R8-2b)
//
// Zählt zusammenhängende Zeitbasen eines Renderpfads. Der Zeitgeber zählt
// und veröffentlicht die verbindliche Epoche; die übrigen Synths prüfen
// geplante Ereignisse gegen DIESE (`publishedEpoch`) und nutzen den eigenen
// Zähler nur, um einen Bruch ihrer eigenen Zeitstempel sofort zu bemerken
// (Liste verfällt). Ohne Zeitgeber (Einzeltests) gilt der eigene Zähler.
// Neue Epoche: erster gültiger Block, nach einem Block ohne Sampelzeit, bei
// einem Sprung der Sampelzeit, bei einem Bruch der Hostzeit (rückwärts oder
// mehr als `hostTolerance` neben der erwarteten Spanne) und auf Anforderung
// (Zähler `resets`, steigt auf der Steuerseite).
// Grenze: Fällt eine Anforderung zwischen die Callbacks zweier Synths
// desselben Zyklus, wechselt einer einen Zyklus später; ein in dieser Zeit
// geplantes Ereignis kann als veraltet verworfen werden (nie falsch gespielt).

struct RenderEpochTracker {
    static let hostTolerance = 0.020

    private(set) var epoch: Int64 = 0
    private(set) var isValid = false
    private var expectedNext: Int64?
    private var lastHost: UInt64?
    private var lastFrames = 0
    private var seenResets: Int64 = 0
    private var hostMissing = false
    var seenResetCount: Int64 { seenResets }

    /// `true`, wenn mit diesem Block eine neue Epoche beginnt.
    mutating func observe(sampleTime: Int64?, hostTime: UInt64?, frameCount: Int,
                          sampleRate: Double, resets: Int64) -> Bool {
        guard let s = sampleTime else {
            isValid = false; expectedNext = nil; lastHost = nil
            return false
        }
        var fresh = expectedNext != s || resets != seenResets
        // Hostzeit kehrt nach einem Block ohne sie zurück: die Brücke ist
        // nicht mehr belegt durchgehend → neue Epoche (Codex-Nachprüfung 4).
        if hostTime == nil { hostMissing = expectedNext != nil || hostMissing }
        else if hostMissing { fresh = true; hostMissing = false }
        if let h = hostTime, let last = lastHost, !fresh {
            if h <= last {
                fresh = true
            } else {
                let actual = HostTime.seconds(fromTicks: h - last)
                let expected = Double(lastFrames) / sampleRate
                if abs(actual - expected) > Self.hostTolerance { fresh = true }
            }
        }
        if fresh { epoch += 1; seenResets = resets }
        isValid = true
        expectedNext = s + Int64(frameCount)
        lastHost = hostTime
        lastFrames = frameCount
        return fresh
    }
}

/// Veränderlicher Halter für den Rendercallback (eine Allokation in
/// `prepare`, keine im Callback).
final class RenderEpochBox: @unchecked Sendable {   // nur Audio-Thread
    var value = RenderEpochTracker()
    /// Zuletzt gesehene Epoche des Zeitgebers (Wechsel → Liste verfällt).
    var lastSeen: Int64 = 0
    /// Folger-Zustand gegenüber dem Zeitgeber.
    var follower = FollowerEpochState()
    /// Zuletzt gültige Epoche (Block mit gültiger Zeit und bekannter Epoche).
    var lastValid: Int64?
    /// Nach eigenem Bruch: Epoche davor, bis zum ersten gültigen Block.
    /// Gilt dort dieselbe Epoche weiter, ist es ein Wiedereinstieg nach
    /// lokaler Lücke (in der Lücke fällige Starts sind alt).
    var reentryFrom: Int64?
    /// Lücken-Generation (steigt mit jedem Wiedereinstieg) und Blockanfang
    /// des letzten Wiedereinstiegs.
    var gapGeneration: UInt32 = 0
    var reentrySample = Int64.min
}

// MARK: – StrikeTable (R8-2b)
//
// Je Taste die ID des klingenden Anschlags (nur Audio-Thread). Ein Off mit
// ID löst nur, wenn diese ID klingt — ein Off eines stornierten oder
// abgelehnten Anschlags löst keinen jüngeren Ton derselben Taste.

final class StrikeTable: @unchecked Sendable {   // nur Audio-Thread
    private let current: UnsafeMutablePointer<UInt32>
    private let start: UnsafeMutablePointer<Int64>     // Sample des ausgeführten Ons
    private let hold: UnsafeMutablePointer<UInt32>
    private(set) var staleOffs = 0
    private(set) var heldOffs = 0
    private(set) var implicitOffs = 0
    private(set) var droppedReplacements = 0

    /// `restrike`: On auf eine Taste, deren Anschlag noch offen ist — erst
    /// die Taste lösen, dann das On (höchstens ein offenes On je Taste;
    /// Neuanschlag geht vor Mindestdauer).
    enum Admission: Equatable { case apply, skip, deferUntil(Int64), restrike }

    init() {
        current = .allocate(capacity: 128); current.initialize(repeating: 0, count: 128)
        start = .allocate(capacity: 128); start.initialize(repeating: 0, count: 128)
        hold = .allocate(capacity: 128); hold.initialize(repeating: 0, count: 128)
    }
    deinit { current.deallocate(); start.deallocate(); hold.deallocate() }

    /// Ein On wurde verworfen (Zeitbruch, volle Liste). Ersetzte es einen
    /// offenen Anschlag (`replaces ≠ 0`), wird die Taste gelöst: `true` = der
    /// Aufrufer wendet ein Tasten-Off an. Der ersetzte Ton verstummt bis zum
    /// nächsten Anschlag — nie eine hängende Note (alle späteren Offs dieser
    /// Taste sind dann wirkungslos).
    func dropStart(_ e: NoteEvent) -> Bool {
        guard e.replaces != 0 else { return false }
        let n = Int(e.note & 0x7F)
        current[n] = 0; hold[n] = 0
        droppedReplacements += 1
        return true
    }

    /// `sample`: Stelle, an der das Ereignis wirken würde; `nil` = ohne
    /// gültige Zeit (Haltedauer gilt dann nicht, Off wirkt sofort).
    func admit(_ e: NoteEvent, at sample: Int64? = nil) -> Admission {
        let n = Int(e.note & 0x7F)
        switch e.kind {
        case .noteOn:
            let open = current[n] != 0 && (hold[n] > 0 || (e.replaces != 0 && current[n] == e.replaces))
            current[n] = e.strike
            start[n] = sample ?? 0
            hold[n] = sample == nil ? 0 : e.hold
            if open { implicitOffs += 1; return .restrike }
            return .apply
        case .noteOff:
            if e.strike != 0 && current[n] != e.strike { staleOffs += 1; return .skip }
            if e.strike != 0, let s = sample, hold[n] > 0, s < start[n] + Int64(hold[n]) {
                heldOffs += 1
                return .deferUntil(start[n] + Int64(hold[n]))
            }
            current[n] = 0; hold[n] = 0
            return .apply
        case .allOff:
            reset(); return .apply
        case .paramUpdate:
            return .apply
        }
    }

    func reset() { for i in 0..<128 { current[i] = 0; hold[i] = 0 } }
}
