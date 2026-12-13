import XCTest
import AVFoundation
import AudioToolbox
@testable import HarmonyEngine3D

// MARK: – R8-3c Übernahme-Ablauf (ProjectCommitFlow, Codex 9cb306b)
//
// Der Ablauf ist derselbe, den `AppModel.openProject`/`newProject` nutzen;
// nur das Schreiben in AppSettings (Projektwerte) bleibt außen vor.

final class ProjectCommitFlowTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private static let explore = WorldRuntime.Request(requested: false, mapName: "", layer: "", isExternal: false)
    private let lowpass = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                    componentSubType: kAudioUnitSubType_LowPassFilter,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple,
                                                    componentFlags: 0, componentFlagsMask: 0)

    private final class StepClock: PlanClock, @unchecked Sendable {
        var current: Int64 = 0
        func now() -> PlanNow? { PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: nil) }
    }

    /// Steuerseite, deren Bestätigung der Test selbst gibt.
    private final class HeldHost: ProjectRackHost {
        var prepareDone: [(AudioEngine.PreparedRacks) -> Void] = []
        var commitDone: [([InsertChain.Result?]) -> Void] = []
        var discarded = 0
        func prepareRacks(_ specs: [[InsertChain.InsertSpec?]], deadline: TimeInterval,
                          completion: @escaping (AudioEngine.PreparedRacks) -> Void) {
            prepareDone.append(completion)
        }
        func commitRacks(_ racks: AudioEngine.PreparedRacks, completion: @escaping ([InsertChain.Result?]) -> Void) {
            commitDone.append(completion)
        }
    }

    private struct Rig {
        let ledger: NoteLedger
        let planner: ScenePlanner
        let fc = FlightController()
        let tm = TargetingOverlayModel()
        var world: WorldRuntime
    }

    private func rig(output: AudioOutput) -> Rig {
        let ledger = NoteLedger(output: output)
        let planner = ScenePlanner(ledger: ledger, clock: StepClock(), runsTimer: false)
        let fc = FlightController()
        let w = WorldRuntime(request: Self.explore, networkIndex: 0, flightController: fc,
                             ledger: ledger, planner: planner, config: AppModel.outputConfig)
        w.coordinator.activate()
        return Rig(ledger: ledger, planner: planner, world: w)
    }

    /// Wie `AppModel.commitProject`: Stufe und Aktivierung über WorldRuntime.
    @discardableResult
    private func open(_ flow: ProjectCommitFlow, _ r: Rig, racks: [[ProjectDocument.InsertSlot?]],
                      onActivate: @escaping (WorldRuntime) -> Void, onPublish: @escaping () -> Void) -> Bool {
        flow.begin(racks: racks,
                   stage: { panic in
                       WorldRuntime.stage(r.world, panic: panic, applySettings: {}, build: {
                           WorldRuntime(request: Self.explore, networkIndex: 0, flightController: r.fc,
                                        ledger: r.ledger, planner: r.planner, config: AppModel.outputConfig)
                       })
                   },
                   activate: { new in
                       WorldRuntime.activate(new, flightController: r.fc, targetingModel: r.tm)
                       onActivate(new)
                   },
                   publish: onPublish)
    }

    private func slot(_ state: Data?) -> ProjectDocument.InsertSlot {
        .init(type: lowpass.componentType, subType: lowpass.componentSubType, manufacturer: lowpass.componentManufacturer,
              name: "AULowpass", version: 1, state: state)
    }

    /// P1 Wächter: ohne Bestätigung bleibt alles gesperrt (Starts, Welt,
    /// Veröffentlichen, Bedienung, zweites Öffnen); die späte Bestätigung
    /// schließt genau einmal ab.
    func test_stalledAck_releasesNothing_lateAckCompletesOnce() throws {
        let spy = SpyOutput()
        let r = rig(output: spy)
        let host = HeldHost()
        let strips = ChannelStripModel(host: ChannelStripModelTests.FakeHost(), catalog: [])
        let flow = ProjectCommitFlow(ledger: r.ledger, planner: r.planner, host: host, strips: strips)
        flow.stallTimeout = 0.05
        var stalled = 0, activated = 0, published = 0
        flow.onStalled = { stalled += 1 }
        var racks = ProjectDocument.emptyRacks
        racks[0][0] = slot(nil)
        XCTAssertTrue(open(flow, r, racks: racks, onActivate: { _ in activated += 1 }, onPublish: { published += 1 }))
        try XCTUnwrap(host.prepareDone.first)(AudioEngine.PreparedRacks([[], [], [], []]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(stalled, 1, "Wächter meldet")
        XCTAssertTrue(r.ledger.areStartsBlocked, "Sperre bleibt")
        XCTAssertEqual(activated, 0); XCTAssertEqual(published, 0)
        XCTAssertTrue(flow.inFlight)
        XCTAssertTrue(strips.commitInFlight, "Bedienung gesperrt")
        XCTAssertTrue(strips.commitStalled, "Wartezustand sichtbar")
        XCTAssertTrue(strips.strips.allSatisfy { $0.error == nil }, "kein Kanalfehler")
        XCTAssertFalse(open(flow, r, racks: racks, onActivate: { _ in }, onPublish: {}), "zweites Öffnen abgewiesen")
        r.ledger.noteOn(NoteOwner(.midiExternalSource), channel: 1, note: 40, velocity: 90)
        r.ledger.noteOn(NoteOwner(.gamepad), channel: 3, note: 64, velocity: 90)
        XCTAssertFalse(spy.log.contains { $0.hasPrefix("on") }, "MIDI und CH3 gesperrt")
        // Späte Bestätigung.
        try XCTUnwrap(host.commitDone.first)([nil, nil, nil, nil])
        XCTAssertFalse(r.ledger.areStartsBlocked)
        XCTAssertEqual(activated, 1); XCTAssertEqual(published, 1)
        XCTAssertFalse(strips.commitInFlight)
        XCTAssertFalse(strips.commitStalled, "Wartezustand zurückgesetzt, auch für Kanäle ohne Ergebnis")
        try XCTUnwrap(host.commitDone.first)([nil, nil, nil, nil])             // doppelt zugestellt
        XCTAssertEqual(activated, 1, "genau einmal")
    }

    /// Ohne Audio-Host (MIDI-Ausgang): ein MIDI-Anschlag aus einer anderen
    /// Queue zwischen Panic und Aktivierung schlägt nicht an; danach frei
    /// (Codex 87bc683 P2).
    func test_noHost_midiDuringStage_blocked() {
        let spy = SpyOutput()
        let r = rig(output: spy)
        let flow = ProjectCommitFlow(ledger: r.ledger, planner: r.planner, host: nil, strips: nil)
        let before = r.ledger.panicCount
        flow.begin(racks: ProjectDocument.emptyRacks,
                   stage: { panic in
                       let new = WorldRuntime.stage(r.world, panic: panic, applySettings: {}, build: {
                           WorldRuntime(request: Self.explore, networkIndex: 0, flightController: r.fc,
                                        ledger: r.ledger, planner: r.planner, config: AppModel.outputConfig)
                       })
                       // CoreMIDI-Rückruf mitten im Aufbau.
                       DispatchQueue.global().sync {
                           r.ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: 61, velocity: 100)
                       }
                       return new
                   },
                   activate: { new in WorldRuntime.activate(new, flightController: r.fc, targetingModel: r.tm) },
                   publish: {})
        XCTAssertEqual(r.ledger.panicCount, before + 1)
        XCTAssertFalse(spy.log.contains("on 0:61"), "kein Anschlag im Fenster")
        XCTAssertEqual(r.ledger.count(source: .midiExternalSource), 0)
        XCTAssertFalse(r.ledger.areStartsBlocked)
        r.ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: 62, velocity: 100)
        XCTAssertTrue(spy.log.contains("on 0:62"), "danach frei")
    }

    /// Schnell nacheinander geöffnet: nur das jüngste Projekt übernimmt.
    func test_supersededOpen_onlyNewestCommits() throws {
        let r = rig(output: SpyOutput())
        let host = HeldHost()
        let flow = ProjectCommitFlow(ledger: r.ledger, planner: r.planner, host: host, strips: nil)
        var published: [String] = []
        open(flow, r, racks: ProjectDocument.emptyRacks, onActivate: { _ in }, onPublish: { published.append("A") })
        open(flow, r, racks: ProjectDocument.emptyRacks, onActivate: { _ in }, onPublish: { published.append("B") })
        let a = AudioEngine.PreparedRacks([[], [], [], []])
        host.prepareDone[0](a)                                           // A kommt an, ist überholt
        XCTAssertEqual(host.commitDone.count, 0, "A übernimmt nicht")
        host.prepareDone[1](AudioEngine.PreparedRacks([[], [], [], []]))
        host.commitDone[0]([nil, nil, nil, nil])
        XCTAssertEqual(published, ["B"])
    }

    /// Gebündelte Gegenprobe mit echter Engine: Effekt einstellen, über
    /// Datei sichern, live verstellen, Projekt öffnen — während der
    /// Übernahme spielt nichts (Szene, MIDI, CH3) und ein weiterer Rack-
    /// Auftrag wird abgewiesen; der erste Ton danach klingt durch den
    /// **gesicherten** Zustand.
    func test_saveFileOpen_firstToneThroughSavedState() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let r = rig(output: ae)
        let strips = ChannelStripModel(host: ae, catalog: [])
        let flow = ProjectCommitFlow(ledger: r.ledger, planner: r.planner, host: ae, strips: strips)
        strips.set(channel: 0, slot: 0, plugin: PluginEntry(name: "AULowpass", manufacturer: "Apple", description: lowpass))
        pump(ae) { strips.strips[0].slots[0].editor != nil }
        let cutoff = try XCTUnwrap(strips.strips[0].slots[0].editor?.unit.parameterTree?
            .parameter(withAddress: AUParameterAddress(kLowPassParam_CutoffFrequency)))
        cutoff.value = 20                                                // gesicherter Stand: zu
        // Sichern wie `saveProject`: Dokument, Schreiben, danach übernehmen.
        var doc = ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: 0)))
        let saved = strips.rackDocument()
        doc.inserts = saved.racks
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("F.he3d")
        try doc.write(to: url, mode: .createNew)
        strips.adoptSaved(saved.racks)
        cutoff.value = 20_000                                            // live: offen
        r.ledger.noteOn(NoteOwner(.midiVirtualDestination), channel: 0, note: 72, velocity: 110)
        let openLevel = try rms(ae, seconds: 0.3)
        r.ledger.panic()
        // Raumanteil (umgeht die Kette) ausklingen lassen, sonst misst er mit.
        _ = try rms(ae, seconds: 6)
        let silence = try rms(ae, seconds: 0.3)
        XCTAssertLessThan(silence, openLevel * 0.05, "ausgeklungen")
        // Öffnen über die Datei.
        let read = try ProjectDocument.read(from: url)
        var activated: WorldRuntime?
        XCTAssertTrue(open(flow, r, racks: read.inserts, onActivate: { activated = $0 }, onPublish: {}))
        pump(ae) { flow.inFlight }                                       // Vorbereitung fertig, Übernahme läuft
        XCTAssertTrue(flow.inFlight)
        // Lücke: weiterer Rack-Auftrag, MIDI, CH3, Szene der neuen Welt (noch nicht aktiv).
        let calls = strips.strips[1].slots[0].plugin
        strips.set(channel: 1, slot: 0, plugin: PluginEntry(name: "AULowpass", manufacturer: "Apple", description: lowpass))
        XCTAssertEqual(strips.strips[1].slots[0].plugin?.name, calls?.name, "Rack-Auftrag abgewiesen")
        r.ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: 60, velocity: 110)
        r.ledger.noteOn(NoteOwner(.gamepad), channel: 3, note: 64, velocity: 110)
        XCTAssertEqual(r.ledger.count(source: .midiExternalSource) + r.ledger.count(source: .gamepad), 0)
        pump(ae) { !flow.inFlight }
        XCTAssertNotNil(activated, "aktiv erst nach Bestätigung")
        XCTAssertFalse(r.ledger.areStartsBlocked)
        let restored = try XCTUnwrap(strips.strips[0].slots[0].editor?.unit.parameterTree?
            .parameter(withAddress: AUParameterAddress(kLowPassParam_CutoffFrequency)))
        XCTAssertEqual(restored.value, 20, accuracy: 0.5, "gesicherter Zustand, nicht der live verstellte")
        r.ledger.noteOn(NoteOwner(.midiVirtualDestination), channel: 0, note: 72, velocity: 110)
        let closedLevel = try rms(ae, seconds: 0.3)
        XCTAssertGreaterThan(openLevel, 1e-3)
        XCTAssertLessThan(closedLevel, openLevel * 0.3, "erster Ton durch den Projekt-Tiefpass")
        activated?.coordinator.deactivate()
    }

    // MARK: Hilfen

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
}

