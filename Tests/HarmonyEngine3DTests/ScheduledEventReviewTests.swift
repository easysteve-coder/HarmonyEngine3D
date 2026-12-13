import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – Codex-Review R8-2a/2b: Befunde 1–3 als Tests
//
// Eigener kleiner Offline-Graph (Synth → Hauptmixer), damit zwischen zwei
// Blöcken Ereignisse eingeschoben und Epochen angefordert werden können.

private final class Rig {
    let sr = 48_000.0
    let engine = AVAudioEngine()
    let synth: SynthNode
    let clock: AudioClockPublisher
    let buffer: AVAudioPCMBuffer
    var out: [Float] = []

    init(scheduleCapacity: Int = EventSchedule.defaultCapacity) throws {
        synth = SynthNode(scheduleCapacity: scheduleCapacity)
        let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        clock = AudioClockPublisher(sampleRate: sr)
        synth.prepare(sampleRate: sr, clock: clock, publishesClock: true)
        engine.attach(synth.sourceNode)
        engine.connect(synth.sourceNode, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        try engine.start()
        buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    }

    deinit { engine.stop() }

    /// Rendert bis Frame `end` in 512er-Blöcken.
    func render(to end: Int) throws {
        while out.count < end {
            let n = min(512, end - out.count)
            XCTAssertEqual(try engine.renderOffline(AVAudioFrameCount(n), to: buffer), .success)
            out += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        }
    }

    func peak(_ r: Range<Int>) -> Float { out[r].map(abs).max() ?? 0 }
    var epoch: Int64 { clock.writerEpoch }
}

final class ScheduledEventReviewTests: XCTestCase {

    // MARK: Befund 1 — Epoche erreicht den Renderplaner

    func test_newEpoch_dropsPendingStart_ofTheOldTimeBase() throws {
        let rig = try Rig()
        rig.synth.noteOn(note: 60, velocity: 100, due: 2_000, epoch: 1, strike: 1)
        try rig.render(to: 512)
        XCTAssertEqual(rig.synth.schedule.count, 1, "liegt in der Warteliste")
        rig.clock.requestNewEpoch()
        try rig.render(to: 8_000)
        XCTAssertEqual(rig.epoch, 2)
        XCTAssertEqual(rig.synth.schedule.staleStarts, 1)
        XCTAssertEqual(rig.peak(0..<8_000), 0, "der alte Termin spielt nicht")
    }

    func test_staleScheduledStartFromTheRing_isDropped() throws {
        let rig = try Rig()
        try rig.render(to: 512)
        rig.clock.requestNewEpoch()
        try rig.render(to: 1_024)                                 // Epoche 2
        rig.synth.noteOn(note: 60, velocity: 100, due: 2_000, epoch: 1, strike: 1)
        try rig.render(to: 6_000)
        XCTAssertEqual(rig.synth.schedule.staleStarts, 1)
        XCTAssertEqual(rig.peak(0..<6_000), 0)
    }

    func test_newEpoch_appliesPendingOff_soTheSoundingNoteEnds() throws {
        func run(reset: Bool) throws -> Float {
            let rig = try Rig()
            rig.synth.noteOn(note: 60, velocity: 100, due: 100, epoch: 1, strike: 7)
            rig.synth.noteOff(note: 60, due: 200_000, epoch: 1, strike: 7)
            try rig.render(to: 4_096)
            if reset { rig.clock.requestNewEpoch() }
            try rig.render(to: 96_000)
            return rig.peak(80_000..<96_000)
        }
        XCTAssertGreaterThan(try run(reset: false), 1e-3, "ohne Neubeginn klingt sie noch")
        XCTAssertLessThan(try run(reset: true), 1e-6, "mit Neubeginn gelöst (Off sofort)")
    }

    // MARK: Befund 2 — Off vor Neuanschlag auch an der Blockgrenze

    func test_offAlreadyScheduled_staysBeforeNewStrikeArrivingForTheSameBoundary() throws {
        // Ungebundene Anschläge (ID 0): die Reihenfolge selbst muss stimmen,
        // nicht erst die ID-Prüfung (die ein spätes fremdes Off ohnehin verwirft).
        let rig = try Rig()
        rig.synth.noteOn(note: 60, velocity: 100, due: 100, epoch: 1, strike: 0)
        rig.synth.noteOff(note: 60, due: 1_024, epoch: 1, strike: 0)     // liegt in der Liste
        try rig.render(to: 1_024)                                        // Blockgrenze genau 1 024
        rig.synth.noteOn(note: 60, velocity: 100, due: 1_024, epoch: 1, strike: 0)
        try rig.render(to: 40_000)
        // Nach Ablauf der Freigabe (300 ms = 14 400 Samples) klingt nur ein gehaltener Ton.
        XCTAssertGreaterThan(rig.peak(30_000..<40_000), 1e-3,
                             "Neuanschlag klingt: altes Off vor neuem On, nicht umgekehrt")
    }

