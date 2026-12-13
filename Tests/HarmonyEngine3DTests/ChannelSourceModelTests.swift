import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – R8-3d Quellwahl im Kanalzug-Fenster (Modell)

final class ChannelSourceModelTests: XCTestCase {

    final class LoadHost: InstrumentSourceHost {
        var pending: [(AudioComponentDescription, (Result<InstrumentBinding, InstrumentLoadError>) -> Void)] = []
        func makeInstrument(_ desc: AudioComponentDescription, state: Data?, deadline: TimeInterval,
                            completion: @escaping (Result<InstrumentBinding, InstrumentLoadError>) -> Void) {
            pending.append((desc, completion))
        }
    }

    final class SwitchHost: SourceSwitchHost {
        var muted: [Int] = []
        func muteChannel(_ channel: Int, done: @escaping () -> Void) { muted.append(channel); done() }
        var calls: [(Int, AudioEngine.SourceChoice, (InsertChain.Result?) -> Void)] = []
        func switchSource(channel: Int, to choice: AudioEngine.SourceChoice,
                          completion: @escaping (InsertChain.Result?) -> Void) { calls.append((channel, choice, completion)) }
    }

    final class Windows: PluginEditorWindows {
        var closed: [UInt64] = []
        func open(_ target: InsertChain.EditorTarget, title: String) {}
        func close(instance: UInt64) { closed.append(instance) }
    }

    static let impulse = PluginEntry(name: "Impuls", manufacturer: "Test", description: ImpulseInstrumentAU.desc)

    static func bindingOrNil() -> InstrumentBinding? { try? binding() }

    static func binding() throws -> InstrumentBinding {
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let sem = DispatchSemaphore(value: 0)
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; sem.signal() }
        sem.wait()
        return try XCTUnwrap(InstrumentBinding(unit: try XCTUnwrap(unit), clock: nil, sampleRate: 48_000))
    }

    private func make() -> (ChannelSourceModel, LoadHost, SwitchHost, NoteLedger, Windows) {
        let ledger = NoteLedger(output: SilentOutput())
        let planner = ScenePlanner(ledger: ledger, clock: FakePlanClock(current: 0), runsTimer: false, uptime: FakeUptime().now)
        let load = LoadHost(), sw = SwitchHost()
        let flow = SourceSwitchFlow(ledger: ledger, planner: planner, host: sw)
        let model = ChannelSourceModel(host: load, flow: flow, strips: nil, catalog: [Self.impulse])
        let windows = Windows()
        model.editors = windows
        return (model, load, sw, ledger, windows)
    }

    static let ok = InsertChain.Result(slots: [.empty, .empty, .empty, .empty], error: nil, latency: 0)

    func test_loadFailure_showsReason_noSwitch() {
        let (model, load, sw, ledger, _) = make()
        model.choose(channel: 0, plugin: Self.impulse)
        XCTAssertEqual(model.sources[0].display, .loading(name: "Impuls"))
        XCTAssertTrue(model.isBusy(0))
        load.pending[0].1(.failure(.init("kein Ausgang")))
        XCTAssertEqual(model.sources[0].display, .unavailable(reason: "kein Ausgang"))
        XCTAssertTrue(sw.calls.isEmpty)
        XCTAssertFalse(ledger.isChannelBlocked(0))
    }

    func test_overtakenLoad_isNeverSwitched() throws {
        let (model, load, sw, _, _) = make()
        model.choose(channel: 1, plugin: Self.impulse)                    // A
        model.choose(channel: 1, plugin: Self.impulse)                    // B (überholt A)
        let a = try Self.binding(), b = try Self.binding()
        load.pending[0].1(.success(a))
        XCTAssertTrue(sw.calls.isEmpty, "überholte Bindung nie eingebaut")
        load.pending[1].1(.success(b))
        XCTAssertEqual(sw.calls.count, 1)
        guard case .instrument(let got) = sw.calls[0].1 else { return XCTFail("Instrument erwartet") }
        XCTAssertTrue(got === b)
    }

    func test_activeThenBackToSynth_retiresEditorBeforeSwitch() throws {
        let (model, load, sw, ledger, windows) = make()
        model.choose(channel: 0, plugin: Self.impulse)
        load.pending[0].1(.success(try Self.binding()))
        XCTAssertTrue(ledger.isChannelBlocked(0), "Wechsel läuft: Kanal gesperrt")
        model.choose(channel: 0, plugin: nil)                             // während Wechsel: abgelehnt
        XCTAssertEqual(sw.calls.count, 1)
        sw.calls[0].2(Self.ok)
        XCTAssertEqual(model.sources[0].display, .active(name: "Impuls"))
        let editor = try XCTUnwrap(model.sources[0].editor)
        XCTAssertTrue(model.isConnected(instance: editor.instance))
        model.choose(channel: 0, plugin: nil)
        XCTAssertFalse(editor.liveness.isAlive, "vor dem Umbau entwertet")
        XCTAssertEqual(windows.closed, [editor.instance])
        XCTAssertNil(model.sources[0].editor)
        guard case .synth = sw.calls[1].1 else { return XCTFail("Synth erwartet") }
        sw.calls[1].2(Self.ok)
        XCTAssertEqual(model.sources[0].display, .synth)
    }

    func test_noSignalPath_andOvertaken_areShown() throws {
        let (model, load, sw, _, _) = make()
        model.choose(channel: 2, plugin: Self.impulse)
        load.pending[0].1(.success(try Self.binding()))
        var r = Self.ok
        r.noSignalPath = true
        sw.calls[0].2(r)
        guard case .unavailable = model.sources[2].display else { return XCTFail("\(model.sources[2].display)") }
        XCTAssertNil(model.sources[2].editor)
        model.choose(channel: 2, plugin: nil)
        sw.calls[1].2(nil)                                               // überholt
        XCTAssertEqual(model.sources[2].display, .unavailable(reason: AppLanguage.text("source.notswitched")))
    }

    /// CH3 (Akkordtöne am Stick) ist wählbar (Stephan 22.11.2026); nach
    /// dem Wechsel wird der Stick neu ausgewertet (`SourceSwitchFlow`).
    func test_chordToneChannel_selectable() throws {
        let (model, load, sw, _, _) = make()
        model.choose(channel: 3, plugin: Self.impulse)
        XCTAssertEqual(load.pending.count, 1)
        load.pending[0].1(.success(try Self.binding()))
        XCTAssertEqual(sw.calls.first?.0, 3)
        sw.calls[0].2(Self.ok)
        XCTAssertEqual(model.sources[3].display, .active(name: "Impuls"))
    }
}