/// Protokollierender Ausgang (Starts erkennbar).
private final class SpyOutput: AudioOutput, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var log: [String] { lock.lock(); defer { lock.unlock() }; return entries }
    private func add(_ s: String) { lock.lock(); entries.append(s); lock.unlock() }
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) { add("on \(channel):\(note)") }
    func noteOff(channel: Int, note: UInt8) { add("off \(channel):\(note)") }
    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant, strike: UInt32,
                        holdSeconds: Double, replacing: UInt32) { add("onAt \(channel):\(note)") }
    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) { add("offAt \(channel):\(note)") }
    func panic(heldNotes: [NoteKey]) { add("panic") }
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

extension ProjectCommitFlowTests {

    /// R8-3d: Quellen nach den Racks, Freigabe erst danach — bis die
    /// Quellen gemeldet haben, bleiben Starts gesperrt und die Welt inaktiv;
    /// die Quellen des Dokuments kommen an.
    func test_sourcesApplied_beforeRelease() throws {
        let r = rig(output: SpyOutput())
        let host = HeldHost()
        let flow = ProjectCommitFlow(ledger: r.ledger, planner: r.planner, host: host, strips: nil)
        var got: [ProjectDocument.InsertSlot?]?
        var sourcesDone: (() -> Void)?
        flow.applySources = { doc, done in got = doc; sourcesDone = done }
        var activated = 0
        var doc = ProjectDocument.emptySources
        doc[1] = .init(type: ProjectDocument.instrumentType, subType: 1, manufacturer: 2, name: "Piano", version: 1, state: nil)
        XCTAssertTrue(flow.begin(racks: ProjectDocument.emptyRacks, sources: doc,
                                 stage: { panic in
                                     WorldRuntime.stage(r.world, panic: panic, applySettings: {}, build: {
                                         WorldRuntime(request: Self.explore, networkIndex: 0, flightController: r.fc,
                                                      ledger: r.ledger, planner: r.planner, config: AppModel.outputConfig)
                                     })
                                 },
                                 activate: { new in
                                     WorldRuntime.activate(new, flightController: r.fc, targetingModel: r.tm)
                                     activated += 1
                                 },
                                 publish: {}))
        try XCTUnwrap(host.prepareDone.first)(AudioEngine.PreparedRacks([[], [], [], []]))
        XCTAssertNil(got, "Quellen erst nach der Rack-Bestätigung")
        try XCTUnwrap(host.commitDone.first)([nil, nil, nil, nil])
        XCTAssertEqual(got, doc)
        XCTAssertTrue(r.ledger.areStartsBlocked, "Quellen laufen: Sperre bleibt")
        XCTAssertEqual(activated, 0)
        XCTAssertTrue(flow.inFlight)
        try XCTUnwrap(sourcesDone)()
        XCTAssertFalse(r.ledger.areStartsBlocked)
        XCTAssertEqual(activated, 1)
        XCTAssertFalse(flow.inFlight)
    }

