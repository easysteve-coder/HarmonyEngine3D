import Foundation

// MARK: – ChannelNoteScheduler (R8-3d-1)
//
// Zeitkern eines Kanals zwischen Notenring und Klangerzeuger — bisher im
// Render von `SynthNode`, unverändert herausgelöst, damit später auch eine
// Instrument-AU-Senke dieselben Regeln nutzt: Epoche/Folger/Lücke,
// Veraltetes (`flushStale`), Ring leeren (sofort, geplant, veraltet, Lücke,
// verspätet, voll), Warteliste, Anschlag-IDs, Mindestdauer, Teilungslimit.
//
// Nur der Render-Verbraucher ruft ihn (ein Thread); keine Allokation, kein
// Lock. Ablauf je Block (Reihenfolge ist Vertrag, Golden-Test R8-3d-1):
//   1. `beginEpoch` — Zeitbasis, ggf. `flushStale`;
//   (Verbraucher: z. B. Raum-Spur am Block beginnen)
//   2. `drain` — Ring in Senke bzw. Warteliste;
//   3. solange `nextStop(cursor:)` ein k liefert: bis k rendern, dann
//      `applyDue(at:)`.

/// Empfänger der Ereignisse (Synth-Stimmen, später Instrument-AU).
protocol ChannelNoteSink: AnyObject {
    func apply(_ event: NoteEvent)
    func allNotesOff()
    /// Ring-Schnitt an `position` mit der Marke des Schnitts (Standard:
    /// `allNotesOff`).
    func ringCut(position: Int64, tag: Int64)
}

extension ChannelNoteSink {
    func ringCut(position: Int64, tag: Int64) { allNotesOff() }
}

final class ChannelNoteScheduler: @unchecked Sendable {   // nur Render-Verbraucher

    let queue: NoteEventQueue
    let schedule: EventSchedule
    let strikes: StrikeTable
    private let clock: AudioClockPublisher?
    private let publishesClock: Bool
    private let sampleRate: Double
    private let gapOut: RenderSampleProbe
    private let epochOut: RenderSampleProbe
    private let maxSubBlocks: Int
    private let coarseStep: Int
    /// Exakter Modus (Instrument-AU, R8-3d): kein Teilungsraster — jedes
    /// Ereignis an seinem Offset; die Arbeit begrenzt die Listenkapazität.
    let exact: Bool
    private let tracker = RenderEpochBox()

    // Blockzustand (nach `beginEpoch`).
    private(set) var valid = false
    private(set) var epoch: Int64 = 0
    private(set) var blockStart: Int64 = 0
    private(set) var blockEnd: Int64 = 0
    /// Diesen Block begann eine neue Zeitbasis (Epoche gewechselt, eigener
    /// Bruch oder ungültige Zeit) — eine AU-Senke schneidet dann.
    private(set) var brokeTime = false
    private var frames = 0
    private var subBlocks = 0

    init(queue: NoteEventQueue, schedule: EventSchedule, strikes: StrikeTable,
         clock: AudioClockPublisher?, publishesClock: Bool, sampleRate: Double,
         gapOut: RenderSampleProbe, epochOut: RenderSampleProbe, maxSubBlocks: Int, coarseStep: Int,
         exact: Bool = false) {
        self.queue = queue; self.schedule = schedule; self.strikes = strikes
        self.clock = clock; self.publishesClock = publishesClock; self.sampleRate = sampleRate
        self.gapOut = gapOut; self.epochOut = epochOut
        self.maxSubBlocks = maxSubBlocks; self.coarseStep = coarseStep
        self.exact = exact
    }

