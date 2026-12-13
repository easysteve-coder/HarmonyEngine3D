import XCTest
import AVFoundation
@testable import HarmonyEngine3D
import HarmonyTime
import HarmonyMIDI

// MARK: – Tests: Rasterpfad der Szene (R8-2c)
//
// Logik mit gestellter Uhr und protokollierendem Ausgang; Klang im
// Offline-Produktgraph (Planer → Notenbuch → AudioEngine → Synth).

final class FakePlanClock: PlanClock, @unchecked Sendable {
    let lock = NSLock()
    var value: PlanNow?
    init(current: Int64, epoch: Int64 = 1) { set(current, epoch: epoch) }
    func set(_ current: Int64, epoch: Int64 = 1) {
        lock.lock(); defer { lock.unlock() }
        value = PlanNow(current: current, earliest: current + 1_024, epoch: epoch, sampleRate: 48_000, bridge: nil)
    }
    func lose() { lock.lock(); value = nil; lock.unlock() }
    func now() -> PlanNow? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class PlanLog: AudioOutput {
    enum Call: Equatable {
        case on(Int, UInt8, UInt32), off(Int, UInt8, UInt32)
        case onAt(Int, UInt8, Int64, UInt32, Double), offAt(Int, UInt8, Int64, UInt32)
        case panic

        var sampleForTest: Int64 {
            switch self {
            case .onAt(_, _, let s, _, _), .offAt(_, _, let s, _): return s
            default: return -1
            }
        }
    }
    var calls: [Call] = []
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) { XCTFail("ohne ID") }
    func noteOff(channel: Int, note: UInt8) { XCTFail("ohne ID") }
    func noteOn(channel: Int, note: UInt8, velocity: UInt8, strike: UInt32) { calls.append(.on(channel, note, strike)) }
    func noteOff(channel: Int, note: UInt8, strike: UInt32) { calls.append(.off(channel, note, strike)) }
    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant, strike: UInt32,
                        holdSeconds: Double, replacing: UInt32) {
        if replacing != 0 { calls.append(.offAt(channel, note, at.sample, replacing)) }   // ersetzter Anschlag
        calls.append(.onAt(channel, note, at.sample, strike, holdSeconds))
    }
    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) {
        calls.append(.offAt(channel, note, at.sample, strike))
    }
    func panic(heldNotes: [NoteKey]) { calls.append(.panic) }
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

final class FakeUptime: @unchecked Sendable {
    var nanos: UInt64 = 1_000_000_000
    func now() -> UInt64 { nanos }
    func advance(ms: UInt64) { nanos += ms * 1_000_000 }
}

final class ScenePlannerTests: XCTestCase {

    private let up = FakeUptime()

    // 120 BPM, Raster Viertel: ein Beat = 24 000 Samples. Ursprung = erstes
    // `earliest` (current + 1 024) beim ersten Takt.
    private let beat: Int64 = 24_000