    // MARK: Befund 3 — Off eines stornierten Anschlags löst keinen jüngeren

    func test_offOfCancelledStrike_doesNotReleaseYoungerStrike() throws {
        let rig = try Rig()
        rig.synth.noteOn(note: 60, velocity: 100, due: 2_000, epoch: 1, strike: 1)
        rig.synth.noteOff(note: 60, due: 3_000, epoch: 1, strike: 1)
        try rig.render(to: 512)
        rig.synth.noteOff(note: 60, strike: 1)                           // sofort: storniert A
        rig.synth.noteOn(note: 60, velocity: 100, due: 2_500, epoch: 1, strike: 2)
        try rig.render(to: 40_000)
        XCTAssertEqual(rig.synth.schedule.cancelledStarts, 1)
        // Sofortiges Off(A) (A klang nie) und Off(A) bei 3 000: beide ignoriert.
        XCTAssertEqual(rig.synth.strikeTable.staleOffs, 2, "Off(A) trifft B nicht")
        XCTAssertGreaterThan(rig.peak(30_000..<40_000), 1e-3, "B klingt weiter")
    }

    func test_offOfRejectedStrike_doesNotReleaseYoungerStrike() throws {
        let synth = SynthNode(scheduleCapacity: 2)   // eigener Aufbau mit kleiner Liste
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        synth.prepare(sampleRate: 48_000)
        engine.attach(synth.sourceNode)
        engine.connect(synth.sourceNode, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        try engine.start(); defer { engine.stop() }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        var out: [Float] = []
        func render(to end: Int) throws {
            while out.count < end {
                _ = try engine.renderOffline(512, to: buffer)
                out += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512)
            }
        }
        synth.noteOn(note: 50, velocity: 100, due: 900_000, epoch: 1, strike: 10)   // füllt
        synth.noteOn(note: 51, velocity: 100, due: 900_000, epoch: 1, strike: 11)   // füllt
        synth.noteOn(note: 60, velocity: 100, due: 1_000, epoch: 1, strike: 1)      // voll → abgelehnt
        try render(to: 512)
        synth.noteOn(note: 60, velocity: 100)                                       // B: sofort
        try render(to: 1_024)
        synth.noteOff(note: 60, due: 5_000, epoch: 1, strike: 1)                    // Off(A): voll → sofort, aber fremd
        try render(to: 30_000)
        XCTAssertEqual(synth.schedule.rejectedStarts, 1)
        XCTAssertEqual(synth.schedule.forcedOffs, 1)
        XCTAssertEqual(synth.strikeTable.staleOffs, 1, "Off(A) löst B nicht")
        XCTAssertGreaterThan(out[20_000..<30_000].map(abs).max() ?? 0, 1e-3, "B klingt")
    }

    // MARK: Codex-Nachprüfung

    /// Ein Synth, dessen eigener Zähler weniger Brüche gesehen hat, prüft
    /// gegen die Epoche des Zeitgebers — nicht gegen den eigenen Zähler.
    func test_followerChecksAgainstPublishedEpoch_notItsOwnCount() throws {
        let sr = 48_000.0
        let clock = AudioClockPublisher(sampleRate: sr)
        // Zeitgeber hat Brüche gezählt, bevor der Synth überhaupt lief.
        clock.publish(sampleTime: 50_000, hostTime: nil, frameCount: 512)
        clock.publish(sampleTime: 90_000, hostTime: nil, frameCount: 512)
        let synth = SynthNode()
        synth.prepare(sampleRate: sr, clock: clock)          // Folger, schreibt nicht
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        engine.attach(synth.sourceNode)
        engine.connect(synth.sourceNode, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        try engine.start(); defer { engine.stop() }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        var out: [Float] = []
        var t: Int64 = 0
        func block() throws {
            clock.publish(sampleTime: t, hostTime: nil, frameCount: 512)   // Zeitgeber zuerst, gleiche Blöcke
            _ = try engine.renderOffline(512, to: buffer)
            out += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512)
            t += 512
        }
        try block()
        let e = try XCTUnwrap(clock.snapshot()?.epoch)
        XCTAssertEqual(e, 3, "Zeitgeber: drei Zeitbasen")
        synth.noteOn(note: 60, velocity: 100, due: 1_000, epoch: e, strike: 1)
        while out.count < 8_000 { try block() }
        XCTAssertEqual(synth.schedule.staleStarts, 0)
        XCTAssertGreaterThan(out[2_000..<8_000].map(abs).max() ?? 0, 1e-3, "spielt in der Epoche des Zeitgebers")
    }