    /// P2 (Codex 0173821): angenommene Öffnung sperrt den Quellwechsel schon
    /// während der Rack-Vorbereitung — und geht danach weiter.
    func test_preparingOpen_blocksSourceSwitch_andProceeds() throws {
        let r = rig(output: SpyOutput())
        let host = HeldHost()
        let flow = ProjectCommitFlow(ledger: r.ledger, planner: r.planner, host: host, strips: nil)
        let sw = SourceSwitchFlowTestHost()
        let sources = SourceSwitchFlow(ledger: r.ledger, planner: r.planner, host: sw)
        sources.projectBusy = { flow.isBusy }
        flow.sourceBusy = { sources.anyInFlight }
        var activated = 0
        XCTAssertTrue(flow.begin(racks: ProjectDocument.emptyRacks,
                                 stage: { panic in
                                     WorldRuntime.stage(r.world, panic: panic, applySettings: {}, build: {
                                         WorldRuntime(request: Self.explore, networkIndex: 0, flightController: r.fc,
                                                      ledger: r.ledger, planner: r.planner, config: AppModel.outputConfig)
                                     })
                                 },
                                 activate: { new in
                                     WorldRuntime.activate(new, flightController: r.fc, targetingModel: r.tm)
                                     activated += 1
                                 }, publish: {}))
        XCTAssertTrue(flow.isBusy)
        XCTAssertFalse(sources.switchSource(channel: 0, to: .synth), "kein Wechsel während der Vorbereitung")
        try XCTUnwrap(host.prepareDone.first)(AudioEngine.PreparedRacks([[], [], [], []]))
        XCTAssertTrue(flow.inFlight, "Öffnung läuft weiter")
        try XCTUnwrap(host.commitDone.first)([nil, nil, nil, nil])
        XCTAssertEqual(activated, 1)
        XCTAssertFalse(flow.isBusy)
    }