    private func make(grid: QuantizeGrid = .beat) -> (PlanLog, NoteLedger, ScenePlanner, FakePlanClock) {
        let out = PlanLog(), ledger = NoteLedger(output: out), clock = FakePlanClock(current: 0)
        ledger.setPlanClock(clock)
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false, uptime: up.now)
        planner.setConfig(.init(grid: grid, bpm: 120))
        planner.tick()                             // Ursprung bei 1 024
        return (out, ledger, planner, clock)
    }

    /// Bis kurz vor den Rasterpunkt `k` (Ziel = 1 024 + k·beat) laufen.
    private func advance(_ clock: FakePlanClock, _ planner: ScenePlanner, toBeforeBeat k: Int64) {
        clock.set(k * beat - 500)                  // earliest = Ziel − 500 + 1 024 … innerhalb 30 ms
        planner.tick()
    }

    private func T(_ k: Int64) -> Int64 { 1_024 + k * beat }
    private var beatSamples: Int64 { beat }

    func test_off_isPassThrough() {
        let (out, _, planner, _) = make(grid: .off)
        planner.noteOn(channel: 0, notes: [60, 64], velocity: 90)
        planner.noteOff(channel: 0, notes: [60, 64])
        XCTAssertEqual(out.calls, [.on(0, 60, 1), .on(0, 64, 2), .off(0, 60, 1), .off(0, 64, 2)])
    }

    func test_chordStartsOnTheGridPoint_notBefore() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60, 64], velocity: 90); planner.tick()
        XCTAssertEqual(out.calls, [], "noch nicht im Vorlauffenster")
        advance(clock, planner, toBeforeBeat: 1)
        XCTAssertEqual(out.calls, [.onAt(0, 60, T(1), 1, 0.125), .onAt(0, 64, T(1), 2, 0.125)])
    }

    func test_ABC_beforeOneGridPoint_onlyC() {
        let (out, _, planner, clock) = make()
        clock.set(3_000)
        planner.noteOn(channel: 0, notes: [60], velocity: 90); planner.tick()
        planner.noteOff(channel: 0, notes: [60]); planner.noteOn(channel: 0, notes: [62], velocity: 90); planner.tick()
        planner.noteOff(channel: 0, notes: [62]); planner.noteOn(channel: 0, notes: [64], velocity: 90); planner.tick()
        advance(clock, planner, toBeforeBeat: 1)
        XCTAssertEqual(out.calls, [.onAt(0, 64, T(1), 1, 0.125)])
    }

    func test_shortFlythrough_soundsAtGridPoint_withMinimumHold() {
        let (out, _, planner, clock) = make()
        clock.set(3_000)
        planner.noteOn(channel: 0, notes: [60], velocity: 90); planner.tick()
        planner.noteOff(channel: 0, notes: [60]); planner.tick()
        XCTAssertEqual(out.calls, [])
        up.advance(ms: 30)                                             // Gnadenfrist um
        advance(clock, planner, toBeforeBeat: 1)
        XCTAssertEqual(out.calls, [.onAt(0, 60, T(1), 1, 0.125), .offAt(0, 60, T(1), 1)],
                       "On und Off am Ziel; Mindestdauer sichert der Ausführende")
        XCTAssertEqual(planner.statistics.flythroughs, 1)
    }

    func test_change_oldOffAndNewOn_atTheSameGridPoint() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)
        clock.set(T(1) + 2_000); planner.tick()                      // A klingt
        planner.noteOff(channel: 0, notes: [60]); planner.noteOn(channel: 0, notes: [62], velocity: 90)
        planner.tick()
        XCTAssertEqual(out.calls.count, 1, "kein sofortiges Off: Wechsel wartet auf das Raster")
        advance(clock, planner, toBeforeBeat: 2)
        XCTAssertEqual(Array(out.calls.dropFirst()), [.offAt(0, 60, T(2), 1), .onAt(0, 62, T(2), 2, 0.125)])
    }

    func test_leaving_startedChord_releasesNow() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 1, notes: [40], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)
        clock.set(T(1) + 2_000)
        planner.noteOff(channel: 1, notes: [40]); planner.tick()
        XCTAssertEqual(out.calls.count, 1, "Gnadenfrist: vielleicht folgt das On des Wechsels")
        up.advance(ms: 30); planner.tick()
        // Sofort — als Termin der (vergangenen) Schranke der Taste: der
        // Ausgang führt ihn gleich aus, aber nie vor dem noch wartenden On.
        XCTAssertEqual(out.calls.last, .offAt(1, 40, T(1), 1), "Verlassen: sofort, mit der ID des Anschlags")
    }

    func test_leaving_beforeItsGridPoint_releasesAtItsTarget() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 1, notes: [40], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)                     // geplant, noch nicht begonnen
        planner.noteOff(channel: 1, notes: [40]); up.advance(ms: 30); planner.tick()
        XCTAssertEqual(out.calls, [.onAt(1, 40, T(1), 1, 0.125), .offAt(1, 40, T(1), 1)])
    }

    func test_panicBeforeCommit_nothingFollows_butNewInputPlays() {
        let (out, ledger, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90); planner.tick()
        ledger.panic()
        advance(clock, planner, toBeforeBeat: 1)
        XCTAssertEqual(out.calls, [.panic], "vor dem Panic Gewünschtes entfällt")
        planner.noteOn(channel: 0, notes: [62], velocity: 90)
        advance(clock, planner, toBeforeBeat: 2)
        XCTAssertEqual(out.calls.last, .onAt(0, 62, T(2), 1, 0.125))
    }

    func test_noClock_playsImmediately_andCounts() {
        let (out, _, planner, clock) = make()
        clock.lose()
        planner.noteOn(channel: 0, notes: [60], velocity: 90); planner.tick()
        XCTAssertEqual(out.calls, [.on(0, 60, 1)])
        XCTAssertEqual(planner.statistics.immediateFallbacks, 1)
        planner.noteOff(channel: 0, notes: [60]); planner.tick()
        XCTAssertEqual(out.calls.last, .off(0, 60, 1), "auch der Rückweg sofort")
    }

    func test_switchingOff_executesPendingNow_thenPassThrough() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90); planner.tick()
        planner.setConfig(.init(grid: .off, bpm: 120))
        XCTAssertEqual(out.calls, [.on(0, 60, 1)])
        planner.noteOff(channel: 0, notes: [60])
        XCTAssertEqual(out.calls.last, .off(0, 60, 1))
    }

    func test_noteHeldBeforeGridWasEnabled_isReleasedDirectly() {
        let (out, _, planner, _) = make(grid: .off)
        planner.noteOn(channel: 1, notes: [40], velocity: 90)
        planner.setConfig(.init(grid: .beat, bpm: 120))               // übernimmt 40 als begonnen
        planner.noteOff(channel: 1, notes: [40]); up.advance(ms: 30); planner.tick()
        XCTAssertEqual(out.calls, [.on(1, 40, 1), .off(1, 40, 1)], "kein Hänger beim Umschalten")
    }

    /// Fremdquelle schlägt dieselbe Taste zwischen Planung und Ziel an: ihr
    /// Neuanschlag reiht sich hinter den Termin (Schranke), gepaart.
    func test_foreignStrikeBetweenPlanAndTarget_queuesBehindTheTarget() {
        let (out, ledger, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)                     // S = 1 geplant
        ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: 60, velocity: 70)
        XCTAssertEqual(out.calls, [.onAt(0, 60, T(1), 1, 0.125), .offAt(0, 60, T(1), 1), .onAt(0, 60, T(1), 2, 0)])
        clock.set(T(1) + 2_000)                                      // Schranke vorbei
        ledger.noteOff(NoteOwner(.midiExternalSource), channel: 0, note: 60)
        XCTAssertEqual(out.calls.count, 3, "Szene hält weiter")
        planner.noteOff(channel: 0, notes: [60]); up.advance(ms: 30); planner.tick()
        XCTAssertEqual(out.calls.last, .offAt(0, 60, T(1), 2), "das offene On schließt (Schranke)")
    }

    // MARK: Codex-Review 2c

    /// Befund 1: Panic vor dem Ausschalten bzw. vor dem Uhr-Fallback —
    /// keine Absicht von vor dem Panic klingt danach.
    func test_panicThenSwitchOff_orClockLoss_startsNothingOld() {
        do {
            let (out, ledger, planner, clock) = make()
            clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90); planner.tick()
            ledger.panic()
            planner.setConfig(.init(grid: .off, bpm: 120))
            XCTAssertEqual(out.calls, [.panic])
        }
        do {
            let (out, ledger, planner, clock) = make()
            clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90); planner.tick()
            ledger.panic(); clock.lose(); planner.tick()
            XCTAssertEqual(out.calls, [.panic])
        }
    }

    /// Befund 5: die Szene meldet einen Wechsel als Off und On in getrennten
    /// Aufrufen; ein Takt dazwischen darf das Off nicht als Verlassen nehmen.
    func test_changeSplitAcrossTicks_staysOneChangeAtTheGrid() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)
        clock.set(T(1) + 2_000); planner.tick()
        planner.noteOff(channel: 0, notes: [60]); planner.tick()      // Takt zwischen Off und On
        up.advance(ms: 10)
        planner.noteOn(channel: 0, notes: [62], velocity: 90); planner.tick()
        up.advance(ms: 30); planner.tick()
        XCTAssertEqual(out.calls.count, 1, "kein sofortiges Off")
        advance(clock, planner, toBeforeBeat: 2)
        XCTAssertEqual(Array(out.calls.dropFirst()), [.offAt(0, 60, T(2), 1), .onAt(0, 62, T(2), 2, 0.125)])
    }

    /// Befund 4: Zeitbruch (neue Epoche) — weiter Gewünschtes wird am
    /// nächsten Rasterpunkt der neuen Zeitbasis neu angeschlagen, das alte
    /// Anschlag-ID-Paar geschlossen.
    func test_timeBreak_rebooksDesired_inNewEpoch() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)                       // S1 @ T1, Epoche 1
        // Bruch: neuer Ursprung = earliest 1 524, zugleich Rasterpunkt (Beat 0).
        clock.set(500, epoch: 2); planner.tick()
        let newT: Int64 = 1_524
        XCTAssertEqual(Array(out.calls.dropFirst()), [.offAt(0, 60, newT, 1), .onAt(0, 60, newT, 2, 0.125)])
    }

    /// Nachprüfung P4: ein Takt im Buchungsfenster nach A-Off bucht nicht,
    /// solange die Gnadenfrist läuft; das kurz danach folgende B-On landet
    /// am selben Rasterpunkt.
    func test_bookingWindow_respectsGrace() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)
        clock.set(T(1) + 2_000); planner.tick()
        planner.noteOff(channel: 0, notes: [60])
        advance(clock, planner, toBeforeBeat: 2)                     // im Fenster, Frist läuft
        XCTAssertEqual(out.calls.count, 1)
        up.advance(ms: 11)
        planner.noteOn(channel: 0, notes: [62], velocity: 90); planner.tick()
        XCTAssertEqual(Array(out.calls.dropFirst()), [.offAt(0, 60, T(2), 1), .onAt(0, 62, T(2), 2, 0.125)])
    }

    /// Ein gebuchtes Ziel wird nicht ersetzt: was danach kommt, gilt für den
    /// nächsten Rasterpunkt.
    func test_bookedTarget_isNotReplaced_laterChangeGoesToNextGrid() {
        let (out, _, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)                     // B = 60 @ T1 gebucht
        planner.noteOff(channel: 0, notes: [60]); planner.noteOn(channel: 0, notes: [64], velocity: 90)
        planner.tick()                                               // noch vor T1
        XCTAssertEqual(out.calls, [.onAt(0, 60, T(1), 1, 0.125)])
        advance(clock, planner, toBeforeBeat: 2)
        XCTAssertEqual(Array(out.calls.dropFirst()), [.offAt(0, 60, T(2), 1), .onAt(0, 64, T(2), 2, 0.125)])
    }

    /// Nachprüfung P3: Uhrentausch = Zeitbruch → weiter Gewünschtes wird neu gebucht.
    func test_clockSwap_rebooksDesired() {
        let (out, ledger, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)
        let other = FakePlanClock(current: 500, epoch: 7)
        ledger.setPlanClock(other)
        planner.setClock(other); planner.tick()
        XCTAssertEqual(Array(out.calls.dropFirst()), [.offAt(0, 60, 1_524, 1), .onAt(0, 60, 1_524, 2, 0.125)])
    }

    /// R8-2: Tempowechsel ohne Sprung — die Beatachse läuft stetig weiter.
    func test_tempoChange_keepsBeatPosition() {
        let (out, _, planner, clock) = make()                          // 120 BPM, Ursprung 1 024
        clock.set(30_000); planner.tick()                              // earliest = 31 024 = Ursprung + 30 000 (Beat 1,25)
        planner.setConfig(.init(grid: .beat, bpm: 60))
        planner.tick()                                                 // ab hier 60 BPM
        planner.noteOn(channel: 0, notes: [60], velocity: 90)
        // Beat 2 liegt 0,75 Beat · 48 000 = 36 000 Samples nach Beat 1,25.
        let target: Int64 = 1_024 + 30_000 + 36_000
        clock.set(target - 1_024 - 500); planner.tick()
        XCTAssertEqual(out.calls, [.onAt(0, 60, target, 1, 0.25)], "Raster 1/4 bei 60 BPM, Mindestdauer 1/16 = 250 ms")
    }

    /// Codex 6e8fe6c P2: Blockuhr mit 1 024 Samples — der erste mögliche
    /// Rasterpunkt wird gebucht, nicht übersprungen.
    func test_blockClock_doesNotSkipGridPoints() {
        let out = PlanLog(), ledger = NoteLedger(output: out)
        let pub = AudioClockPublisher(sampleRate: 48_000)
        let clock = InternalPlanClock(publisher: pub, requireFresh: false)
        ledger.setPlanClock(clock)
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false, uptime: up.now)
        planner.setConfig(.init(grid: .sixteenth, bpm: 120))          // 6 000 Samples
        pub.publish(sampleTime: 0, hostTime: nil, frameCount: 1_024)
        planner.tick()                                                 // Ursprung 2 048
        planner.noteOn(channel: 0, notes: [60], velocity: 90)
        var t: Int64 = 1_024
        while t < 40_000 && out.calls.isEmpty {
            pub.publish(sampleTime: t, hostTime: nil, frameCount: 1_024); planner.tick(); t += 1_024
        }
        XCTAssertEqual(out.calls.first, .onAt(0, 60, 2_048 + 6_000, 1, 0.125), "erster Rasterpunkt")
    }

    /// Codex 6e8fe6c P2: Raster live einschalten, während die Szene A hält —
    /// der erste Wechsel A→B bleibt ein Wechsel am Raster (keine Lücke).
    func test_enablingGridWhileHolding_firstChangeStaysTogether() {
        let (out, _, planner, clock) = make(grid: .off)
        planner.noteOn(channel: 0, notes: [60], velocity: 90)          // sofort, Strike 1
        planner.setConfig(.init(grid: .beat, bpm: 120))
        clock.set(3_000); planner.tick()
        planner.noteOff(channel: 0, notes: [60]); planner.noteOn(channel: 0, notes: [62], velocity: 90)
        planner.tick()                                                 // Ursprung = Rasterpunkt 4 024
        XCTAssertFalse(out.calls.contains(.off(0, 60, 1)), "kein sofortiges Off für A")
        XCTAssertEqual(out.calls.count, 3)
        XCTAssertEqual(out.calls[1], .offAt(0, 60, out.calls[1].sampleForTest, 1))
        XCTAssertEqual(out.calls[2], .onAt(0, 62, out.calls[1].sampleForTest, 2, 0.125), "Off und On am selben Ziel")
    }

    /// Codex 6e8fe6c P3: Uhrentausch mit gleicher Epochennummer.
    func test_clockSwap_sameEpoch_rebooksAtNewBeatZero() {
        let (out, ledger, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)
        let other = FakePlanClock(current: 500, epoch: 1)
        ledger.setPlanClock(other)
        planner.setClock(other); planner.tick()
        XCTAssertEqual(Array(out.calls.dropFirst()), [.offAt(0, 60, 1_524, 1), .onAt(0, 60, 1_524, 2, 0.125)])
    }

    /// Fremdquelle hält über den Wechsel: der Wechsel der Szene schlägt sie
    /// nicht ab (Besitz) — Off kommt erst, wenn auch sie loslässt.
    func test_foreignHoldsAcrossChange_isNotReleasedByScene() {
        let (out, ledger, planner, clock) = make()
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        advance(clock, planner, toBeforeBeat: 1)
        clock.set(T(1) + 2_000)
        ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: 60, velocity: 70)   // Off 1, On 2
        planner.noteOff(channel: 0, notes: [60]); planner.noteOn(channel: 0, notes: [62], velocity: 90)
        advance(clock, planner, toBeforeBeat: 2)
        XCTAssertFalse(out.calls.contains(.offAt(0, 60, T(2), 2)), "60 gehört noch der Fremdquelle")
        XCTAssertEqual(out.calls.last, .onAt(0, 62, T(2), 3, 0.125))
        ledger.noteOff(NoteOwner(.midiExternalSource), channel: 0, note: 60)
        XCTAssertEqual(out.calls.last, .offAt(0, 60, T(1), 2), "Schranke T1 noch < 1 s her")
    }
}

