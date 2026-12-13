import XCTest
import AVFoundation
import AudioToolbox
@testable import HarmonyEngine3D

// MARK: – R8-3c-3 Projekt-Übernahme: Vorbereitung, Commit, Startsperre

final class ProjectRackCommitTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private static func desc(_ sub: OSType) -> AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: sub,
                                  componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    }
    private let lowpass = desc(kAudioUnitSubType_LowPassFilter)
    private let delay = desc(kAudioUnitSubType_Delay)

    /// Rendern und Main laufen lassen, bis `cond` gilt.
    private func pump(_ ae: AudioEngine, seconds: Double = 8, _ cond: () -> Bool) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(seconds)
        while !cond(), Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 256, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }

    private func rms(_ ae: AudioEngine, seconds: Double) throws -> Float {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var sum: Double = 0, n = 0
        for _ in 0..<Int(seconds * 48_000 / 1024) {
            XCTAssertEqual(try ae.renderOfflineForTest(frames: 1024, into: buffer), .success)
            for ch in 0..<2 {
                let p = buffer.floatChannelData![ch]
                for i in 0..<Int(buffer.frameLength) { sum += Double(p[i] * p[i]); n += 1 }
            }
        }
        return Float((sum / Double(max(n, 1))).squareRoot())
    }

    /// Tiefpass-Zustand mit Grenzfrequenz `cutoff` (echtes Apple-AU).
    private func lowpassState(cutoff: Float) throws -> Data {
        var unit: AVAudioUnit?
        let done = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: lowpass, options: []) { u, _ in unit = u; done.fulfill() }
        wait(for: [done], timeout: 5)
        let au = try XCTUnwrap(unit).auAudioUnit
        try XCTUnwrap(au.parameterTree?.parameter(withAddress: AUParameterAddress(kLowPassParam_CutoffFrequency))).value = cutoff
        return try XCTUnwrap(InsertChain.captureState(of: au))
    }

    private func prepareAndCommit(_ ae: AudioEngine, _ specs: [[InsertChain.InsertSpec?]],
                                  render: Bool = true) -> [InsertChain.Result?]? {
        var prepared: AudioEngine.PreparedRacks?
        ae.prepareRacks(specs) { prepared = $0 }
        pump(ae) { prepared != nil }
        guard let prepared else { return nil }
        var results: [InsertChain.Result?]?
        ae.commitRacks(prepared) { results = $0 }
        if render { pump(ae) { results != nil } }
        else {
            let end = Date().addingTimeInterval(5)
            while results == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        return results
    }

    private func spec(_ d: AudioComponentDescription) -> InsertChain.InsertSpec { .init(desc: d, fresh: true) }

    // MARK: Codex 9cb306b P1/P2: Projektsemantik der Kette

    /// Direktkante abgelehnt (einmal): nie die alte Kette des vorigen
    /// Projekts, sondern geprüft trocken; As Instanz ist gelöst.
    func test_projectCommit_bypassRejected_goesDry_neverOldChain() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let a = try XCTUnwrap(prepareAndCommit(ae, [[spec(delay)], [], [], []]))
        let aTarget = try XCTUnwrap(a[0]?.editors[0])
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 1 }
        let b = try XCTUnwrap(prepareAndCommit(ae, [[], [], [], []]))
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }, [], "nicht durch A verdrahtet")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, true, "geprüft trocken")
        XCTAssertFalse(aTarget.liveness.isAlive, "As Instanz gelöst")
        XCTAssertTrue(b[0]?.editors.allSatisfy { $0 == nil } ?? false, "kein alter Editor im Ergebnis")
    }

    /// Auch trocken abgelehnt: kein Signalweg, ebenfalls ohne alte Instanz.
    func test_projectCommit_allEdgesRejected_noSignalPath_noOldUnit() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let a = try XCTUnwrap(prepareAndCommit(ae, [[spec(delay)], [], [], []]))
        let aTarget = try XCTUnwrap(a[0]?.editors[0])
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 3 }
        let b = try XCTUnwrap(prepareAndCommit(ae, [[spec(lowpass)], [], [], []]))
        XCTAssertEqual(b[0]?.error, "Kanal ohne Signalweg – erneut versuchen")
        XCTAssertFalse(aTarget.liveness.isAlive)
        XCTAssertTrue(b[0]?.editors.allSatisfy { $0 == nil } ?? false)
    }

    /// Keine Rampen-Quittung bei laufender Engine (kein Render): der
    /// Projektpfad verbindet nicht um und meldet nicht — er wartet weiter;
    /// erst mit Render (bestätigte Stille) wird B verdrahtet, A gelöst
    /// (Codex 87bc683 P2).
    func test_projectCommit_withoutFadeAck_waitsForSilence() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let a = try XCTUnwrap(prepareAndCommit(ae, [[spec(delay)], [], [], []]))
        let aTarget = try XCTUnwrap(a[0]?.editors[0])
        var prepared: AudioEngine.PreparedRacks?
        ae.prepareRacks([[spec(lowpass)], [], [], []]) { prepared = $0 }
        pump(ae) { prepared != nil }
        var results: [InsertChain.Result?]?
        ae.commitRacks(try XCTUnwrap(prepared)) { results = $0 }
        let end = Date().addingTimeInterval(0.6)                         // > mehrere Fristen à 80 ms
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertNil(results, "ohne bestätigte Stille kein Abschluss")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }, ["AUDelay"], "nicht umverbunden")
        XCTAssertGreaterThan(ae.withInsertChainForTest(0) { $0.silenceRetriesForTest } ?? 0, 0)
        pump(ae) { results != nil }                                      // Render quittiert
        guard case .active? = results?[0]?.slots?[0] else { return XCTFail("\(String(describing: results))") }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }, ["AULowpass"])
        XCTAssertFalse(aTarget.liveness.isAlive)
    }

    /// Gegenstück interaktiv: ohne Quittung bleibt die Kette (unverändert).
    func test_interactive_withoutFadeAck_keepsChain() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        _ = try XCTUnwrap(prepareAndCommit(ae, [[spec(delay)], [], [], []]))
        var r: InsertChain.Result?
        ae.setInserts(channel: 0, [lowpass]) { r = $0 }
        let end = Date().addingTimeInterval(5)
        while r == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }, ["AUDelay"])
    }

    /// P2: vorbereitete Slots setzen ihr Format nicht noch einmal auf der Steuerseite.
    func test_projectCommit_setsNoFormatOnGraphQueue() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        _ = try XCTUnwrap(prepareAndCommit(ae, [[spec(delay), spec(lowpass)], [], [], []]))
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.count, 2)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.formatSetsForTest }, 0)
        var r: InsertChain.Result?
        ae.setInserts(channel: 1, [delay]) { r = $0 }
        pump(ae) { r != nil }
        XCTAssertEqual(ae.withInsertChainForTest(1) { $0.formatSetsForTest }, 1, "Zähler misst")
    }

    // MARK: Notenbuch

    /// Sperre: Starts abgewiesen (`false`), Releases laufen; ein Panic.
    func test_ledger_blockedStarts_rejected_releasesRun() {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let ledger = NoteLedger(output: ae)
        let owner = NoteOwner(.midiExternalSource)
        ledger.noteOn(owner, channel: 1, note: 40, velocity: 100)
        let before = ledger.panicCount
        ledger.panicAndBlockStarts()
        XCTAssertEqual(ledger.panicCount, before + 1, "genau ein Panic")
        XCTAssertEqual(ledger.count(source: .midiExternalSource), 0)
        ledger.noteOn(owner, channel: 1, note: 41, velocity: 100)
        XCTAssertFalse(ledger.change(owner, channel: 2, releasing: [], starting: [(50, 90)], at: nil))
        XCTAssertEqual(ledger.count(source: .midiExternalSource), 0, "kein Start während der Sperre")
        XCTAssertEqual(ledger.blockedStartCount, 2)
        ledger.unblockStarts()
        ledger.noteOn(owner, channel: 1, note: 42, velocity: 100)
        XCTAssertEqual(ledger.count(source: .midiExternalSource), 1)
    }

    /// Ein `change` mit Releases und Starts unter Sperre (ohne Panic-
    /// Erwartung, wie Fremdbesitzer): Releases wirken, Starts nicht.
    func test_ledger_blockedChange_stillReleases() {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let ledger = NoteLedger(output: ae)
        let owner = NoteOwner(.midiVirtualDestination)
        ledger.noteOn(owner, channel: 0, note: 60, velocity: 100)
        ledger.panicAndBlockStarts()
        ledger.unblockStarts()
        ledger.noteOn(owner, channel: 0, note: 62, velocity: 100)
        ledger.blockStartsForTest()
        XCTAssertFalse(ledger.change(owner, channel: 0, releasing: [62], starting: [(64, 90)], at: nil))
        XCTAssertEqual(ledger.count(source: .midiVirtualDestination), 0, "62 gelöst, 64 nicht begonnen")
    }

    // MARK: Kette

    /// Codex-Gegenprobe: interaktiver Ladeauftrag hängt, das Projekt
    /// übernimmt, der alte Rückruf kommt zuletzt — er verdrahtet nicht.
    func test_projectCommit_supersedesHungInteractiveLoad() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let hold = DispatchSemaphore(value: 0)
        ae.withInsertChainForTest(0) { $0.holdLoadForTest = hold; $0.loadDeadline = 30 }
        var interactive: InsertChain.Result?
        ae.setInserts(channel: 0, [delay]) { interactive = $0 }
        ae.flushGraphForTest()
        var prepared: AudioEngine.PreparedRacks?
        ae.prepareRacks([[InsertChain.InsertSpec(desc: lowpass, fresh: true)], [], [], []]) { prepared = $0 }
        pump(ae) { prepared != nil }                                    // Vorbereitung trotz hängendem Laden
        XCTAssertNotNil(prepared, "Vorbereitung unabhängig vom interaktiven Laden")
        var results: [InsertChain.Result?]?
        ae.commitRacks(try XCTUnwrap(prepared)) { results = $0 }
        ae.flushGraphForTest()
        hold.signal()                                                   // alter Auftrag endet zuletzt
        pump(ae) { results != nil && interactive != nil }
        XCTAssertNil(interactive?.slots, "interaktiver Auftrag überholt")
        guard case .active? = results?[0]?.slots?[0] else { return XCTFail("\(String(describing: results))") }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.count, 1)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.first, "AULowpass")
    }

    /// Überholte Vorbereitung: freigegeben, Commit danach bewirkt nichts.
    func test_discardedPreparation_commitsNothing() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        var prepared: AudioEngine.PreparedRacks?
        ae.prepareRacks([[InsertChain.InsertSpec(desc: delay, fresh: true)], [], [], []]) { prepared = $0 }
        pump(ae) { prepared != nil }
        let p = try XCTUnwrap(prepared)
        p.discard()
        var results: [InsertChain.Result?]?
        ae.commitRacks(p) { results = $0 }
        pump(ae) { results != nil }
        XCTAssertEqual(results?.compactMap { $0 }.count, 0)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }, [])
    }

    /// Ein vorhandener gleicher Effekt wird im Projektpfad frisch geladen
    /// (Zustand aus dem Projekt, nicht der laufende).
    func test_projectPath_loadsFresh_evenForSameComponent() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        var first: InsertChain.Result?
        ae.setInserts(channel: 0, [lowpass]) { first = $0 }
        pump(ae) { first != nil }
        let oldID = try XCTUnwrap(first?.editors[0]?.instance)
        let state = try lowpassState(cutoff: 333)
        let results = try XCTUnwrap(prepareAndCommit(ae, [[InsertChain.InsertSpec(desc: lowpass, state: state, fresh: true)], [], [], []]))
        let target = try XCTUnwrap(results[0]?.editors[0])
        XCTAssertNotEqual(target.instance, oldID, "neue Instanz")
        let cutoff = try XCTUnwrap(target.unit.parameterTree?.parameter(withAddress: AUParameterAddress(kLowPassParam_CutoffFrequency)))
        XCTAssertEqual(cutoff.value, 333, accuracy: 0.5)
    }

    /// Erster Ton nach der Übernahme klingt durch die Projektkette:
    /// Tiefpass 20 Hz gegen 20 kHz, Note über das Notenbuch erst nach
    /// der Bestätigung und Freigabe.
    func test_firstToneAfterCommit_goesThroughProjectChain() throws {
        func level(cutoff: Float) throws -> Float {
            let ae = AudioEngine(offlineRenderingFormat: format)
            let ledger = NoteLedger(output: ae)
            ledger.panicAndBlockStarts()
            let results = try XCTUnwrap(prepareAndCommit(ae, [[InsertChain.InsertSpec(desc: lowpass, state: try lowpassState(cutoff: cutoff), fresh: true)], [], [], []]))
            guard case .active? = results[0]?.slots?[0] else { XCTFail("\(results)"); return 0 }
            ledger.noteOn(NoteOwner(.midiVirtualDestination), channel: 0, note: 72, velocity: 110)
            XCTAssertEqual(ledger.count(source: .midiVirtualDestination), 0, "gesperrt bis zur Freigabe")
            ledger.unblockStarts()
            ledger.noteOn(NoteOwner(.midiVirtualDestination), channel: 0, note: 72, velocity: 110)
            return try rms(ae, seconds: 0.3)
        }
        let open = try level(cutoff: 20_000)
        let closed = try level(cutoff: 20)
        XCTAssertGreaterThan(open, 1e-3, "Ton klingt")
        XCTAssertLessThan(closed, open * 0.3, "Ton läuft durch den Projekt-Tiefpass")
    }

    // MARK: Modell

    /// Während des Commits: Bedienung gesperrt, alte Abschlüsse ändern
    /// nichts; danach der gemeldete Stand.
    func test_model_commitWindow_ignoresOldResults_andLocksEditing() throws {
        let host = ChannelStripModelTests.FakeHost()
        let model = ChannelStripModel(host: host, catalog: [])
        model.set(channel: 0, slot: 0, plugin: PluginEntry(name: "AUDelay", manufacturer: "Apple", description: delay))
        let old = try XCTUnwrap(host.calls.last)
        var racks = ProjectDocument.emptyRacks
        racks[0][1] = .init(type: lowpass.componentType, subType: lowpass.componentSubType,
                            manufacturer: lowpass.componentManufacturer, name: "AULowpass", version: 1, state: nil)
        model.beginProjectCommit(racks)
        let calls = host.calls.count
        model.set(channel: 0, slot: 2, plugin: PluginEntry(name: "AUDelay", manufacturer: "Apple", description: delay))
        model.retry(channel: 0)
        XCTAssertEqual(host.calls.count, calls, "gesperrt")
        old.done(InsertChain.Result(slots: [.active(name: "AUDelay"), .empty, .empty, .empty], error: nil, latency: 0))
        XCTAssertEqual(model.strips[0].slots[0].display, .empty, "alter Abschluss wirkt nicht")
        XCTAssertEqual(model.strips[0].slots[1].display, .loading)
        model.finishProjectCommit([InsertChain.Result(slots: [.empty, .active(name: "AULowpass"), .empty, .empty], error: nil, latency: 0), nil, nil, nil])
        XCTAssertEqual(model.strips[0].slots[1].display, .active(name: "AULowpass"))
        XCTAssertTrue(model.commitInFlight, "Bedienung bleibt bis nach den Quellen gesperrt (Codex 0173821 P1)")
        model.endProjectCommit()
        XCTAssertFalse(model.commitInFlight)
    }
}