final class SilentOutput: AudioOutput {
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {}
    func noteOff(channel: Int, note: UInt8) {}
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

// MARK: – Projekt (v3)

extension ChannelSourceModelTests {

    private func makeProject() -> (ChannelSourceModel, LoadHost, SwitchHost) {
        let ledger = NoteLedger(output: SilentOutput())
        let planner = ScenePlanner(ledger: ledger, clock: FakePlanClock(current: 0), runsTimer: false, uptime: FakeUptime().now)
        let load = LoadHost(), sw = SwitchHost()
        let flow = SourceSwitchFlow(ledger: ledger, planner: planner, host: sw)
        return (ChannelSourceModel(host: load, flow: flow, strips: nil, switcher: sw, catalog: [Self.impulse]), load, sw)
    }

    private static func slot(state: Data? = nil) -> ProjectDocument.InsertSlot {
        .init(type: ImpulseInstrumentAU.desc.componentType, subType: ImpulseInstrumentAU.desc.componentSubType,
              manufacturer: ImpulseInstrumentAU.desc.componentManufacturer, name: "Impuls", version: 1, state: state)
    }

    /// Offenen Wechsel eines Kanals abschließen.
    private func finish(_ sw: SwitchHost, channel c: Int, _ r: InsertChain.Result? = ChannelSourceModelTests.ok) {
        guard let i = sw.calls.firstIndex(where: { $0.0 == c }) else { return XCTFail("kein Wechsel für CH\(c)") }
        let call = sw.calls.remove(at: i)
        call.2(r)
    }

    private func choice(_ sw: SwitchHost, _ c: Int) -> AudioEngine.SourceChoice? { sw.calls.first { $0.0 == c }?.1 }

    /// Jeder Kanal wird ausdrücklich hergestellt (nie aus dem Modell
    /// geschlossen); `done` erst, wenn alle gemeldet haben.
    func test_applyProject_switchesEveryChannel_waitsForAll_restoresState() throws {
        let (model, load, sw) = makeProject()
        var doc = ProjectDocument.emptySources
        let state = try PropertyListSerialization.data(fromPropertyList: ["k": "v"], format: .binary, options: 0)
        doc[1] = Self.slot(state: state)
        var done = false
        model.applyProject(doc) { done = true }
        XCTAssertTrue(model.projectInFlight)
        XCTAssertEqual(Set(sw.calls.map(\.0)), [0, 2, 3], "Synth-Kanäle ausdrücklich gewechselt")
        for c in [0, 2, 3] { guard case .synth = choice(sw, c) else { return XCTFail("CH\(c) Synth") } }
        finish(sw, channel: 0); finish(sw, channel: 2)
        XCTAssertFalse(done)
        load.pending[0].1(.success(try Self.binding()))
        XCTAssertFalse(done, "CH1 wartet auf den Wechsel")
        finish(sw, channel: 1)
        XCTAssertFalse(done, "CH3 offen")
        finish(sw, channel: 3)
        XCTAssertTrue(done)
        XCTAssertFalse(model.projectInFlight)
        XCTAssertEqual(model.sources[1].display, .active(name: "Impuls"))
        XCTAssertEqual(model.sources[1].stored?.state, state, "Bytes des Dokuments gehalten")
        XCTAssertEqual(model.sources[0].display, .synth)
        XCTAssertTrue(sw.muted.isEmpty)
    }

