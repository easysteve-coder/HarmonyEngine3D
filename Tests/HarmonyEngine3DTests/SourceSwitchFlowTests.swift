import XCTest
@testable import HarmonyEngine3D
import HarmonyTime

// MARK: – R8-3d Quellwechsel: Kanalsperre, Planer, Ablauf auf Main

private final class ChannelLog: AudioOutput {
    enum Call: Equatable { case on(Int, UInt8, UInt32), off(Int, UInt8, UInt32), onAt(Int, UInt8, Int64), offAt(Int, UInt8, Int64) }
    var calls: [Call] = []
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) { XCTFail("ohne ID") }
    func noteOff(channel: Int, note: UInt8) { XCTFail("ohne ID") }
    func noteOn(channel: Int, note: UInt8, velocity: UInt8, strike: UInt32) { calls.append(.on(channel, note, strike)) }
    func noteOff(channel: Int, note: UInt8, strike: UInt32) { calls.append(.off(channel, note, strike)) }
    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant, strike: UInt32,
                        holdSeconds: Double, replacing: UInt32) { calls.append(.onAt(channel, note, at.sample)) }
    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) {
        calls.append(.offAt(channel, note, at.sample))
    }
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

private final class PendingHost: SourceSwitchHost {
        var muted: [Int] = []
        func muteChannel(_ channel: Int, done: @escaping () -> Void) { muted.append(channel); done() }
    var pending: [(Int, (InsertChain.Result?) -> Void)] = []
    func switchSource(channel: Int, to choice: AudioEngine.SourceChoice,
                      completion: @escaping (InsertChain.Result?) -> Void) { pending.append((channel, completion)) }
    func finish(_ i: Int = 0) { let p = pending.remove(at: i); p.1(InsertChain.Result(slots: [], error: nil, latency: 0)) }
}

final class SourceSwitchFlowTests: XCTestCase {

    // ── Notenbuch ─────────────────────────────────────────────────────────

    /// Sperre löst alle Besitzer nur dieses Kanals; Starts dort gesperrt,
    /// andere Kanäle laufen weiter; nach Freigabe trifft ein spätes Off
    /// einer gelösten Taste den neuen Besitzer nicht.
    func test_channelBlock_releasesAllOwners_onlyThatChannel_lateOffHarmless() {
        let out = ChannelLog(), ledger = NoteLedger(output: out)
        let scene = NoteOwner(.scene), midi = NoteOwner(.midiExternalSource)
        ledger.noteOn(scene, channel: 0, note: 60, velocity: 100)       // #1
        ledger.noteOn(midi, channel: 0, note: 64, velocity: 100)        // #2
        ledger.noteOn(scene, channel: 1, note: 40, velocity: 100)       // #3
        out.calls.removeAll()
        ledger.blockChannelAndRelease(0)
        XCTAssertEqual(out.calls, [.off(0, 60, 1), .off(0, 64, 2)], "ein Schnitt, nur CH0")
        out.calls.removeAll()
        ledger.noteOn(scene, channel: 0, note: 62, velocity: 100)       // gesperrt
        XCTAssertFalse(ledger.change(midi, channel: 0, releasing: [], starting: [(note: 67, velocity: 90)], at: nil),
                       "abgelehnt: der Planer verbucht nichts")
        ledger.noteOn(scene, channel: 1, note: 43, velocity: 100)       // CH1 frei: #4
        XCTAssertEqual(out.calls, [.on(1, 43, 4)])
        XCTAssertTrue(ledger.isChannelBlocked(0))
        ledger.unblockChannel(0)
        out.calls.removeAll()
        ledger.noteOn(scene, channel: 0, note: 64, velocity: 100)       // neuer Besitzer: #5
        ledger.noteOff(midi, channel: 0, note: 64)                      // spätes Off des Gelösten
        XCTAssertEqual(out.calls, [.on(0, 64, 5)], "spätes Off trifft den neuen Besitzer nicht")
    }

    // ── Planer ────────────────────────────────────────────────────────────

    /// Wechsel auf CH0: Gebuchtes vergessen, Absicht behalten — nach der
    /// Freigabe bucht der nächste Rasterpunkt dieselbe Absicht neu.
    func test_planner_rebooksIntentAfterRelease() {
        let out = ChannelLog(), ledger = NoteLedger(output: out), clock = FakePlanClock(current: 0)
        ledger.setPlanClock(clock)
        let up = FakeUptime()
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false, uptime: up.now)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()
        let beat: Int64 = 24_000
        func T(_ k: Int64) -> Int64 { 1_024 + k * beat }
        clock.set(3_000); planner.noteOn(channel: 0, notes: [60], velocity: 90)
        clock.set(beat - 500); planner.tick()
        clock.set(T(1) + 2_000); planner.tick()                          // klingt
        XCTAssertEqual(out.calls, [.onAt(0, 60, T(1))])
        out.calls.removeAll()
        ledger.blockChannelAndRelease(0); planner.channelReleased(0)
        clock.set(2 * beat - 500); planner.tick()                        // gesperrt: nichts
        ledger.unblockChannel(0); planner.channelReleased(0)
        clock.set(3 * beat - 500); planner.tick()
        let ons = out.calls.filter { if case .onAt = $0 { return true }; return false }
        XCTAssertEqual(ons, [.onAt(0, 60, T(3))], "Absicht klingt auf der neuen Quelle wieder an: \(out.calls)")
        XCTAssertEqual(out.calls.first.map { if case .off(0, 60, _) = $0 { return true }; if case .offAt(0, 60, _) = $0 { return true }; return false }, true,
                       "Schnitt löst zuerst")
    }

    // ── Ablauf ────────────────────────────────────────────────────────────

    func test_flow_blocksUntilCompletion_serializes_excludesProject() {
        let out = ChannelLog(), ledger = NoteLedger(output: out)
        let planner = ScenePlanner(ledger: ledger, clock: FakePlanClock(current: 0), runsTimer: false, uptime: FakeUptime().now)
        let host = PendingHost()
        let flow = SourceSwitchFlow(ledger: ledger, planner: planner, host: host)
        var restarted = 0
        flow.restartChordTone = { restarted += 1 }
        var projectBusy = false
        flow.projectBusy = { projectBusy }
        let synth = AudioEngine.SourceChoice.synth
        XCTAssertTrue(flow.switchSource(channel: 0, to: synth))
        XCTAssertTrue(ledger.isChannelBlocked(0))
        XCTAssertFalse(flow.switchSource(channel: 0, to: synth), "ein Wechsel je Kanal")
        XCTAssertTrue(flow.switchSource(channel: 3, to: synth))
        let project = ProjectCommitFlow(ledger: ledger, planner: planner, host: nil, strips: nil)
        project.sourceBusy = { flow.anyInFlight }
        XCTAssertFalse(project.begin(racks: [], stage: { _ in XCTFail("keine Stufe"); fatalError() },
                                     activate: { _ in }, publish: {}), "keine Übernahme während Wechsel")
        host.finish(0)
        XCTAssertFalse(ledger.isChannelBlocked(0))
        XCTAssertEqual(restarted, 0)
        host.finish(0)
        XCTAssertEqual(restarted, 1, "CH3 neu ausgewertet")
        XCTAssertFalse(flow.anyInFlight)
        projectBusy = true
        XCTAssertFalse(flow.switchSource(channel: 1, to: synth), "kein Wechsel während Übernahme")
        XCTAssertFalse(ledger.isChannelBlocked(1))
    }
}