// MARK: – Produktgraph

final class ScenePlannerGraphTests: XCTestCase {

    /// Offline: Szene → Planer → Notenbuch → AudioEngine → Synth. Der Akkord
    /// beginnt genau auf dem Rasterpunkt; ein kurzer Durchflug klingt
    /// mindestens die Mindestdauer.
    func test_productGraph_chordOnsetOnGridPoint() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let ae = AudioEngine(offlineRenderingFormat: format)
        let clock = InternalPlanClock(publisher: try XCTUnwrap(ae.audioClock), requireFresh: false)
        let ledger = NoteLedger(output: ae)
        ledger.setPlanClock(clock)
        let up = FakeUptime()                                          // Zeit = gerenderte Samples
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false, uptime: up.now)
        planner.setConfig(.init(grid: .sixteenth, bpm: 120))          // 6 000 Samples
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        var out: [Float] = []
        func render(_ blocks: Int) throws {
            for _ in 0..<blocks {
                XCTAssertEqual(try ae.renderOfflineForTest(frames: 512, into: buffer), .success)
                up.nanos += 512 * 1_000_000_000 / 48_000
                planner.tick()
                ae.flushCommandsForTest()
                out.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512))
            }
        }
        try render(2)                                                  // Ursprung beim ersten Takt mit Uhr
        let originNow = try XCTUnwrap(clock.now())
        planner.noteOn(channel: 0, notes: [60, 64, 67], velocity: 100)
        planner.noteOff(channel: 0, notes: [60, 64, 67])               // kurzer Durchflug
        try render(60)
        // Ursprung = earliest beim ersten Takt (Block 0 begonnen bei 0 → 512 + 512).
        let origin = 1_024
        let firstSound = try XCTUnwrap(out.firstIndex { $0 != 0 }, "Akkord klingt")
        // Hüllkurve beginnt am Startsample bei 0: der Rasterpunkt ist das
        // Sample davor. Vor ihm exakt Stille, direkt danach Klang.
        let gridPoint = firstSound - 1
        XCTAssertEqual((gridPoint - origin) % 6_000, 0, "Einsatz auf dem Rasterpunkt (±0)")
        XCTAssertTrue(out[0..<gridPoint].allSatisfy { $0 == 0 })
        XCTAssertGreaterThan(Int64(gridPoint), originNow.earliest)
        let onset = gridPoint
        // Mindestdauer 125 ms = 6 000 Samples: kurz vor deren Ende noch voll.
        let late = out[(onset + 5_500)..<(onset + 5_900)].map(abs).max() ?? 0
        let early = out[(onset + 500)..<(onset + 900)].map(abs).max() ?? 0
        XCTAssertGreaterThan(late, early * 0.5, "klingt noch (keine Freigabe vor der Mindestdauer)")
        XCTAssertEqual(planner.statistics.flythroughs, 1)
        ae.allNotesOff()
    }
}