    /// Codex-Nachprüfung 2 (b84d770): Folger läuft nach einem Reset bzw.
    /// eigenen Zeitsprung VOR dem Zeitgeber — ein altes On aus dem Ring darf
    /// nicht mehr gespielt werden.
    func test_followerBeforeTimegiver_afterReset_orJump_dropsOldStart() throws {
        for jump in [false, true] {
            let sr = 48_000.0
            let clock = AudioClockPublisher(sampleRate: sr)
            let synth = SynthNode()
            synth.prepare(sampleRate: sr, clock: clock)               // Folger
            let engine = AVAudioEngine()
            let format = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
            engine.attach(synth.sourceNode)
            engine.connect(synth.sourceNode, to: engine.mainMixerNode, format: format)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            try engine.start(); defer { engine.stop() }
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
            var out: [Float] = []
            func block(publishFirst: Bool, at t: Int64) throws {
                if publishFirst { clock.publish(sampleTime: t, hostTime: nil, frameCount: 512) }   // Zeitgeber zuerst
                _ = try engine.renderOffline(512, to: buffer)
                out += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512)
            }
            try block(publishFirst: true, at: 0)                      // Epoche 1
            XCTAssertEqual(clock.snapshot()?.epoch, 1)
            var next: Int64 = 512
            if jump {
                // Offline setzt erst `reset()` die Zeit zurück; der erste Block
                // danach hat keine gültige Sampelzeit (ungültiger Weg). Der
                // Sprung auf eine schon veröffentlichte Zeit: `followerEpoch`-Test.
                engine.stop(); engine.reset(); try engine.start()
                next = 0
            } else {
                clock.requestNewEpoch()
            }
            synth.noteOn(note: 60, velocity: 100, due: next + 100, epoch: 1, strike: 1)   // alter Plan
            try block(publishFirst: false, at: next)                  // Folger vor dem Zeitgeber
            clock.publish(sampleTime: next, hostTime: nil, frameCount: 512)              // Zeitgeber danach
            for k in 1..<16 { try block(publishFirst: true, at: next + Int64(k) * 512) }
            XCTAssertEqual(synth.schedule.staleStarts, 1, "jump=\(jump)")
            XCTAssertEqual(out.map(abs).max() ?? 0, 0, "alter Start spielt nicht (jump=\(jump))")
        }
    }

    /// Volle Liste: ein altes Off storniert nur Starts seines Anschlags.
    func test_forcedOldOff_keepsYoungerPendingStrike() throws {
        let synth = SynthNode(scheduleCapacity: 2)
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        synth.prepare(sampleRate: 48_000)
        engine.attach(synth.sourceNode)
        engine.connect(synth.sourceNode, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        try engine.start(); defer { engine.stop() }
        synth.noteOn(note: 60, velocity: 100, due: 3_000, epoch: 1, strike: 2)      // jüngerer Anschlag wartet
        synth.noteOn(note: 50, velocity: 100, due: 900_000, epoch: 1, strike: 9)    // füllt
        synth.noteOff(note: 60, due: 5_000, epoch: 1, strike: 1)                    // altes Off: voll → sofort
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        var out: [Float] = []
        while out.count < 30_000 {
            _ = try engine.renderOffline(512, to: buffer)
            out += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: 512)
        }
        XCTAssertEqual(synth.schedule.forcedOffs, 1)
        XCTAssertEqual(synth.schedule.cancelledStarts, 0, "Start von Anschlag 2 bleibt")
        XCTAssertGreaterThan(out[20_000..<30_000].map(abs).max() ?? 0, 1e-3, "Anschlag 2 klingt")
    }