    /// Codex 0173821 (Abnahme): Produktgraph mit alter und neuer
    /// Instrumentquelle, fehlendem AU, Insert-Konkurrenz und gemessenem
    /// erstem Anschlag nach der Freigabe.
    func test_productGraph_projectSources_firstNoteThroughRightSource() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let r = rig(output: ae)
        let strips = ChannelStripModel(host: ae, catalog: [])
        let flow = ProjectCommitFlow(ledger: r.ledger, planner: r.planner, host: ae, strips: strips)
        let switchFlow = SourceSwitchFlow(ledger: r.ledger, planner: r.planner, host: ae)
        switchFlow.projectBusy = { flow.isBusy }
        flow.sourceBusy = { switchFlow.anyInFlight }
        _ = ImpulseInstrumentAU.registered
        let impulse = PluginEntry(name: "Impuls", manufacturer: "Test", description: ImpulseInstrumentAU.desc)
        let model = ChannelSourceModel(host: ae, flow: switchFlow, strips: strips, switcher: ae, catalog: [impulse])
        flow.applySources = { doc, done in model.applyProject(doc, done: done) }
        pump(ae, seconds: 0.05) { false }
        // Altes Projekt: CH0 spielt Instrument A.
        model.choose(channel: 0, plugin: impulse)
        pump(ae) { model.sources[0].display == .active(name: "Impuls") }
        let auA = try XCTUnwrap(model.sources[0].editor?.unit as? ImpulseInstrumentAU)
        // Neues Projekt: CH0 Synth, CH1 Instrument B, CH2 fehlendes Instrument.
        var doc = ProjectDocument.emptySources
        doc[1] = .init(type: ImpulseInstrumentAU.desc.componentType, subType: ImpulseInstrumentAU.desc.componentSubType,
                       manufacturer: ImpulseInstrumentAU.desc.componentManufacturer, name: "Impuls", version: 1, state: nil)
        doc[2] = .init(type: ProjectDocument.instrumentType, subType: 0x6E6F_6E65, manufacturer: 0x6E6F_6E65,
                       name: "Fehlt", version: 1, state: nil)
        var activated = 0
        XCTAssertTrue(flow.begin(racks: ProjectDocument.emptyRacks, sources: doc,
                                 stage: { panic in
                                     WorldRuntime.stage(r.world, panic: panic, applySettings: {}, build: {
                                         WorldRuntime(request: Self.explore, networkIndex: 0, flightController: r.fc,
                                                      ledger: r.ledger, planner: r.planner, config: AppModel.outputConfig)
                                     })
                                 },
                                 activate: { new in
                                     WorldRuntime.activate(new, flightController: r.fc, targetingModel: r.tm)
                                     activated += 1
                                 }, publish: {}))
        XCTAssertFalse(switchFlow.switchSource(channel: 3, to: .synth), "kein Quellwechsel während der Öffnung")
        pump(ae) { model.projectInFlight }                               // Schritt 4 läuft
        let before = strips.strips[0].slots[0].plugin
        strips.set(channel: 0, slot: 0, plugin: PluginEntry(name: "AULowpass", manufacturer: "Apple", description: lowpass))
        XCTAssertEqual(strips.strips[0].slots[0].plugin, before, "Insert-Auftrag in Schritt 4 abgewiesen")
        XCTAssertTrue(r.ledger.areStartsBlocked)
        pump(ae) { activated == 1 }
        XCTAssertEqual(activated, 1)
        XCTAssertFalse(r.ledger.areStartsBlocked)
        // Quellen wie im Dokument.
        XCTAssertTrue(ae.routes.route(0)?.target is SynthNode, "CH0: altes Instrument bleibt nicht")
        XCTAssertTrue(ae.routes.route(1)?.target is InstrumentBinding)
        XCTAssertTrue(ae.routes.route(2)?.target is SynthNode, "CH2: fehlendes Instrument → Synth")
        guard case .unavailable = model.sources[2].display else { return XCTFail("\(model.sources[2].display)") }
        let auB = try XCTUnwrap(model.sources[1].editor?.unit as? ImpulseInstrumentAU)
        XCTAssertFalse(auA === auB)
        // Erster Anschlag nach der Freigabe.
        let aBefore = auA.log.messages
        r.ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: 60, velocity: 110)
        r.ledger.noteOn(NoteOwner(.midiExternalSource), channel: 1, note: 48, velocity: 110)
        pump(ae, seconds: 0.1) { false }
        XCTAssertEqual(ae.synthSilentForTest(channel: 0), false, "CH0 klingt im Synth")
        XCTAssertEqual(auA.log.messages, aBefore, "altes Instrument bekommt nichts")
        XCTAssertTrue(auB.log.messages.contains("on48"), "CH1 im neuen Instrument")
        XCTAssertFalse(ae.isMutedForTest(channel: 0)); XCTAssertFalse(ae.isMutedForTest(channel: 1))
    }
}

private final class SourceSwitchFlowTestHost: SourceSwitchHost {
    func switchSource(channel: Int, to choice: AudioEngine.SourceChoice, completion: @escaping (InsertChain.Result?) -> Void) {}
    func muteChannel(_ channel: Int, done: @escaping () -> Void) { done() }
}
