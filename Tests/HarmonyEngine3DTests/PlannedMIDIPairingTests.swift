import XCTest
@testable import HarmonyEngine3D
import HarmonyMIDI

// MARK: – Tests: On/Off-Paarung über den echten MIDI-Weg (Codex-Review 2c, Befund 3)
//
// Notenbuch → MIDIManager → ScheduledMIDISender → Empfänger, der je On eine
// eigene Stimme vergibt und je Off genau eine beendet (MIDI 1.0, A-4). Uhr:
// Sample s ↔ Hostzeit s · 1 000 Ticks, gestellt.

private final class VoiceSink: MIDIByteSink, @unchecked Sendable {
    var voices: [UInt16: Int] = [:]
    var maxPerKey = 0
    var log: [[UInt8]] = []
    func send(_ b: [UInt8]) {
        log.append(b)
        guard b.count == 3 else { return }
        let k = UInt16(b[0] & 0x0F) << 8 | UInt16(b[1])
        if b[0] & 0xF0 == 0x90 && b[2] > 0 {
            voices[k, default: 0] += 1; maxPerKey = max(maxPerKey, voices[k]!)
        } else if b[0] & 0xF0 == 0x80 || b[0] & 0xF0 == 0x90 {
            if let v = voices[k], v > 0 { voices[k] = v - 1 }
        }
    }
    var open: Int { voices.values.reduce(0, +) }
}

/// Gestellte Uhr; der Sender-Wecker liest sie auf seiner Queue (Lock).
private final class Clock: PlanClock, @unchecked Sendable {
    private let lock = NSLock()
    private var _sample: Int64 = 0
    var sample: Int64 {
        get { lock.lock(); defer { lock.unlock() }; return _sample }
        set { lock.lock(); _sample = newValue; lock.unlock() }
    }
    func now() -> PlanNow? {
        let s = sample
        return PlanNow(current: s, earliest: s + 1_024, epoch: 1, sampleRate: 48_000, bridge: nil)
    }
    var ticks: UInt64 { UInt64(sample) * 1_000 }
}

final class PlannedMIDIPairingTests: XCTestCase {

    private let foreign = NoteOwner(.midiExternalSource), scene = NoteOwner(.scene)
    private func at(_ s: Int64) -> PlanInstant { PlanInstant(sample: s, epoch: 1, hostTicks: UInt64(s) * 1_000) }

    private func rig() -> (VoiceSink, MIDIManager, NoteLedger, Clock) {
        let sink = VoiceSink(), clock = Clock()
        let midi = MIDIManager(sink: sink, now: { clock.ticks })
        let ledger = NoteLedger(output: midi)
        ledger.setPlanClock(clock)
        return (sink, midi, ledger, clock)
    }

    private func run(_ midi: MIDIManager, _ clock: Clock, to s: Int64) {
        clock.sample = s
        midi.scheduler.sendDueForTest()
    }

    /// Fremd hält 60 → Szene bucht 60 → Fremd schlägt 60 neu an → alle lassen los.
    func test_foreignHolds_sceneBooks_foreignRestrikes_allPaired() {
        let (sink, midi, ledger, clock) = rig()
        ledger.noteOn(foreign, channel: 0, note: 60, velocity: 70)
        ledger.change(scene, channel: 0, releasing: [], starting: [(60, 90)], at: at(10_000), holdSeconds: 0.1)
        ledger.noteOn(foreign, channel: 0, note: 60, velocity: 71)
        run(midi, clock, to: 5_000)
        XCTAssertEqual(sink.open, 1, "vor dem Ziel klingt nur der erste Fremdanschlag")
        run(midi, clock, to: 20_000)
        ledger.noteOff(foreign, channel: 0, note: 60)
        ledger.noteOff(scene, channel: 0, note: 60)
        run(midi, clock, to: 200_000)
        XCTAssertEqual(sink.maxPerKey, 1, "nie zwei offene Stimmen")
        XCTAssertEqual(sink.open, 0, "keine Stimme bleibt offen")
    }