// MARK: – MIDI-Clock senden (R8-2)

private final class ClockLog: TransportClockOut {
    var events: [(UInt8, UInt64)] = []
    func transportClock(_ byte: UInt8, atHostTicks: UInt64) { events.append((byte, atHostTicks)) }
    func transportStop() { events.append((0xFC, 0)) }
}

private final class BridgedClock: PlanClock, @unchecked Sendable {
    var current: Int64 = 0
    let bridge = HostSampleClock(anchorSample: 0, anchorHostSeconds: 100, sampleRate: 48_000)
    func now() -> PlanNow? {
        PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: bridge)
    }
}

final class TransportClockTests: XCTestCase {

    func test_clock_startThen24PerBeat_followsTempo_stopWhenOff() {
        let ledger = NoteLedger(output: PlanLogSink())
        let clock = BridgedClock(), log = ClockLog()
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false)
        planner.setClockOut(log)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        var s: Int64 = 0
        while s < 48_000 { clock.current = s; planner.tick(); s += 240 }   // 1 s, alle 5 ms
        XCTAssertEqual(log.events.first?.0, 0xFA, "Start zuerst")
        let pulses = log.events.filter { $0.0 == 0xF8 }.map(\.1)
        XCTAssertEqual(pulses.count, 48 + 1, "120 BPM: 48 Impulse je Sekunde (+ der erste)")
        let tick = HostTime.ticks(fromSeconds: 1.0 / 48)                // 1/24 Beat bei 120 BPM
        for (a, b) in zip(pulses, pulses.dropFirst()) {
            XCTAssertEqual(Double(b) - Double(a), Double(tick), accuracy: Double(tick) * 0.001)
        }
        planner.setConfig(.init(grid: .off, bpm: 120))
        XCTAssertEqual(log.events.last?.0, 0xFC, "Stopp beim Ausschalten")
    }
}