    /// R8-2c: ein Tasten-Off (ID 0, z. B. Neuanschlag einer Fremdquelle)
    /// schließt, was klingt, und lässt einen geplanten Anschlag stehen.
    func test_keyOff_doesNotCancelScheduledStart() throws {
        let rig = try Rig()
        rig.synth.noteOn(note: 60, velocity: 100, due: 4_000, epoch: 1, strike: 7)
        try rig.render(to: 512)
        rig.synth.noteOff(note: 60, strike: 0)
        try rig.render(to: 8_000)
        XCTAssertEqual(rig.synth.schedule.cancelledStarts, 0)
        XCTAssertGreaterThan(rig.peak(5_000..<8_000), 1e-3, "geplanter Anschlag klingt")
    }

    /// Zeitbruch mit verworfenem Ersatz-On: die Taste wird gelöst (der
    /// ersetzte Ton verstummt) — nie eine hängende Note, egal in welcher
    /// Reihenfolge die echte Freigabe kommt (Codex-Gegenproben 6e8fe6c).
    func test_droppedReplacement_releasesTheKey_noHangingNote() throws {
        // a) Freigabe nach dem Bruch, b) Freigabe vor dem Bruch (alte Epoche),
        // c) Kette #2 → #3 verworfen, Freigabe mit #3.
        for variant in ["after", "before", "chain"] {
            let rig = try Rig()
            rig.synth.noteOn(note: 60, velocity: 100, strike: 1)                 // F klingt
            try rig.render(to: 1_024)
            rig.synth.noteOn(note: 60, velocity: 100, due: 3_000, epoch: 99, strike: 2, replaces: 1)
            if variant == "chain" {
                rig.synth.noteOn(note: 60, velocity: 100, due: 3_000, epoch: 99, strike: 3, replaces: 2)
            }
            if variant == "before" { rig.synth.noteOff(note: 60, due: 3_000, epoch: 99, strike: 2) }
            try rig.render(to: 4_096)
            if variant == "after" { rig.synth.noteOff(note: 60, strike: 2) }
            if variant == "chain" { rig.synth.noteOff(note: 60, strike: 3) }
            try rig.render(to: 40_000)
            XCTAssertLessThan(rig.peak(30_000..<40_000), 1e-5, "\(variant): keine hängende Note")
            XCTAssertGreaterThanOrEqual(rig.synth.strikeTable.droppedReplacements, 1, variant)
        }
    }

    /// Codex 7c7c7f8 P1: volle Warteliste — #2 ersetzt #1 (letzter Platz),
    /// #3 ersetzt #2 und wird abgewiesen. Der wartende Vorgänger #2 verfällt
    /// mit, die Taste wird gelöst; nichts hängt nach Off(#3).
    func test_rejectedReplacementChain_dropsPendingPredecessors() throws {
        let rig = try Rig(scheduleCapacity: 1)
        rig.synth.noteOn(note: 60, velocity: 100, strike: 1)                   // #1 klingt
        try rig.render(to: 1_024)
        rig.synth.noteOn(note: 60, velocity: 100, due: 8_000, epoch: 1, strike: 2, replaces: 1)
        rig.synth.noteOn(note: 60, velocity: 100, due: 8_000, epoch: 1, strike: 3, replaces: 2)
        try rig.render(to: 2_048)
        rig.synth.noteOff(note: 60, strike: 3)                                 // letzte Freigabe (Buch)
        try rig.render(to: 50_000)
        XCTAssertEqual(rig.synth.schedule.count, 0, "#2 wartet nicht mehr")
        XCTAssertLessThan(rig.peak(40_000..<50_000), 1e-5, "nichts hängt")
    }

    // MARK: 2c — Mindestdauer am ausgeführten On

    /// Kurzer Anschlag (Off 500 Samples nach dem On) mit Haltedauer 6 000:
    /// klingt bis Start + 6 000 voll, das Off wird verschoben — geplant und sofort.
    func test_minimumHold_defersEarlyOffOfTheSameStrike() throws {
        func run(hold: UInt32, immediateOff: Bool) throws -> (sustain: Float, held: Int) {
            let rig = try Rig()
            rig.synth.noteOn(note: 60, velocity: 100, due: 1_000, epoch: 1, strike: 1, hold: hold)
            if !immediateOff { rig.synth.noteOff(note: 60, due: 1_500, epoch: 1, strike: 1) }
            try rig.render(to: 1_536)
            if immediateOff {
                // Sofortiges Off mit Anschlag-ID (wie die Szene beim Verlassen).
                rig.synth.pushForTest(NoteEvent(kind: .noteOff, note: 60, velocity: 0, strike: 1))
            }
            try rig.render(to: 7_200)
            return (rig.peak(6_400..<6_900), rig.synth.strikeTable.heldOffs)
        }
        for immediate in [false, true] {
            let held = try run(hold: 6_000, immediateOff: immediate)
            let free = try run(hold: 0, immediateOff: immediate)
            XCTAssertEqual(held.held, 1, "Off verschoben (sofort=\(immediate))")
            XCTAssertEqual(free.held, 0)
            XCTAssertGreaterThan(held.sustain, free.sustain * 1.2,
                                 "mit Haltedauer noch voll, ohne schon in der Freigabe (sofort=\(immediate))")
        }
    }