    /// 1. Zeitbasis (R8-2b). Der Zeitgeber veröffentlicht; alle Synths zählen
    /// die Epoche mit denselben Regeln. Neue Epoche oder ungültige
    /// Sampelzeit: alle Termine der alten Zeitbasis verfallen — Starts
    /// verworfen, Offs sofort (sie lösen nur ihren eigenen, klingenden
    /// Anschlag). Liefert `valid`.
    @discardableResult
    func beginEpoch<S: ChannelNoteSink>(sampleTime sendTime: Int64?, hostTime: UInt64?, frameCount fc: Int,
                                       sink p: S) -> Bool {
        let sched = schedule, strikes = self.strikes
        let freshEpoch: Bool
        if publishesClock, let c = clock {
            freshEpoch = c.publish(sampleTime: sendTime, hostTime: hostTime, frameCount: fc)
        } else {
            freshEpoch = tracker.value.observe(sampleTime: sendTime, hostTime: hostTime, frameCount: fc,
                                               sampleRate: sampleRate, resets: clock?.resetCount ?? 0)
        }
        let epoch: Int64
        if publishesClock, let c = clock { epoch = c.writerEpoch }
        else if let c = clock {
            epoch = c.followerEpoch(sampleTime: sendTime, localBreak: freshEpoch,
                                    state: &tracker.follower)
        }
        else { epoch = tracker.value.epoch }
        let epochChanged = epoch != tracker.lastSeen
        tracker.lastSeen = epoch
        // Unbekannte Epoche zählt wie ungültige Zeit: keine Termine.
        let valid = sendTime != nil && epoch != AudioClockPublisher.unknownEpoch
        // Eigener Bruch bei weiterlaufender Epoche (lokale Lücke): erster
        // gültiger Block danach ist ein Wiedereinstieg.
        if freshEpoch && !publishesClock && tracker.reentryFrom == nil { tracker.reentryFrom = tracker.lastValid }
        if valid && tracker.reentryFrom == epoch {
            // Wiedereinstieg: neue Lücken-Generation; geplante Starts mit
            // älterer, fällig vor hier, stammen aus der Lücke.
            tracker.gapGeneration &+= 1
            tracker.reentrySample = sendTime ?? Int64.min
            gapOut.store(Int64(tracker.gapGeneration))
        }
        if valid { tracker.reentryFrom = nil; tracker.lastValid = epoch }
        epochOut.store(valid ? epoch : nil)
        brokeTime = freshEpoch || epochChanged || !valid
        if freshEpoch || epochChanged || !valid {
            sched.flushStale(dropStart: { on in
                if strikes.dropStart(on) { p.apply(NoteEvent(kind: .noteOff, note: on.note, velocity: 0)) }
            }) { off in
                if strikes.admit(off) != .skip { p.apply(off) }
            }
        }
        self.valid = valid
        self.epoch = epoch
        blockStart = sendTime ?? 0
        blockEnd = blockStart + Int64(fc)
        frames = fc
        subBlocks = 0
        return valid
    }