private final class PlanLogSink: AudioOutput {
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {}
    func noteOff(channel: Int, note: UInt8) {}
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

// MARK: – MIDI-Clock folgen (R8-2)

final class ExternalClockTempoTests: XCTestCase {

    func test_decoder_recognizesRealtimeWords_only() {
        XCTAssertEqual(MIDIInputDecoder.systemRealtime(fromWord: 0x10F8_0000), 0xF8)
        XCTAssertEqual(MIDIInputDecoder.systemRealtime(fromWord: 0x10FA_0000), 0xFA)
        XCTAssertNil(MIDIInputDecoder.systemRealtime(fromWord: 0x10F2_0000), "Song Position: nicht Echtzeit")
        XCTAssertNil(MIDIInputDecoder.systemRealtime(fromWord: 0x2090_3C64), "Note-On")
    }

    func test_tempoFromClock_thenLost() {
        let ext = ExternalClockTempo()
        let interval = 60.0 / (100 * 24)                                  // 100 BPM
        var t = 10.0
        ext.receive(0xFA, atHostSeconds: t)
        for _ in 0..<60 { ext.receive(0xF8, atHostSeconds: t); t += interval }
        XCTAssertEqual(ext.bpm(nowSeconds: t), 100)
        XCTAssertNil(ext.bpm(nowSeconds: t + 1.3), "zwei Beats (1,2 s) ohne Impuls: verloren")
    }

    func test_planner_usesExternalTempo_fallsBackWhenLost() {
        let ledger = NoteLedger(output: PlanLogSink())
        let clock = FakePlanClock(current: 0)
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false)
        let external = StubTempo(); external.value = 60
        planner.setExternalTempo(external)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()                                                    // Ursprung 1 024, 60 BPM
        // Ziel bei 60 BPM: 1 024 + 48 000 (statt + 24 000 bei 120).
        clock.set(1_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        clock.set(48_000 - 500); planner.tick()
        XCTAssertEqual(planner.statistics.commits, 1, "gebucht auf Beat 1 bei 60 BPM")
        external.value = nil
        planner.tick()                                                    // zurück auf 120: kein Fehler
        XCTAssertEqual(planner.statistics.commits, 1)
    }
}

private final class StubTempo: ExternalTempoSource {
    var value: Double?
    var start: (generation: Int, hostSeconds: Double)?
    func state(nowSeconds: Double) -> ExternalClockState {
        ExternalClockState(bpm: value, phaseGeneration: start?.generation, phaseHostSeconds: start?.hostSeconds)
    }
}

final class ExternalClockPhaseTests: XCTestCase {

    func test_firstTickAfterStart_isBeatZero_once() {
        let ext = ExternalClockTempo()
        ext.receive(0xF8, atHostSeconds: 5.0)
        XCTAssertNil(ext.phase(), "Clock ohne Start: keine Phase")
        ext.receive(0xFA, atHostSeconds: 5.01)
        ext.receive(0xF8, atHostSeconds: 5.02)
        XCTAssertNil(ext.phase(), "erst mit belastbarem Tempo")
        var t = 5.045
        while ext.phase() == nil && t < 6 { ext.receive(0xF8, atHostSeconds: t); t += 0.025 }
        XCTAssertEqual(ext.phase()?.generation, 1)
        XCTAssertEqual(ext.phase()?.hostSeconds, 5.02, "Beat 0 bleibt auf dem ersten Impuls")
        for _ in 0..<10 { ext.receive(0xF8, atHostSeconds: t); t += 0.025 }
        XCTAssertEqual(ext.phase()?.generation, 1, "genau einmal")
    }

    /// Externer Start → Beat 0 auf dessen Hostzeit (über die Brücke); der
    /// nächste Rasterpunkt liegt ein Beat danach.
    func test_planner_takesExternalStartAsBeatZero() {
        final class Bridged: PlanClock, @unchecked Sendable {
            var current: Int64 = 0
            let bridge = HostSampleClock(anchorSample: 0, anchorHostSeconds: 100, sampleRate: 48_000)
            func now() -> PlanNow? {
                PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: bridge)
            }
        }
        let clock = Bridged()
        let rec = BookingLog()
        let planner = ScenePlanner(ledger: NoteLedger(output: rec), clock: clock, runsTimer: false)
        let ext = StubTempo()
        planner.setExternalTempo(ext)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()                                                    // eigener Ursprung 1 024
        ext.value = 120; ext.start = (1, 100.5)                                            // Start: Beat 0 bei Sample 24 000
        clock.current = 30_000; planner.tick()
        planner.noteOn(channel: 0, notes: [60], velocity: 90)
        clock.current = 48_000 - 1_024 - 300; planner.tick()
        XCTAssertEqual(rec.targets, [48_000], "Beat 1 nach externem Beat 0 (24 000)")
    }
}

private final class BookingLog: AudioOutput {
    var targets: [Int64] = []
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {}
    func noteOff(channel: Int, note: UInt8) {}
    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant, strike: UInt32,
                        holdSeconds: Double, replacing: UInt32) { targets.append(at.sample) }
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

// MARK: – Codex 7c7c7f8

final class TransportReviewTests: XCTestCase {

    private final class Sink: MIDIByteSink, @unchecked Sendable {
        var log: [[UInt8]] = []
        func send(_ b: [UInt8]) { log.append(b) }
    }