    // MARK: Arbeitslimit — nie früher als geplant

    func test_subBlockLimit_neverPullsAnEventForward() throws {
        let rig = try Rig()
        // 64 wirkungslose Offs (fremde ID) belegen alle Teilungen im Block 1 024…1 536.
        for i in 0..<SynthNode.maxSubBlocksPerCallback {
            rig.synth.noteOff(note: 70, due: Int64(1_025 + i), epoch: 1, strike: 999)
        }
        rig.synth.noteOn(note: 60, velocity: 100, due: 1_400, epoch: 1, strike: 1)
        try rig.render(to: 6_000)
        XCTAssertEqual(rig.peak(0..<1_400), 0, "kein Ton vor seinem Ziel")
        XCTAssertGreaterThan(rig.peak(1_408..<1_536), 0, "ab dem nächsten 64er-Schritt (1 408), nicht erst im nächsten Block")
        XCTAssertGreaterThanOrEqual(rig.synth.schedule.lateEvents, 1)
    }
}

// MARK: – Epochenregeln (reiner Zähler)

final class RenderEpochTrackerTests: XCTestCase {

    func test_rules() {
        var t = RenderEpochTracker()
        let sr = 48_000.0
        let h = { (s: Double) in HostTime.ticks(fromSeconds: 1_000 + s) }
        XCTAssertTrue(t.observe(sampleTime: 0, hostTime: h(0), frameCount: 480, sampleRate: sr, resets: 0))
        XCTAssertFalse(t.observe(sampleTime: 480, hostTime: h(0.010), frameCount: 480, sampleRate: sr, resets: 0))
        XCTAssertTrue(t.observe(sampleTime: 9_999, hostTime: h(0.020), frameCount: 480, sampleRate: sr, resets: 0), "Sampelsprung")
        XCTAssertEqual(t.epoch, 2)
        // Sampelzeit fortlaufend, Hostzeit rückwärts → Bruch der Brücke.
        XCTAssertTrue(t.observe(sampleTime: 10_479, hostTime: h(0.005), frameCount: 480, sampleRate: sr, resets: 0))
        // Hostzeit springt 100 ms bei 10 ms Block → Bruch.
        XCTAssertTrue(t.observe(sampleTime: 10_959, hostTime: h(0.105), frameCount: 480, sampleRate: sr, resets: 0))
        XCTAssertFalse(t.observe(sampleTime: 11_439, hostTime: h(0.115), frameCount: 480, sampleRate: sr, resets: 0))
        XCTAssertFalse(t.observe(sampleTime: nil, hostTime: nil, frameCount: 480, sampleRate: sr, resets: 0))
        XCTAssertFalse(t.isValid)
        XCTAssertTrue(t.observe(sampleTime: 11_919, hostTime: h(0.135), frameCount: 480, sampleRate: sr, resets: 0), "nach Lücke")
        XCTAssertTrue(t.observe(sampleTime: 12_399, hostTime: h(0.145), frameCount: 480, sampleRate: sr, resets: 1), "Anforderung")
        XCTAssertEqual(t.epoch, 6)
    }

    func test_newEpochRequest_invalidatesAnchorImmediately() throws {
        let c = AudioClockPublisher(sampleRate: 48_000)
        let now = HostTime.now()
        c.publish(sampleTime: 0, hostTime: now, frameCount: 512)
        XCTAssertNotNil(c.current(nowHostTime: now))
        c.requestNewEpoch()
        XCTAssertNil(c.current(nowHostTime: now), "alter Anker gilt ab der Anforderung nicht mehr")
        c.publish(sampleTime: 512, hostTime: now + HostTime.ticks(fromSeconds: 512.0 / 48_000), frameCount: 512)
        XCTAssertEqual(c.snapshot()?.epoch, 2)
    }

