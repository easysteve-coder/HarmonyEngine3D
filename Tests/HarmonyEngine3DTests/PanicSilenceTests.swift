import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – Ausdrücklicher Notaus hält die Kanalrampen still (R8-3d, Stephan 23.11.)
//
// Ablaufproben nach der Codex-Planprüfung: Haltezeit ab quittierter Stille,
// alle vier Rampen, getrennte Haltegründe (Umbau, Quellwechsel, Wache),
// zweiter Notaus, Renderpause, Welt-/Projektwechsel ohne Haltezeit.

final class PanicSilenceTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    private func makeEngine(hold: TimeInterval = 0.3) -> AudioEngine {
        let ae = AudioEngine(offlineRenderingFormat: format)
        ae.panicSilenceHold = hold
        spin(ae, 0.02)
        return ae
    }

    private func spin(_ ae: AudioEngine, _ seconds: Double, render: Bool = true) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if render { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }

    private func silent(_ ae: AudioEngine, _ c: Int) -> Bool { ((ae.fadeForTest(channel: c)?.requested ?? 0) & 1) == 1 }
    private func allSilent(_ ae: AudioEngine) -> Bool { (0..<4).allSatisfy { silent(ae, $0) } }
    private func noneSilent(_ ae: AudioEngine) -> Bool { (0..<4).allSatisfy { !silent(ae, $0) } }

    private func explicitPanic(_ ae: AudioEngine) {
        ae.allNotesOff()
        ae.holdSilenceAfterPanic()
    }

    private func instrumentOn0(_ ae: AudioEngine) throws -> InstrumentBinding {
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let made = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; made.fulfill() }
        wait(for: [made], timeout: 5)
        let b = try XCTUnwrap(InstrumentBinding(unit: try XCTUnwrap(unit), clock: ae.audioClock, sampleRate: 48_000))
        var switched = false
        ae.switchSource(channel: 0, to: .instrument(b)) { _ in switched = true }
        let end = Date().addingTimeInterval(5)
        while !switched, Date() < end { spin(ae, 0.01) }
        XCTAssertTrue(switched)
        return b
    }

    private let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_Delay,
                                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                                  componentFlags: 0, componentFlagsMask: 0)

    /// Alle vier Rampen gehen zu und öffnen nach der Haltezeit wieder.
    func test_explicitPanic_holdsAllFourRamps_thenOpens() {
        let ae = makeEngine()
        XCTAssertTrue(noneSilent(ae))
        explicitPanic(ae)
        spin(ae, 0.1)
        XCTAssertTrue(allSilent(ae), "alle vier Kanäle still")
        spin(ae, 0.45)
        XCTAssertTrue(noneSilent(ae), "nach der Haltezeit wieder offen")
    }

    /// Haltezeit zählt ab der Render-Quittung: steht der Render länger als
    /// die rechnerische Frist, bleibt „stumm“ angefordert; erst nach
    /// gerenderter Stille läuft die Haltezeit.
    func test_holdStartsAtRenderAck_notAtRequest() {
        let ae = makeEngine()
        explicitPanic(ae)
        spin(ae, 0.6, render: false)                                     // länger als die Haltezeit
        XCTAssertTrue(allSilent(ae), "ohne Render weiter stumm angefordert")
        spin(ae, 0.15)                                                   // Render quittiert jetzt
        XCTAssertTrue(allSilent(ae), "Haltezeit beginnt erst mit der Quittung")
        spin(ae, 0.4)
        XCTAssertTrue(noneSilent(ae))
    }

    /// Unveränderter Insert-Auftrag (Schnellpfad) und echter Umbau während
    /// der Haltezeit öffnen nicht vorzeitig und lassen die Rampe danach
    /// nicht zu.
    func test_insertJobsDuringHold_doNotOpenEarly_norKeepClosed() {
        let ae = makeEngine(hold: 0.5)
        explicitPanic(ae)
        spin(ae, 0.05)
        var unchanged = false
        ae.setInserts(channel: 1, [nil, nil, nil, nil]) { _ in unchanged = true }
        var rebuilt = false
        ae.setInserts(channel: 2, [delay]) { _ in rebuilt = true }
        let end = Date().addingTimeInterval(3)
        while !(unchanged && rebuilt), Date() < end { spin(ae, 0.01) }
        XCTAssertTrue(unchanged && rebuilt)
        XCTAssertTrue(silent(ae, 1) && silent(ae, 2), "Auftrag öffnet nicht in der Haltezeit")
        spin(ae, 0.8)
        XCTAssertTrue(noneSilent(ae), "nach der Haltezeit offen, auch nach den Aufträgen")
        // Umgekehrt: Umbau beginnt vor dem Notaus und endet danach.
        var again = false
        ae.setInserts(channel: 2, []) { _ in again = true }
        explicitPanic(ae)
        while !again, Date() < end.addingTimeInterval(3) { spin(ae, 0.01) }
        XCTAssertTrue(silent(ae, 2), "Umbau-Ende öffnet nicht in der Haltezeit")
        spin(ae, 0.8)
        XCTAssertTrue(noneSilent(ae))
    }

    /// Quellwechsel während der Haltezeit: die Rampe bleibt bis zu ihrem
    /// Ende zu (Effektfahnen der gebliebenen Inserts), danach offen.
    func test_sourceSwitchDuringHold_keepsHold() throws {
        let ae = makeEngine(hold: 0.6)
        explicitPanic(ae)
        spin(ae, 0.05)
        _ = try instrumentOn0(ae)
        XCTAssertTrue(silent(ae, 0), "Quellwechsel öffnet nicht in der Haltezeit")
        spin(ae, 0.9)
        XCTAssertFalse(silent(ae, 0))
    }

    /// Wache: ohne Notaus-Quittung der aktiven Instrument-Quelle öffnet die
    /// Haltezeit nicht; mit Quittung oder nach Quellwechsel schon.
    func test_holdEnd_waitsForPanicAckOfActiveInstrument() throws {
        let ae = makeEngine()
        let b = try instrumentOn0(ae)
        let acked = AtomicFlag()
        ae.withInsertChainForTest(0) { $0.holdSilenceAfterPanic(hold: 0.1, ack: .init(source: b, isAcked: { acked.value })) }
        spin(ae, 0.4)
        XCTAssertTrue(silent(ae, 0), "ohne Quittung zu")
        acked.value = true
        spin(ae, 0.1)
        XCTAssertFalse(silent(ae, 0), "mit Quittung offen")
        // Quelle gewechselt: die Quittung der alten zählt nicht mehr.
        acked.value = false
        ae.withInsertChainForTest(0) { $0.holdSilenceAfterPanic(hold: 0.1, ack: .init(source: b, isAcked: { acked.value })) }
        var back = false
        ae.switchSource(channel: 0, to: .synth) { _ in back = true }
        let end = Date().addingTimeInterval(5)
        while !back, Date() < end { spin(ae, 0.01) }
        spin(ae, 0.3)
        XCTAssertFalse(silent(ae, 0), "nach Quellwechsel offen")
    }

    /// Zweiter Notaus in der Haltezeit beginnt sie neu.
    func test_secondPanic_restartsHold() {
        let ae = makeEngine(hold: 0.4)
        explicitPanic(ae)
        spin(ae, 0.25)
        explicitPanic(ae)
        spin(ae, 0.3)                                                    // erste wäre jetzt vorbei
        XCTAssertTrue(allSilent(ae), "zweiter Notaus verlängert")
        spin(ae, 0.4)
        XCTAssertTrue(noneSilent(ae))
    }

    /// Fehlerstumm bleibt nach der Haltezeit zu.
    func test_faultMute_survivesHoldEnd() {
        let ae = makeEngine(hold: 0.1)
        ae.withInsertChainForTest(3) { $0.mute() }
        explicitPanic(ae)
        spin(ae, 0.4)
        XCTAssertTrue(silent(ae, 3), "Wache hält weiter")
        XCTAssertFalse(silent(ae, 0))
    }

    /// Welt-/Projektwechsel (`panic()`) halten nicht; der ausdrückliche
    /// Notaus (`panicHoldingSilence`) schon.
    func test_onlyExplicitPanic_holdsSilence() {
        let ae = makeEngine()
        let ledger = NoteLedger(output: ae)
        ledger.panic()
        spin(ae, 0.1)
        XCTAssertTrue(noneSilent(ae), "Weltwechsel-Panic hält nicht")
        ledger.panicHoldingSilence()
        spin(ae, 0.1)
        XCTAssertTrue(allSilent(ae))
    }

    // MARK: Codex 280d37f

    private func restart(_ ae: AudioEngine) {
        ae.simulateConfigurationChangeForTest()
        let end = Date().addingTimeInterval(3)
        while !ae.isEngineRunningForTest, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertTrue(ae.isEngineRunningForTest)
    }

    /// P2a: Quittung aus Epoche A, Neustart in der Haltezeit, kein Render in
    /// Epoche B → bleibt zu; mit Render in B danach offen.
    func test_restartDuringHold_needsAckInNewEpoch() {
        let ae = makeEngine(hold: 0.2)
        explicitPanic(ae)
        spin(ae, 0.05)                                                   // Quittung Epoche A
        restart(ae)
        spin(ae, 0.5, render: false)
        XCTAssertTrue(allSilent(ae), "alte Quittung öffnet nicht")
        spin(ae, 0.5)
        XCTAssertTrue(noneSilent(ae), "Quittung in Epoche B, dann offen")
    }

    /// P2a: Rampe schon zu (Haltezeit läuft, quittiert), Neustart, dann
    /// zweiter Notaus ohne Render → kein sofortiges Akzeptieren der alten
    /// Quittung.
    func test_panicAfterRestart_withClosedRamp_ignoresOldAck() {
        let ae = makeEngine(hold: 0.2)
        explicitPanic(ae)
        spin(ae, 0.05)
        restart(ae)
        explicitPanic(ae)
        spin(ae, 0.5, render: false)
        XCTAssertTrue(allSilent(ae), "zweiter Notaus wartet auf Quittung der neuen Epoche")
        spin(ae, 0.5)
        XCTAssertTrue(noneSilent(ae))
    }

    /// P2b: Kanal ohne Signalweg — Notaus fragt nicht im Takt ab; nach der
    /// Wiederverbindung läuft die Haltezeit und öffnet.
    func test_noSignalPath_parksWait_resumesAfterReconnect() {
        let ae = makeEngine(hold: 0.2)
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 3 }
        var broken: InsertChain.Result?
        ae.setInserts(channel: 0, [delay]) { broken = $0 }
        let end = Date().addingTimeInterval(3)
        while broken == nil, Date() < end { spin(ae, 0.01) }
        XCTAssertEqual(broken?.error, "Kanal ohne Signalweg – erneut versuchen")
        explicitPanic(ae)
        spin(ae, 0.4)
        let polls = ae.withInsertChainForTest(0) { $0.panicPollsForTest } ?? 0
        XCTAssertLessThanOrEqual(polls, 1, "ohne Signalweg kein Takt-Abfragen")
        XCTAssertTrue(silent(ae, 0))
        XCTAssertFalse(silent(ae, 1), "andere Kanäle laufen ihre Haltezeit ab")
        var fixed: InsertChain.Result?
        ae.setInserts(channel: 0, []) { fixed = $0 }
        while fixed == nil, Date() < end.addingTimeInterval(3) { spin(ae, 0.01) }
        XCTAssertNil(fixed?.error)
        XCTAssertTrue(silent(ae, 0), "Haltezeit beginnt erst nach Wiederverbindung")
        spin(ae, 0.5)
        XCTAssertFalse(silent(ae, 0))
    }

    /// P2b: Quellwechsel löst die Instrument-Quittung aus dem Wartestand.
    func test_sourceSwitch_dropsPanicAck() throws {
        let ae = makeEngine(hold: 5)
        let b = try instrumentOn0(ae)
        ae.withInsertChainForTest(0) { $0.holdSilenceAfterPanic(hold: 5, ack: .init(source: b, isAcked: { false })) }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.panicAckHeldForTest }, true)
        var back = false
        ae.switchSource(channel: 0, to: .synth) { _ in back = true }
        let end = Date().addingTimeInterval(5)
        while !back, Date() < end { spin(ae, 0.01) }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.panicAckHeldForTest }, false)
    }


    /// Codex 7706bf5: Quellwechsel ist fertig, bevor der Halteauftrag auf der
    /// Steuerseite ankommt — die Quittung der abgehängten Quelle wird nicht
    /// gespeichert (auch nicht beim Parken ohne Signalweg).
    func test_ackOfAlreadyReplacedSource_isNotStored() throws {
        let ae = makeEngine(hold: 0.2)
        let b = try instrumentOn0(ae)
        var back = false
        ae.switchSource(channel: 0, to: .synth) { _ in back = true }
        let end = Date().addingTimeInterval(5)
        while !back, Date() < end { spin(ae, 0.01) }
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 3 }
        var broken: InsertChain.Result?
        ae.setInserts(channel: 0, [delay]) { broken = $0 }
        while broken == nil, Date() < end.addingTimeInterval(3) { spin(ae, 0.01) }
        ae.withInsertChainForTest(0) { $0.holdSilenceAfterPanic(hold: 0.2, ack: .init(source: b, isAcked: { false })) }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.panicAckHeldForTest }, false, "alte Quelle: keine Quittung")
        XCTAssertTrue(silent(ae, 0), "parkt trotzdem stumm")
    }

}

private final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