    private final class Bridged: PlanClock, @unchecked Sendable {
        var current: Int64 = 0
        // Hostzeit = Sample · 1 000 Ticks über die Brücke (Sekunde ↔ Ticks real).
        let bridge = HostSampleClock(anchorSample: 0, anchorHostSeconds: 1, sampleRate: 48_000)
        func now() -> PlanNow? {
            PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: bridge)
        }
    }

    /// P1: Ausschalten vor dem ersten fälligen Puls — danach kommt nur FC,
    /// nie mehr FA/F8. Panic (Noten) lässt die Clock stehen.
    func test_stopBeforeFirstPulse_onlyStop_andPanicKeepsClock() {
        let sink = Sink(), clock = Bridged()
        let hostNow = LockedTicks()
        let midi = MIDIManager(sink: sink, now: { hostNow.value })
        let planner = ScenePlanner(ledger: NoteLedger(output: midi), clock: clock, runsTimer: false)
        planner.setClockOut(midi)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()                                                  // FA + F8 geplant, nicht fällig
        midi.panic(heldNotes: [])
        XCTAssertGreaterThan(midi.scheduler.pendingCount, 0, "Panic lässt Clock-Aufträge stehen")
        planner.setConfig(.init(grid: .off, bpm: 120))
        hostNow.value = .max / 2; midi.scheduler.sendDueForTest()
        let transport = sink.log.filter { $0.count == 1 }
        XCTAssertEqual(transport, [[0xFC]], "nur Stopp")
    }

    /// P2: Clock spät eingeschaltet — kein Burst alter Pulse.
    func test_lateClockEnable_noBurst() {
        let clock = Bridged(), log = ClockLog()
        let planner = ScenePlanner(ledger: NoteLedger(output: PlanLogSink()), clock: clock, runsTimer: false)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        var s: Int64 = 0
        while s < 96_000 { clock.current = s; planner.tick(); s += 240 }  // 2 s ohne Clock
        planner.setClockOut(log)
        planner.tick()
        let pulses = log.events.filter { $0.0 == 0xF8 }
        XCTAssertLessThanOrEqual(pulses.count, 3, "nur erreichbare Pulse, kein Nachholen")
        let earliestTicks = HostTime.ticks(fromSeconds: 1 + Double(clock.current + 1_024) / 48_000)
        XCTAssertGreaterThanOrEqual(pulses.first?.1 ?? 0, earliestTicks - 1, "neuer Lauf: nichts verspätet")
        XCTAssertGreaterThanOrEqual(log.events.first(where: { $0.0 == 0xFA })?.1 ?? 0, earliestTicks - 1)
    }

    /// P2: Tempowechsel nach einer Buchung — derselbe Beat wird nicht doppelt belegt.
    func test_tempoChangeAfterBooking_noDoubleGridPoint() {
        let rec = BookingLogPublic()
        let clock = FakePlanClock(current: 0), up = FakeUptime()
        let planner = ScenePlanner(ledger: NoteLedger(output: rec), clock: clock, runsTimer: false, uptime: up.now)
        planner.setConfig(.init(grid: .beat, bpm: 120)); planner.tick()   // Ursprung 1 024
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        clock.set(24_000 - 500); planner.tick()                          // gebucht: 25 024
        planner.setConfig(.init(grid: .beat, bpm: 60)); planner.tick()
        planner.noteOff(channel: 0, notes: [60]); planner.noteOn(channel: 0, notes: [62], velocity: 90)
        var t: Int64 = 24_000
        while t < 120_000 && rec.targets.count < 2 { clock.set(t); planner.tick(); t += 240 }
        XCTAssertEqual(rec.targets.first, 25_024)
        XCTAssertEqual(rec.targets.dropFirst().first, 25_024 + 48_000, "nächster Beat bei 60 BPM, nicht 10 ms später")
    }

    /// P2: Panic bei Raster aus, dann A, dann Raster ein — Übernahme bleibt.
    func test_panicThenEnable_keepsAdoption() {
        let rec = BookingLogPublic(), ledger = NoteLedger(output: rec)
        let clock = FakePlanClock(current: 0), up = FakeUptime()
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false, uptime: up.now)
        ledger.panic()
        planner.noteOn(channel: 0, notes: [60], velocity: 90)            // Raster aus: sofort
        planner.setConfig(.init(grid: .beat, bpm: 120))
        clock.set(3_000); planner.tick()
        planner.noteOff(channel: 0, notes: [60]); planner.noteOn(channel: 0, notes: [62], velocity: 90)
        planner.tick()
        XCTAssertEqual(rec.immediateOffs, 0, "A nicht sofort gelöst")
        XCTAssertEqual(rec.scheduledOffs, rec.targets, "Off(A) und On(B) am selben Rasterpunkt")
        XCTAssertEqual(rec.targets.count, 1)
    }

    /// P2: zwei Clocks gleichzeitig — der Schätzer bleibt bei der ersten.
    func test_twoClockSources_doNotMix() {
        let ext = ExternalClockTempo()
        let interval = 60.0 / (100 * 24)
        var t = 10.0
        for _ in 0..<60 {
            ext.receive(0xF8, atHostSeconds: t, source: 1)
            ext.receive(0xF8, atHostSeconds: t + interval / 2, source: 2)
            t += interval
        }
        XCTAssertEqual(ext.bpm(nowSeconds: t), 100)
        ext.receive(0xFC, atHostSeconds: t, source: 1)
        XCTAssertNil(ext.bpm(nowSeconds: t), "Stopp: eigenes Tempo")
    }
}

final class BookingLogPublic: AudioOutput {
    var targets: [Int64] = []
    var immediateOffs = 0
    var scheduledOffs: [Int64] = []
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {}
    func noteOff(channel: Int, note: UInt8) { immediateOffs += 1 }
    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) { scheduledOffs.append(at.sample) }
    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant, strike: UInt32,
                        holdSeconds: Double, replacing: UInt32) { targets.append(at.sample) }
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