    func test_hostTimeReturningAfterLoss_startsNewEpoch() {
        var t = RenderEpochTracker()
        let h = { (s: Double) in HostTime.ticks(fromSeconds: 1_000 + s) }
        _ = t.observe(sampleTime: 0, hostTime: h(0), frameCount: 480, sampleRate: 48_000, resets: 0)
        XCTAssertFalse(t.observe(sampleTime: 480, hostTime: nil, frameCount: 480, sampleRate: 48_000, resets: 0))
        // Zurück — sogar rückläufig; ohne Regel bliebe die Epoche gleich.
        XCTAssertTrue(t.observe(sampleTime: 960, hostTime: h(-0.5), frameCount: 480, sampleRate: 48_000, resets: 0))
        XCTAssertEqual(t.epoch, 2)
    }

    /// Sprung des Folgers auf eine Sampelzeit, die zufällig der letzten
    /// Veröffentlichung gleicht: ohne neue Veröffentlichung gilt sie nicht
    /// als „dieser Block“ — Epoche unbekannt.
    func test_followerEpoch_requiresNewPublication_notJustEqualTime() {
        let c = AudioClockPublisher(sampleRate: 48_000)
        var st = FollowerEpochState()
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        XCTAssertEqual(c.followerEpoch(sampleTime: 0, localBreak: true, state: &st), 1, "erster Block, frisch veröffentlicht")
        XCTAssertEqual(c.followerEpoch(sampleTime: 512, localBreak: false, state: &st), 1, "Zeitgeber noch nicht dran, kein Bruch")
        // Neustart: Folger wieder bei 0, Zeitgeber hat noch nichts Neues veröffentlicht.
        XCTAssertEqual(c.followerEpoch(sampleTime: 0, localBreak: true, state: &st), AudioClockPublisher.unknownEpoch)
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)          // Zeitgeber: Sprung → Epoche 2
        XCTAssertEqual(c.followerEpoch(sampleTime: 0, localBreak: false, state: &st), 2)
    }

    /// Codex-Nachprüfung 7e87c1e: Folger bei 512 vor CH0, CH0 veröffentlicht
    /// 512, Folger springt zurück auf 512 — der alte Anker (Epoche 1, gleiche
    /// Sampelzeit, neue Folgenummer) darf nicht gelten.
    func test_followerEpoch_backJumpToPublishedPosition_staysUnknown() {
        let c = AudioClockPublisher(sampleRate: 48_000)
        var st = FollowerEpochState()
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        XCTAssertEqual(c.followerEpoch(sampleTime: 0, localBreak: true, state: &st), 1)
        XCTAssertEqual(c.followerEpoch(sampleTime: 512, localBreak: false, state: &st), 1)   // vor CH0
        c.publish(sampleTime: 512, hostTime: nil, frameCount: 512)        // CH0 danach
        XCTAssertEqual(c.followerEpoch(sampleTime: 512, localBreak: true, state: &st),
                       AudioClockPublisher.unknownEpoch, "Rücksprung auf 512: alter Anker gilt nicht")
        c.publish(sampleTime: 512, hostTime: nil, frameCount: 512)        // CH0 sieht den Sprung → 2
        XCTAssertEqual(c.followerEpoch(sampleTime: 512, localBreak: false, state: &st), 2)
    }

    func test_futureAnchor_isRejectedBeyondLead() throws {
        let c = AudioClockPublisher(sampleRate: 48_000)
        let now = HostTime.now()
        c.publish(sampleTime: 0, hostTime: now + HostTime.ticks(fromSeconds: 0.005), frameCount: 512)
        XCTAssertNotNil(c.current(nowHostTime: now), "wenige ms voraus: gültig")
        c.publish(sampleTime: 512, hostTime: now + HostTime.ticks(fromSeconds: 5), frameCount: 512)
        XCTAssertNil(c.current(nowHostTime: now), "Sekunden voraus: kein Anker")
    }
}

// MARK: – Raum-Send nach Rücksprung der Zeit

final class SpaceSendBusRestartTests: XCTestCase {