    /// 2. Ring leeren (lock-free, FIFO). Sofortige Ereignisse wirken am
    /// Blockanfang (paramUpdate-Semantik unverändert). Geplante gehen IMMER
    /// in die Warteliste, schon fällige mit Fälligkeit = Blockanfang
    /// (verspätet gezählt): so führt die Liste Ereignisse aus Ring und Liste
    /// in einer stabilen Reihenfolge zusammen — ein früher eingereihtes Off
    /// bleibt vor einem jüngeren Neuanschlag derselben Stelle. Veraltete
    /// (andere Epoche, ungültige Zeit): Start verworfen, Off sofort. `.cut`
    /// und All-Off leeren Liste und Anschlagtabelle.
    func drain<S: ChannelNoteSink>(sink p: S) {
        let sched = schedule, strikes = self.strikes
        let valid = self.valid, epoch = self.epoch, blockStart = self.blockStart
        let tracker = self.tracker
        queue.drainBatch { step in
            switch step {
            case .cut:
                sched.clear()
                strikes.reset()
                p.ringCut(position: queue.currentCutPosition, tag: queue.currentCutTag)
            case .event(let event):
                if event.kind == .allOff {
                    sched.clear()
                    strikes.reset()
                    p.allNotesOff()
                } else if event.kind == .paramUpdate || event.isImmediate {
                    // Loslassen vor Fälligkeit: ausstehender Anschlag entfällt —
                    // nur der eigene (ID ≠ 0). Ein Tasten-Off (ID 0) schließt,
                    // was jetzt klingt, und lässt geplante Anschläge stehen
                    // (R8-2c: Fremdquelle zwischen Planung und Ziel).
                    if event.kind == .noteOff && event.strike != 0 {
                        sched.cancelPendingStarts(note: event.note, strike: event.strike)
                    }
                    switch strikes.admit(event, at: valid ? blockStart : nil) {
                    case .apply: p.apply(event)
                    case .restrike:                          // offenen Anschlag erst lösen
                        p.apply(NoteEvent(kind: .noteOff, note: event.note, velocity: 0))
                        p.apply(event)
                    case .skip: break
                    case .deferUntil(let d):                 // Mindestdauer: Off später
                        if !sched.insert(event.withDue(d)) { sched.noteForcedOff(); p.apply(event) }
                    }
                } else if !valid || event.epoch != epoch {
                    if event.kind == .noteOn {
                        sched.noteStaleStart()
                        if strikes.dropStart(event) { p.apply(NoteEvent(kind: .noteOff, note: event.note, velocity: 0)) }
                    } else if strikes.admit(event) != .skip {
                        p.apply(event)
                    }
                } else if event.kind == .noteOn && event.gap != tracker.gapGeneration
                            && event.due < tracker.reentrySample {
                    // Vor dem letzten Wiedereinstieg gebucht und in der
                    // Lücke fällig: alt — nicht verspätet nachholen, auch
                    // wenn spät zugestellt (Codex ddc1831 P1, 2c0385e P2).
                    sched.noteStaleStart()
                    if strikes.dropStart(event) { p.apply(NoteEvent(kind: .noteOff, note: event.note, velocity: 0)) }
                } else {
                    var e = event
                    if e.due < blockStart { sched.noteLate(); e = e.withDue(blockStart) }
                    if !sched.insert(e) {
                        if e.kind == .noteOn {
                            sched.noteRejectedStart()          // Start ablehnen, nie verschieben
                            if strikes.dropStart(e) {
                                // Ersatzkette: wartende Vorgänger dieser Taste sind
                                // durch e überholt — mit verwerfen, Taste lösen.
                                sched.cancelPendingStarts(note: e.note, strike: 0)
                                p.apply(NoteEvent(kind: .noteOff, note: e.note, velocity: 0))
                            }
                        } else {
                            sched.noteForcedOff()              // unabweisbares Off: jetzt
                            if e.strike != 0 { sched.cancelPendingStarts(note: e.note, strike: e.strike) }
                            if strikes.admit(e) != .skip { p.apply(e) }
                        }
                    }
                }
            }
        }
    }

    /// 3a. Nächster Teilungspunkt (Offset im Block) ab `cursor`, oder nil,
    /// wenn in diesem Block nichts mehr fällig ist (bzw. Zeit ungültig).
    /// Arbeitslimit: nach `maxSubBlocks` Teilungen nur noch an Vielfachen
    /// von `coarseStep` — nie früher als geplant, höchstens
    /// `coarseStep − 1` Samples später (verspätet gezählt).
    func nextStop(cursor: Int) -> Int? {
        guard valid, let due = schedule.firstDue, due < blockEnd else { return nil }
        var k = max(cursor, Int(due - blockStart))
        if !exact && subBlocks >= maxSubBlocks {
            k = min(frames, (k + coarseStep - 1) / coarseStep * coarseStep)
        }
        return k
    }

    /// 3b. Alle bei `cursor` fälligen Ereignisse anwenden (jeder Durchlauf
    /// wendet mindestens eines an).
    func applyDue<S: ChannelNoteSink>(at cursor: Int, sink p: S) {
        let sched = schedule, strikes = self.strikes
        let t = blockStart
        while let d = sched.firstDue, d <= t + Int64(cursor) {
            let e = sched.popFirst()
            if d < t + Int64(cursor) { sched.noteLate() }
            switch strikes.admit(e, at: t + Int64(cursor)) {
            case .apply: p.apply(e)
            case .restrike:                          // offenen Anschlag erst lösen
                p.apply(NoteEvent(kind: .noteOff, note: e.note, velocity: 0))
                p.apply(e)
            case .skip: break
            case .deferUntil(let until):             // Mindestdauer: Off später
                if !sched.insert(e.withDue(until)) { sched.noteForcedOff(); p.apply(e) }
            }
        }
        subBlocks += 1
    }

    /// Nur Tests/Diagnose: Lücken-Generation (wie `gapOut`).
    var gapGeneration: UInt32 { tracker.gapGeneration }
}