private final class LockedTicks: @unchecked Sendable {
    private let lock = NSLock()
    private var v: UInt64 = 0
    var value: UInt64 {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

// MARK: – Codex 48c01db

final class ClockReview2Tests: XCTestCase {

    /// P1: voller Ring — ein verworfenes Ersatz-On wird zum Schnitt (wie ein
    /// Off), ein gewöhnliches On nicht.
    func test_fullRing_droppedReplacement_becomesCut() {
        let q = NoteEventQueue()
        for _ in 0..<NoteEventQueue.capacity { q.push(NoteEvent(kind: .noteOn, note: 60, velocity: 90)) }
        XCTAssertFalse(q.push(NoteEvent(kind: .noteOn, note: 61, velocity: 90)))
        XCTAssertEqual(q.overflowCutCount, 0, "gewöhnliches On: kein Schnitt")
        let e = NoteEvent(kind: .noteOn, note: 60, velocity: 90, strike: 3, replaces: 2)
        XCTAssertFalse(q.push(e))
        XCTAssertEqual(q.overflowCutCount, 1, "Ersatz-On: Schnitt")
    }

    /// P1: nach shutdownTransport startet kein Tick die Clock neu.
    func test_shutdown_isFinal() {
        final class Bridged: PlanClock, @unchecked Sendable {
            var current: Int64 = 0
            let bridge = HostSampleClock(anchorSample: 0, anchorHostSeconds: 1, sampleRate: 48_000)
            func now() -> PlanNow? { PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: bridge) }
        }
        let clock = Bridged(), log = ClockLog2()
        let planner = ScenePlanner(ledger: NoteLedger(output: PlanLogSink()), clock: clock, runsTimer: false)
        planner.setClockOut(log)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()
        planner.shutdownTransport()
        let n = log.bytes.count
        clock.current = 10_000; planner.tick()
        planner.setClockOut(log); planner.tick()
        XCTAssertEqual(log.bytes.last, 0xFC)
        XCTAssertEqual(log.bytes.count, n, "nach Shutdown nichts mehr")
    }

    /// P2: Blockuhr mit 1 024 Samples — 48 Pulse je Sekunde bei 120 BPM.
    func test_blockClock_sendsAllPulses() {
        let pub = AudioClockPublisher(sampleRate: 48_000)
        let clock = InternalPlanClock(publisher: pub, requireFresh: false)
        let log = ClockLog2()
        let planner = ScenePlanner(ledger: NoteLedger(output: PlanLogSink()), clock: clock, runsTimer: false)
        planner.setClockOut(log)
        planner.setConfig(.init(grid: .sixteenth, bpm: 120))
        var t: Int64 = 0
        while t < 48_000 + 2_048 {
            pub.publish(sampleTime: t, hostTime: HostTime.ticks(fromSeconds: 5 + Double(t) / 48_000), frameCount: 1_024)
            planner.tick(); t += 1_024
        }
        let pulses = log.ticks.enumerated().filter { log.bytes[$0.offset] == 0xF8 }.map { HostTime.seconds(fromTicks: $0.element) }
        XCTAssertGreaterThanOrEqual(pulses.count, 48, "keine ausgelassenen Pulse")
        for (a, b) in zip(pulses, pulses.dropFirst()) {
            XCTAssertEqual(b - a, 1.0 / 48, accuracy: 1e-4, "lückenlos im 1/48-s-Abstand")
        }
    }

    /// P2: externer Start — Beat 0 auf dem ersten F8, Tempo der Clock ab
    /// Beat 0 (lokal 120, extern 60: erster Beat genau 1 s danach).
    func test_externalStart_beatZeroWithExternalTempo() {
        final class Bridged: PlanClock, @unchecked Sendable {
            var current: Int64 = 0
            let bridge = HostSampleClock(anchorSample: 0, anchorHostSeconds: 100, sampleRate: 48_000)
            func now() -> PlanNow? { PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: bridge) }
        }
        let clock = Bridged(), rec = BookingLogPublic(), ext = ExternalClockTempo()
        let planner = ScenePlanner(ledger: NoteLedger(output: rec), clock: clock, runsTimer: false,
                                   hostNowSeconds: { 100 + Double(clock.current) / 48_000 })
        planner.setExternalTempo(ext)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()
        ext.receive(0xFA, atHostSeconds: 100.4)
        var pulse = 100.5                                               // Beat 0 = Sample 24 000
        var noted = false
        var s: Int64 = 0
        while s < 80_000 && rec.targets.isEmpty {
            let host = 100 + Double(s) / 48_000
            while pulse <= host { ext.receive(0xF8, atHostSeconds: pulse); pulse += 1.0 / 24 }
            clock.current = s; planner.tick()
            if s >= 30_000 && !noted { planner.noteOn(channel: 0, notes: [60], velocity: 90); noted = true }
            s += 240
        }
        XCTAssertEqual(rec.targets.first ?? -1, 72_000, accuracy: 2, "Beat 1 = 24 000 + 48 000")
    }

    /// P2: FA → FC → F8 veröffentlicht keine Phase; neue Quelle nach Stopp
    /// und Verlust von A liefert ihr Tempo ohne FA/FB.
    func test_stopClearsPendingStart_andNewSourceRuns() {
        let ext = ExternalClockTempo()
        ext.receive(0xFA, atHostSeconds: 1, source: 1)
        ext.receive(0xFC, atHostSeconds: 1.01, source: 1)
        for i in 0..<10 { ext.receive(0xF8, atHostSeconds: 1.02 + Double(i) * 0.025, source: 1) }
        XCTAssertNil(ext.phase(), "Stopp verwirft den Start")
        var t = 10.0
        for _ in 0..<60 { ext.receive(0xF8, atHostSeconds: t, source: 2); t += 60.0 / (90 * 24) }
        XCTAssertEqual(ext.bpm(nowSeconds: t), 90, "B übernommen, läuft")
    }

    /// P2: Echtzeit nach `close` kommt nicht mehr an (Prüfung und Zustellung
    /// im Router-Schnitt).
    func test_realtimeAfterClose_isDropped() {
        let router = MIDIInputRouter(ledger: NoteLedger(output: PlanLogSink()))
        let token = router.currentToken(for: .virtualDestination)
        var delivered = 0
        router.deliverRealtime(.virtualDestination, token: token) { delivered += 1 }
        router.close(.virtualDestination)
        router.deliverRealtime(.virtualDestination, token: token) { delivered += 1 }
        XCTAssertEqual(delivered, 1)
    }
}

private final class ClockLog2: TransportClockOut {
    var bytes: [UInt8] = []
    var ticks: [UInt64] = []
    func transportClock(_ byte: UInt8, atHostTicks: UInt64) { bytes.append(byte); ticks.append(atHostTicks) }
    func transportStop() { bytes.append(0xFC); ticks.append(0) }
}

// MARK: – Codex 05d544e

final class ClockReview3Tests: XCTestCase {

    /// P2: FC nach veröffentlichter, noch nicht übernommener Phase — der
    /// gemeinsame Schnitt liefert keine Phase mehr.
    func test_stopInvalidatesUnadoptedPhase() {
        let ext = ExternalClockTempo()
        ext.receive(0xFA, atHostSeconds: 1)
        var t = 1.01
        while ext.phase() == nil { ext.receive(0xF8, atHostSeconds: t); t += 0.025 }
        XCTAssertNotNil(ext.state(nowSeconds: t).phaseGeneration)
        ext.receive(0xFC, atHostSeconds: t)
        XCTAssertEqual(ext.state(nowSeconds: t), ExternalClockState(), "Stopp: weder Tempo noch Phase")
    }