    func test_readerFollowsBackwardJump_toTheNewTimeBase() {
        let bus = SpaceSendBus(laneCount: 1, capacity: 64)
        let lane = bus.lane(0)
        let one = [Float](repeating: 1, count: 64)
        var dst = [Float](repeating: 0, count: 64)
        func write(_ t: Int64) {
            lane.beginBlock(sampleTime: t, frameCount: 64)
            one.withUnsafeBufferPointer { lane.accumulate(left: $0.baseAddress!, right: $0.baseAddress!, gainStart: 1, gainEnd: 1, frameCount: 64) }
            lane.commit()
        }
        func read(_ t: Int64) -> Float {
            dst.withUnsafeMutableBufferPointer { bus.drain(into: $0.baseAddress!, frameCount: 64, sampleTime: t) }
            return dst.map(abs).max() ?? 0
        }
        for k in 0..<20 { write(Int64(k * 64)); _ = read(Int64(k * 64)) }
        XCTAssertGreaterThan(read(20 * 64), 0, "alte Zeitbasis liefert")
        // Neustart: Zeit beginnt wieder bei 0.
        for k in 0..<4 { write(Int64(k * 64)) }
        XCTAssertGreaterThan(read(3 * 64), 0, "neue Zeitbasis liefert, keine dauerhafte Stille")
    }

    /// Codex-Nachprüfung 3: Leser zuerst nach dem Rücksprung — er darf keine
    /// alten Samples der vorigen Epoche liefern; danach die neuen Werte.
    /// Beide Reihenfolgen, unterscheidbare Werte (alt 1, neu 2).
    func test_backwardJump_readerFirst_neverDeliversOldEpoch_thenNewValues() {
        for readerFirst in [true, false] {
            let bus = SpaceSendBus(laneCount: 1, capacity: 4)
            let lane = bus.lane(0)
            var dst = [Float](repeating: 0, count: 4)
            func write(_ t: Int64, _ v: Float, epoch: Int64) {
                let x = [Float](repeating: v, count: 4)
                lane.beginBlock(sampleTime: t, frameCount: 4, epoch: epoch)
                x.withUnsafeBufferPointer { lane.accumulate(left: $0.baseAddress!, right: $0.baseAddress!, gainStart: 1, gainEnd: 1, frameCount: 4) }
                lane.commit()
            }
            func read(_ t: Int64, epoch: Int64) -> [Float] {
                dst.withUnsafeMutableBufferPointer { bus.drain(into: $0.baseAddress!, frameCount: 4, sampleTime: t, epoch: epoch) }
                return dst
            }
            for t in stride(from: Int64(0), through: 28, by: 4) { write(t, 1, epoch: 1); _ = read(t, epoch: 1) }
            // Rücksprung auf 12, Epoche 2. (Ein Block beim Start ist schon
            // verworfen: Leser hatte Epoche 1 noch nicht bestätigt.)
            let dropped0 = lane.droppedBlocks
            if readerFirst {
                XCTAssertEqual(read(12, epoch: 2), [0, 0, 0, 0], "Leser zuerst: keine alten Samples")
                write(12, 2, epoch: 2)
                XCTAssertEqual(lane.droppedBlocks - dropped0, 0)
            } else {
                write(12, 2, epoch: 2)
                XCTAssertEqual(lane.droppedBlocks - dropped0, 1, "Leser noch in Epoche 1: Schreiber überschreibt nichts")
                XCTAssertFalse(read(12, epoch: 2).contains(1), "Schreiber zuerst: nichts Altes")
            }
            write(16, 2, epoch: 2)
            write(20, 2, epoch: 2)
            XCTAssertEqual(read(20, epoch: 2), [2, 2, 2, 2], "danach die neuen Werte (readerFirst=\(readerFirst))")
        }
    }
}

// MARK: – Codex ddc1831 P1: lokale Lücke eines Folgers bei laufender Uhr

final class FollowerGapTests: XCTestCase {

    /// Folger wird sieben Blöcke nicht gezogen, Uhr läuft weiter: beim
    /// Wiedereinstieg gilt die laufende Epoche, sobald die Uhr diesen Block
    /// veröffentlicht hat — kein Warten auf eine höhere Epoche.
    func test_forwardGap_rejoinsRunningEpoch() {
        let c = AudioClockPublisher(sampleRate: 48_000)
        var st = FollowerEpochState()
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        XCTAssertEqual(c.followerEpoch(sampleTime: 0, localBreak: true, state: &st), 1)
        for k in 1...8 { c.publish(sampleTime: Int64(512 * k), hostTime: nil, frameCount: 512) }
        XCTAssertEqual(c.followerEpoch(sampleTime: 4096, localBreak: true, state: &st), 1)
        XCTAssertEqual(c.followerEpoch(sampleTime: 4608, localBreak: false, state: &st), 1)
    }

