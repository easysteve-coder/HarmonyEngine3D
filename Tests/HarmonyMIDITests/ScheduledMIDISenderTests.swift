import XCTest
@testable import HarmonyMIDI

private final class Recorder: MIDIByteSink, @unchecked Sendable {
    let lock = NSLock()
    var sent: [(bytes: [UInt8], at: UInt64)] = []
    func send(_ bytes: [UInt8]) { lock.lock(); sent.append((bytes, mach_absolute_time())); lock.unlock() }
    var bytes: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return sent.map(\.bytes) }
}

private final class FakeClock: @unchecked Sendable {
    let lock = NSLock(); var t: UInt64 = 1_000_000
    func now() -> UInt64 { lock.lock(); defer { lock.unlock() }; return t }
    func set(_ v: UInt64) { lock.lock(); t = v; lock.unlock() }
}

final class ScheduledMIDISenderTests: XCTestCase {

    private func ticks(_ s: Double) -> UInt64 {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return UInt64(s * 1e9 * Double(info.denom) / Double(info.numer))
    }

    func test_holdsUntilDue_thenSendsInDueAndArrivalOrder() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let off = MIDIMessage.noteOff(channel: 0, note: 60), on = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 90)
        s.schedule([0x90, 64, 1], at: 3_000_000)
        s.schedule(off, at: 2_000_000)
        s.schedule(on,  at: 2_000_000)                 // gleiches Ziel: Off bleibt vorn
        s.sendDueForTest()
        XCTAssertTrue(rec.bytes.isEmpty, "nichts vor der Zeit")
        clock.set(2_000_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [off, on])
        clock.set(3_000_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes.count, 3)
        XCTAssertEqual(s.statistics.sent, 3)
    }

    func test_cancelAll_dropsPending_andNothingFollows() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        s.schedule([0x90, 60, 100], at: 2_000_000, tag: 1)
        s.schedule([0x80, 60, 0], at: 4_000_000, tag: 1)
        XCTAssertEqual(s.cancelAll(), 2)
        clock.set(9_000_000); s.sendDueForTest()
        XCTAssertTrue(rec.bytes.isEmpty)
        XCTAssertEqual(s.statistics.cancelled, 2)
    }

    func test_cancelTag_dropsOnlyThatStrike() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        s.schedule([0x90, 60, 100], at: 2_000_000, tag: 1)
        s.schedule([0x80, 60, 0], at: 4_000_000, tag: 1)
        s.schedule([0x90, 60, 100], at: 3_000_000, tag: 2)
        XCTAssertEqual(s.cancel(tag: 1), 2)
        clock.set(9_000_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [[0x90, 60, 100]])
    }

    // MARK: Codex-Nachprüfung

    func test_staleGeneration_isRejectedAfterCut() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let g = s.currentGeneration                       // vor dem Cut geplant …
        s.cancelAll()
        XCTAssertFalse(s.schedule([0x90, 60, 100], at: 2_000_000, tag: 1, generation: g), "… danach eingereicht")
        clock.set(9_000_000); s.sendDueForTest()
        XCTAssertTrue(rec.bytes.isEmpty)
        XCTAssertTrue(s.schedule([0x90, 60, 100], at: 2_000_000, tag: 1, generation: s.currentGeneration))
    }

    func test_cancelTag_afterOnWasSent_sendsItsOffNow() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let on = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 100), off = MIDIMessage.noteOff(channel: 0, note: 60)
        s.schedule(on, at: 2_000_000, tag: 1)
        s.schedule(off, at: 4_000_000, tag: 1)
        clock.set(2_000_000); s.sendDueForTest()
        XCTAssertEqual(s.cancel(tag: 1), 1)
        XCTAssertEqual(rec.bytes, [on, off], "Off sofort, kein offenes On")
    }

    func test_cancelAll_afterOnWasSent_sendsItsOffNow() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let on = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 100), off = MIDIMessage.noteOff(channel: 0, note: 60)
        s.schedule(on, at: 2_000_000, tag: 1)
        s.schedule(off, at: 4_000_000, tag: 1)
        s.schedule([0x90, 62, 100], at: 4_000_000, tag: 2)      // nie gesendet → kein Off nötig
        clock.set(2_000_000); s.sendDueForTest()
        s.cancelAll()
        clock.set(9_000_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [on, off])
    }

    /// Codex-Nachprüfung 7e87c1e: Ersatzanschlag B, danach das alte Off(A) —
    /// es darf B nicht beenden.
    func test_oldOffAfterReplacement_doesNotEndTheReplacement() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let onA = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 90)
        let offKey = MIDIMessage.noteOff(channel: 0, note: 60)
        let onB = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 100)
        s.schedule(onA, at: 1_000_000, tag: 1)
        s.scheduleGroup([(offKey, 0), (onB, 2)], at: 2_000_000, group: 7)   // Wechsel A → B
        s.schedule(offKey, at: 3_000_000, tag: 1)                           // altes Off(A)
        clock.set(3_000_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [onA, offKey, onB], "Off(A) nicht gesendet")
        XCTAssertEqual(s.statistics.staleOffs, 1)
    }

    func test_cancelAll_releasesEverySentOn_evenWithoutQueuedOff() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        s.schedule([0x91, 48, 100], at: 1_000_000, tag: 3)
        clock.set(1_000_000); s.sendDueForTest()
        s.cancelAll()
        XCTAssertEqual(rec.bytes, [[0x91, 48, 100], [0x81, 48, 0]])
    }

    func test_cancelGroup_removesTheWholeChange_oldStrikeKeepsSounding() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let onA = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 90)
        s.schedule(onA, at: 1_000_000, tag: 1)
        s.scheduleGroup([(MIDIMessage.noteOff(channel: 0, note: 60), 0), (MIDIMessage.noteOn(channel: 0, note: 60, velocity: 100), 2)],
                        at: 2_000_000, group: 7)
        clock.set(1_000_000); s.sendDueForTest()
        XCTAssertEqual(s.cancel(group: 7), 2, "Off und On des Wechsels zusammen")
        clock.set(5_000_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [onA], "A klingt weiter, kein halber Wechsel")
    }

    /// 2c: Mindestdauer ab dem tatsächlich gesendeten On.
    func test_minimumHold_defersEarlyOff_fromActualSendTime() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let on = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 90), off = MIDIMessage.noteOff(channel: 0, note: 60)
        s.schedule(on, at: 1_000_000, tag: 1, hold: 1_000_000)
        s.schedule(off, at: 1_200_000, tag: 1)
        clock.set(1_100_000); s.sendDueForTest()               // On geht 100 000 Ticks spät raus
        clock.set(1_300_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [on], "Off verschoben")
        clock.set(2_099_999); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [on], "Haltedauer zählt ab tatsächlichem Senden (1 100 000)")
        clock.set(2_100_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [on, off])
        XCTAssertEqual(s.statistics.heldOffs, 1)
    }

    /// Codex-Review 2c: früh gesendetes Off (sofort) wird verschoben und
    /// geht ohne weitere Aufträge zur Zeit raus (echte Uhr, Wecker).
    func test_earlyImmediateOff_isSentLater_withoutFurtherJobs() {
        let rec = Recorder()
        let on = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 90), off = MIDIMessage.noteOff(channel: 0, note: 60)
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        let ticks50ms = UInt64(0.05 * 1e9 * Double(info.denom) / Double(info.numer))
        let s2 = ScheduledMIDISender(sink: rec)   // echte Uhr
        s2.schedule(on, at: mach_absolute_time(), tag: 2, hold: ticks50ms)
        Thread.sleep(forTimeInterval: 0.01)
        s2.sendNow(off, tag: 2)
        XCTAssertEqual(s2.pendingCount, 1, "Off verschoben")
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(s2.pendingCount, 0, "Off ging ohne weitere Aufträge raus")
        XCTAssertEqual(rec.bytes.suffix(2), [on, off])
    }

    func test_group_staysContiguous() {
        let rec = Recorder(), clock = FakeClock()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        let off = MIDIMessage.noteOff(channel: 0, note: 60), on = MIDIMessage.noteOn(channel: 0, note: 60, velocity: 90)
        s.schedule([0x90, 70, 1], at: 2_000_000)
        s.scheduleGroup([(off, 0), (on, 2)], at: 2_000_000)      // Off der Taste (ID 0)
        s.schedule([0x90, 71, 1], at: 2_000_000)
        clock.set(2_000_000); s.sendDueForTest()
        XCTAssertEqual(rec.bytes, [[0x90, 70, 1], off, on, [0x90, 71, 1]])
    }

    func test_latenessIsMeasuredPerMessage() {
        final class Ticking: @unchecked Sendable {      // jede Abfrage 50 000 Ticks später
            let lock = NSLock(); var t: UInt64 = 2_000_000
            func now() -> UInt64 { lock.lock(); defer { lock.unlock() }; t += 50_000; return t }
        }
        let rec = Recorder(), clock = Ticking()
        let s = ScheduledMIDISender(sink: rec, now: clock.now)
        s.schedule([0x90, 60, 1], at: 2_000_000)
        s.schedule([0x90, 61, 1], at: 2_000_000)
        s.sendDueForTest()
        XCTAssertGreaterThan(s.statistics.maxLateness, 0)
    }

    /// Echte Zeit: Versand nicht vor dem Ziel und höchstens wenige ms danach.
    func test_realTime_sendsCloseToDue() {
        let rec = Recorder()
        let s = ScheduledMIDISender(sink: rec)
        let t0 = mach_absolute_time()
        let targets = [0.03, 0.01, 0.06].map { t0 + ticks($0) }
        for (i, t) in targets.enumerated() { s.schedule([0x90, UInt8(60 + i), 100], at: t) }
        let deadline = Date().addingTimeInterval(1)
        while rec.bytes.count < 3 && Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
        rec.lock.lock(); let sent = rec.sent; rec.lock.unlock()
        XCTAssertEqual(sent.map { $0.bytes[1] }, [61, 60, 62], "nach Ziel geordnet")
        for e in sent {
            let target = targets[Int(e.bytes[1]) - 60]
            XCTAssertGreaterThanOrEqual(e.at, target, "nie vor dem Ziel")
            XCTAssertLessThan(Double(e.at - target) / Double(ticks(1)), 0.005, "höchstens 5 ms spät")
        }
        print(String(format: "[MIDISender] max. Verspätung %.3f ms", s.statistics.maxLateness * 1000))
    }
}