    /// Codex 0173821 P1: kein Editor (z. B. nach abgelehnter Kante) heißt
    /// nicht „Synth läuft“ — der Synth-Kanal wird trotzdem gewechselt.
    func test_applyProject_withoutEditor_stillSwitches() throws {
        let (model, load, sw) = makeProject()
        model.choose(channel: 0, plugin: Self.impulse)
        load.pending[0].1(.success(try Self.binding()))
        var noPath = Self.ok
        noPath.noSignalPath = true
        finish(sw, channel: 0, noPath)                                   // Instrument eingebaut, Kante abgelehnt
        XCTAssertNil(model.sources[0].editor)
        model.applyProject(ProjectDocument.emptySources) {}
        guard case .synth = choice(sw, 0) else { return XCTFail("CH0 muss ausdrücklich zum Synth") }
    }

    /// Ladefehler: Synth wird eingesetzt; Wunsch bleibt sichtbar „nicht verfügbar“.
    func test_applyProject_loadFailure_fallsBackToSynth() throws {
        let (model, load, sw) = makeProject()
        var doc = ProjectDocument.emptySources
        doc[2] = Self.slot()
        var done = false
        model.applyProject(doc) { done = true }
        for c in [0, 1, 3] { finish(sw, channel: c) }
        load.pending[0].1(.failure(.init("nicht installiert")))
        guard case .synth = choice(sw, 2) else { return XCTFail("Rückfall auf den Synth") }
        finish(sw, channel: 2)
        XCTAssertTrue(done)
        guard case .unavailable(let r) = model.sources[2].display else { return XCTFail("\(model.sources[2].display)") }
        XCTAssertTrue(r.contains("nicht installiert"))
        XCTAssertNotNil(model.sources[2].plugin, "Wunsch bleibt fürs Sichern")
        XCTAssertNil(model.sources[2].editor)
        XCTAssertTrue(sw.muted.isEmpty)
    }

    /// Kein bestätigter Stand (kein Signalweg / nicht übernommen): stumm,
    /// bevor `done` freigibt (Codex 0173821 P1).
    func test_applyProject_unconfirmedSwitch_mutesBeforeRelease() throws {
        let (model, load, sw) = makeProject()
        var doc = ProjectDocument.emptySources
        doc[1] = Self.slot()
        var done = false
        model.applyProject(doc) { done = true }
        var noPath = Self.ok
        noPath.noSignalPath = true
        finish(sw, channel: 0, noPath)
        finish(sw, channel: 2, nil)
        finish(sw, channel: 3)
        load.pending[0].1(.success(try Self.binding()))
        finish(sw, channel: 1, noPath)
        XCTAssertTrue(done)
        XCTAssertEqual(sw.muted.sorted(), [0, 1, 2])
        guard case .unavailable = model.sources[1].display else { return XCTFail("\(model.sources[1].display)") }
        XCTAssertNil(model.sources[1].editor)
    }

    /// Sichern: lebendige Instanz → frischer Zustand; sonst eigene Bytes; Hinweis ohne Zustand.
    func test_sourceDocument_freshOrStored() throws {
        let (model, load, sw) = makeProject()
        model.choose(channel: 0, plugin: Self.impulse)
        load.pending[0].1(.success(try Self.binding()))
        sw.calls[0].2(Self.ok)
        let fresh = try PropertyListSerialization.data(fromPropertyList: ["neu": 1], format: .binary, options: 0)
        model.captureStateForTest = { _ in fresh }
        var (doc, notes) = model.sourceDocument()
        XCTAssertEqual(doc[0]?.state, fresh)
        XCTAssertEqual(doc[0]?.type, ProjectDocument.instrumentType)
        XCTAssertTrue(notes.isEmpty)
        model.captureStateForTest = { _ in nil }
        (doc, notes) = model.sourceDocument()
        XCTAssertNil(doc[0]?.state)
        XCTAssertEqual(notes.count, 1, "nicht lesbar gemeldet")
        XCTAssertNoThrow(try ProjectDocument.validate(ProjectDocument.emptyRacks, sources: doc))
    }

    func test_choose_blockedDuringProject() {
        let (model, load, sw) = makeProject()
        var doc = ProjectDocument.emptySources
        doc[0] = Self.slot()
        model.applyProject(doc) {}
        XCTAssertEqual(load.pending.count, 1, "Übernahme lädt CH0")
        XCTAssertTrue(model.projectInFlight)
        model.choose(channel: 1, plugin: Self.impulse)
        XCTAssertEqual(load.pending.count, 1, "keine Wahl während der Übernahme")
        withExtendedLifetime(sw) {}
    }
}