    /// P2: lückenlos wechselnde Blöcke 128/2 048 — kein Puls fehlt.
    func test_alternatingBlocks_noMissingPulse() {
        let pub = AudioClockPublisher(sampleRate: 48_000)
        let clock = InternalPlanClock(publisher: pub, requireFresh: false)
        let log = ClockLog3()
        let planner = ScenePlanner(ledger: NoteLedger(output: PlanLogSink()), clock: clock, runsTimer: false)
        planner.setClockOut(log)
        planner.setConfig(.init(grid: .sixteenth, bpm: 120))
        var t: Int64 = 0, big = false
        while t < 48_000 {
            let n = big ? 2_048 : 128
            pub.publish(sampleTime: t, hostTime: HostTime.ticks(fromSeconds: 5 + Double(t) / 48_000), frameCount: n)
            planner.tick(); t += Int64(n); big.toggle()
        }
        let pulses = zip(log.bytes, log.ticks).filter { $0.0 == 0xF8 }.map { HostTime.seconds(fromTicks: $0.1) }
        XCTAssertGreaterThanOrEqual(pulses.count, 48)
        for (a, b) in zip(pulses, pulses.dropFirst()) {
            XCTAssertEqual(b - a, 1.0 / 48, accuracy: 1e-4, "kein Puls ausgelassen")
        }
    }
}

private final class ClockLog3: TransportClockOut {
    var bytes: [UInt8] = []
    var ticks: [UInt64] = []
    func transportClock(_ byte: UInt8, atHostTicks: UInt64) { bytes.append(byte); ticks.append(atHostTicks) }
    func transportStop() { bytes.append(0xFC); ticks.append(0) }
}

// MARK: – Codex 46cdc76

final class ClockReview4Tests: XCTestCase {

    private func started(_ ext: ExternalClockTempo, source: UInt64, at t0: Double) -> Double {
        ext.receive(0xFA, atHostSeconds: t0, source: source)
        var t = t0 + 0.01
        while ext.phase() == nil { ext.receive(0xF8, atHostSeconds: t, source: source); t += 0.025 }
        return t
    }

    func test_stopThenContinue_noOldPhase() {
        let ext = ExternalClockTempo()
        var t = started(ext, source: 1, at: 1)
        ext.receive(0xFC, atHostSeconds: t, source: 1)
        ext.receive(0xFB, atHostSeconds: t + 0.01, source: 1)
        for _ in 0..<10 { t += 0.025; ext.receive(0xF8, atHostSeconds: t, source: 1) }
        XCTAssertNotNil(ext.state(nowSeconds: t).bpm)
        XCTAssertNil(ext.state(nowSeconds: t).phaseGeneration, "Continue: keine alte Phase")
    }

    func test_sourceTakeover_noPhaseOfOldSource() {
        let ext = ExternalClockTempo()
        _ = started(ext, source: 1, at: 1)
        var t = 10.0
        for _ in 0..<60 { ext.receive(0xF8, atHostSeconds: t, source: 2); t += 60.0 / (90 * 24) }
        XCTAssertEqual(ext.state(nowSeconds: t).bpm, 90)
        XCTAssertNil(ext.state(nowSeconds: t).phaseGeneration, "Phase von A gilt nicht für B")
        _ = started(ext, source: 2, at: t)
        XCTAssertEqual(ext.state(nowSeconds: t + 1).phaseGeneration, 2, "Generation läuft weiter")
    }

    func test_gapOnSameSource_dropsPhase() {
        let ext = ExternalClockTempo()
        var t = started(ext, source: 1, at: 1)
        t += 5                                                      // Verlust
        for _ in 0..<10 { ext.receive(0xF8, atHostSeconds: t, source: 1); t += 0.025 }
        XCTAssertNil(ext.state(nowSeconds: t).phaseGeneration)
    }

    /// Codex 6f2d54a: Lücke vor der Veröffentlichung — der vorgemerkte
    /// Beat 0 verfällt; ein späteres FA wird weiter erfasst.
    func test_gapBeforePublication_dropsPendingBeatZero() {
        let ext = ExternalClockTempo()
        ext.receive(0xFA, atHostSeconds: 0.9, source: 1)
        ext.receive(0xF8, atHostSeconds: 1, source: 1)
        var t = 6.0
        for _ in 0..<10 { ext.receive(0xF8, atHostSeconds: t, source: 1); t += 0.025 }
        XCTAssertNil(ext.state(nowSeconds: t).phaseGeneration, "Sekunde 1 ist nicht Beat 0")
        ext.receive(0xFA, atHostSeconds: t, source: 1)
        let zero = t + 0.01
        t = zero
        for _ in 0..<10 { ext.receive(0xF8, atHostSeconds: t, source: 1); t += 0.025 }
        XCTAssertEqual(ext.state(nowSeconds: t).phaseHostSeconds, zero, "frisches FA gilt")
    }

    /// Laufende Clock nach Tick-Pause: verspätete Pulse werden nachgereicht
    /// (keiner fehlt), mit eigenem Zielstempel; der Sender kann sie gebündelt
    /// ausgeben (dokumentiert).
    func test_runningClock_tickPause_latePulsesKept() {
        final class Bridged: PlanClock, @unchecked Sendable {
            var current: Int64 = 0
            let bridge = HostSampleClock(anchorSample: 0, anchorHostSeconds: 1, sampleRate: 48_000)
            func now() -> PlanNow? { PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: bridge) }
        }
        let clock = Bridged(), log = ClockLog4()
        let planner = ScenePlanner(ledger: NoteLedger(output: PlanLogSink()), clock: clock, runsTimer: false)
        planner.setClockOut(log)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        var s: Int64 = 0
        while s < 20_000 { clock.current = s; planner.tick(); s += 240 }
        clock.current = s + 1_500; planner.tick()                    // ~31 ms Pause
        clock.current = s + 3_000; planner.tick()
        let pulses = zip(log.bytes, log.ticks).filter { $0.0 == 0xF8 }.map { HostTime.seconds(fromTicks: $0.1) }
        for (a, b) in zip(pulses, pulses.dropFirst()) {
            XCTAssertEqual(b - a, 1.0 / 48, accuracy: 1e-4, "kein Puls fehlt")
        }
    }
}

private final class ClockLog4: TransportClockOut {
    var bytes: [UInt8] = []
    var ticks: [UInt64] = []
    func transportClock(_ byte: UInt8, atHostTicks: UInt64) { bytes.append(byte); ticks.append(atHostTicks) }
    func transportStop() { bytes.append(0xFC); ticks.append(0) }
}