    /// Lücke, aber die Uhr hat diesen Block noch nicht veröffentlicht: unbekannt,
    /// im nächsten (veröffentlichten) Block wieder dabei.
    func test_forwardGap_beforeClockPublished_unknownThenRejoins() {
        let c = AudioClockPublisher(sampleRate: 48_000)
        var st = FollowerEpochState()
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        _ = c.followerEpoch(sampleTime: 0, localBreak: true, state: &st)
        for k in 1...7 { c.publish(sampleTime: Int64(512 * k), hostTime: nil, frameCount: 512) }   // bis 3584
        XCTAssertEqual(c.followerEpoch(sampleTime: 4096, localBreak: true, state: &st), AudioClockPublisher.unknownEpoch)
        c.publish(sampleTime: 4096, hostTime: nil, frameCount: 512)      // Uhr nach dem Folger
        c.publish(sampleTime: 4608, hostTime: nil, frameCount: 512)      // nächster Durchlauf: Uhr zuerst
        XCTAssertEqual(c.followerEpoch(sampleTime: 4608, localBreak: false, state: &st), 1)
    }

    /// Codex 2c0385e P2: Folger sieht 1536 (unbekannt, Uhr noch nicht dran),
    /// springt dann zurück auf die alte Veröffentlichung 1024 — die liegt über
    /// dem letzten bekannten Block, aber unter dem Gesehenen: bleibt unbekannt.
    func test_backJumpAfterUnknownBlock_staysUnknown() {
        let c = AudioClockPublisher(sampleRate: 48_000)
        var st = FollowerEpochState()
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        XCTAssertEqual(c.followerEpoch(sampleTime: 0, localBreak: true, state: &st), 1)
        c.publish(sampleTime: 512, hostTime: nil, frameCount: 512)
        c.publish(sampleTime: 1024, hostTime: nil, frameCount: 512)
        XCTAssertEqual(c.followerEpoch(sampleTime: 1536, localBreak: true, state: &st), AudioClockPublisher.unknownEpoch)
        XCTAssertEqual(c.followerEpoch(sampleTime: 1024, localBreak: true, state: &st), AudioClockPublisher.unknownEpoch,
                       "Rücksprung nach unbekanntem Block: alter Anker gilt nicht")
        XCTAssertEqual(c.followerEpoch(sampleTime: 1536, localBreak: false, state: &st), AudioClockPublisher.unknownEpoch,
                       "auch danach vorwärts: Rücksprung gesehen, nur höhere Epoche")
        c.publish(sampleTime: 2048, hostTime: nil, frameCount: 512)      // Uhr springt selbst → Epoche 2
        XCTAssertEqual(c.followerEpoch(sampleTime: 2048, localBreak: true, state: &st), 2)
    }

    /// Nach dem Rücksprung steigt der Folger über sein Hochwasser und trifft
    /// eine alte Veröffentlichung derselben Epoche (Uhr lief vorher weiter):
    /// gilt nicht — erst eine höhere Epoche.
    func test_backJumpThenClimbAboveHighWater_staysUnknown() {
        let c = AudioClockPublisher(sampleRate: 48_000)
        var st = FollowerEpochState()
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        _ = c.followerEpoch(sampleTime: 0, localBreak: true, state: &st)
        for k in 1...6 { c.publish(sampleTime: Int64(512 * k), hostTime: nil, frameCount: 512) }   // bis 3072
        XCTAssertEqual(c.followerEpoch(sampleTime: 2560, localBreak: true, state: &st), AudioClockPublisher.unknownEpoch)
        XCTAssertEqual(c.followerEpoch(sampleTime: 1024, localBreak: true, state: &st), AudioClockPublisher.unknownEpoch)
        for t in [1536, 2048, 2560] {
            XCTAssertEqual(c.followerEpoch(sampleTime: Int64(t), localBreak: false, state: &st), AudioClockPublisher.unknownEpoch)
        }
        XCTAssertEqual(c.followerEpoch(sampleTime: 3072, localBreak: false, state: &st), AudioClockPublisher.unknownEpoch,
                       "alte Veröffentlichung 3072 nach Rücksprung")
    }

    /// Offene Neustart-Anforderung: auch bei Vorwärtssprung kein alter Anker.
    func test_forwardGap_withPendingReset_staysUnknown() {
        let c = AudioClockPublisher(sampleRate: 48_000)
        var st = FollowerEpochState()
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        _ = c.followerEpoch(sampleTime: 0, localBreak: true, state: &st)
        c.publish(sampleTime: 4096, hostTime: nil, frameCount: 512)
        c.requestNewEpoch()
        XCTAssertEqual(c.followerEpoch(sampleTime: 4096, localBreak: true, state: &st), AudioClockPublisher.unknownEpoch)
    }
}