    /// Fremd schlägt während der Mindestdauer eines Szenen-Ons an.
    func test_foreignStrikesDuringHold_allPaired() {
        let (sink, midi, ledger, clock) = rig()
        ledger.change(scene, channel: 0, releasing: [], starting: [(60, 90)], at: at(10_000), holdSeconds: 0.1)
        run(midi, clock, to: 11_000)
        ledger.noteOff(scene, channel: 0, note: 60)              // Off verschoben (Mindestdauer)
        ledger.noteOn(foreign, channel: 0, note: 60, velocity: 70)
        run(midi, clock, to: 12_000)
        XCTAssertEqual(sink.open, 1)
        run(midi, clock, to: 200_000)                            // altes Off fällig → veraltet
        XCTAssertEqual(sink.open, 1, "Fremdnote klingt weiter, solange sie hält")
        ledger.noteOff(foreign, channel: 0, note: 60)
        run(midi, clock, to: 300_000)
        XCTAssertEqual(sink.maxPerKey, 1)
        XCTAssertEqual(sink.open, 0)
    }

    /// Gebuchter Durchflug, danach übernimmt Fremd die Taste und hält.
    func test_flythroughThenForeignTakesOver_foreignKeepsSounding() {
        let (sink, midi, ledger, clock) = rig()
        ledger.change(scene, channel: 0, releasing: [], starting: [(60, 90)], releasingAfter: [60],
                      at: at(10_000), holdSeconds: 0.1)
        ledger.noteOn(foreign, channel: 0, note: 60, velocity: 70)   // vor dem Ziel
        run(midi, clock, to: 10_000)
        run(midi, clock, to: 200_000)                                // nach der Mindestdauer
        XCTAssertEqual(sink.open, 1, "Fremdnote klingt, solange das Buch sie als gehalten führt")
        XCTAssertEqual(ledger.owners(holding: NoteKey(channel: 0, note: 60)), [foreign])
        ledger.noteOff(foreign, channel: 0, note: 60)
        run(midi, clock, to: 300_000)
        XCTAssertEqual(sink.maxPerKey, 1)
        XCTAssertEqual(sink.open, 0)
    }

    /// Codex Befund 4 (MIDI): Uhr weg, dann Freigabe — das Off kommt nach dem On.
    func test_clockLostThenRelease_offAfterOn() {
        let (sink, midi, ledger, clock) = rig()
        ledger.change(scene, channel: 0, releasing: [], starting: [(60, 90)], at: at(10_000), holdSeconds: 0)
        ledger.setPlanClock(nil)
        ledger.noteOff(scene, channel: 0, note: 60)
        run(midi, clock, to: 200_000)
        XCTAssertEqual(sink.open, 0, "kein hängendes On")
        XCTAssertEqual(sink.maxPerKey, 1)
    }

    /// Nachprüfung P1: Planungszeit meldet das Ziel schon erreicht, der
    /// Sender hat das On aber noch nicht gesendet — das Off darf nicht vor
    /// dem On ankommen (und verworfen werden).
    func test_offAtTheBoundary_beforeSenderRan_staysBehindTheOn() {
        let (sink, midi, ledger, clock) = rig()
        ledger.change(scene, channel: 0, releasing: [], starting: [(60, 90)], at: at(10_000), holdSeconds: 0)
        clock.sample = 10_000                                        // Planung: begonnen
        ledger.noteOff(scene, channel: 0, note: 60)                  // Sender lief noch nicht
        run(midi, clock, to: 10_001)
        XCTAssertEqual(sink.log, [[0x90, 60, 90], [0x80, 60, 0]])
        XCTAssertEqual(sink.open, 0)
    }

    /// Codex 6e8fe6c P2: Off mehr als 1 s nach dem Ziel, das On wartet im
    /// Sender noch (Rückstand) — das Off reiht sich dahinter ein.
    func test_lateOff_withOnStillQueued_goesBehindIt() {
        let (sink, midi, ledger, clock) = rig()
        ledger.change(scene, channel: 0, releasing: [], starting: [(60, 90)], at: at(10_000), holdSeconds: 0)
        clock.sample = 10_000 + 49_200                                // > 1 s danach, Sender lief nie
        ledger.noteOff(scene, channel: 0, note: 60)
        run(midi, clock, to: 60_000)
        XCTAssertEqual(sink.log, [[0x90, 60, 90], [0x80, 60, 0]])
        XCTAssertEqual(sink.open, 0)
    }
}
