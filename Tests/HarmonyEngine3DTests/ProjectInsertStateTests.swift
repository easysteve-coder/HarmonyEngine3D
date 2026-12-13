import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – R8-3c-2 Zustand sichern/wiederherstellen

final class ProjectInsertStateTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private static func desc(_ sub: OSType) -> AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: sub,
                                  componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    }
    private let delay = desc(kAudioUnitSubType_Delay)
    private let eq = desc(kAudioUnitSubType_NBandEQ)

    private func state(_ dict: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    }
    private func docSlot(_ d: AudioComponentDescription, _ name: String, _ state: Data?) -> ProjectDocument.InsertSlot {
        .init(type: d.componentType, subType: d.componentSubType, manufacturer: d.componentManufacturer,
              name: name, version: 1, state: state)
    }

    /// Letzter Auftrag für einen Kanal (setRacks reicht alle vier ein).
    private func last(_ host: ChannelStripModelTests.FakeHost, _ ch: Int)
        -> (specs: [InsertChain.InsertSpec?], done: (InsertChain.Result) -> Void)? {
        guard let i = host.calls.lastIndex(where: { $0.channel == ch }) else { return nil }
        return (host.specs[i], host.calls[i].done)
    }

    private func settle(_ ae: AudioEngine, _ cond: () -> Bool) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while !cond(), Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }

    /// Ohne Audio-Host (MIDI-Ausgang): Racks bleiben Dokumentdaten, Bytes unverändert.
    func test_noHost_keepsAllBytes() throws {
        let model = ChannelStripModel(host: nil)
        var racks = ProjectDocument.emptyRacks
        racks[0][0] = docSlot(delay, "AUDelay", try state(["a": 1]))
        racks[3][2] = docSlot(eq, "AUNBandEQ", try state(["b": Data([9, 9])]))
        model.setRacks(racks)
        XCTAssertEqual(model.rackDocument().racks, racks)
        XCTAssertEqual(model.strips[3].slots[2].display, .unavailable(reason: AppLanguage.text("strips.unavailable.short")))
    }

    /// Codex: A bleibt nach gescheitertem Ersatz verbunden, B ist Wunsch →
    /// B-Bytes werden gesichert, nicht As Zustand.
    func test_wishDiffersFromConnected_keepsWishBytes() throws {
        let host = ChannelStripModelTests.FakeHost()
        let model = ChannelStripModel(host: host, catalog: [])
        var racks = ProjectDocument.emptyRacks
        let bBytes = try state(["b": "eigen"])
        racks[0][0] = docSlot(eq, "AUNBandEQ", bBytes)                     // Wunsch B mit Bytes
        model.setRacks(racks)
        XCTAssertEqual(last(host, 0)?.specs[0]?.state, bBytes, "B-Bytes zum Laden mitgegeben")
        var result = InsertChain.Result(slots: [.active(name: "AUDelay"), .empty, .empty, .empty],
                                        error: "Verbindung abgelehnt – vorherige Kette bleibt", latency: 0)
        let aUnit = AVAudioUnitEQ()                                        // steht für A
        result.editors[0] = InsertChain.EditorTarget(instance: 77, component: delay, owner: PluginHandle(aUnit), liveness: .init())
        last(host, 0)?.done(result)
        let saved = try XCTUnwrap(model.rackDocument().racks[0][0])
        XCTAssertEqual(saved.subType, eq.componentSubType)
        XCTAssertEqual(saved.state, bBytes, "nicht As Zustand unter Bs Kennung")
        XCTAssertTrue(model.saveNotes.isEmpty)
    }

    /// Neuer Wunsch ohne eigene Bytes: ohne Zustand gesichert, mit Hinweis;
    /// Wechsel der Komponente verwirft alte Bytes.
    func test_changedPlugin_dropsOldBytes_andNotes() throws {
        let host = ChannelStripModelTests.FakeHost()
        let model = ChannelStripModel(host: host, catalog: [])
        var racks = ProjectDocument.emptyRacks
        racks[1][0] = docSlot(delay, "AUDelay", try state(["a": 1]))
        model.setRacks(racks)
        model.set(channel: 1, slot: 0, plugin: PluginEntry(name: "AUNBandEQ", manufacturer: "Apple", description: eq))
        XCTAssertNil(last(host, 1)?.specs[0]?.state, "Delay-Bytes nicht an den EQ")
        let saved = try XCTUnwrap(model.rackDocument().racks[1][0])
        XCTAssertEqual(saved.subType, eq.componentSubType)
        XCTAssertNil(saved.state)
        XCTAssertEqual(model.saveNotes.count, 1)
    }

    /// Echter Rundlauf: Parameter im AUDelay ändern, sichern, in einer
    /// zweiten Engine wiederherstellen.
    func test_realStateRoundTrip_restoresParameter() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        ae.withInsertChainForTest(0) { $0.fadeDeadline = 1 }
        let model = ChannelStripModel(host: ae, catalog: [])
        model.set(channel: 0, slot: 0, plugin: PluginEntry(name: "AUDelay", manufacturer: "Apple", description: delay))
        settle(ae) { model.strips[0].slots[0].editor != nil }
        let target = try XCTUnwrap(model.strips[0].slots[0].editor)
        let param = try XCTUnwrap(target.unit.parameterTree?.allParameters.first { $0.flags.contains(.flag_IsWritable) })
        let wanted = param.minValue + (param.maxValue - param.minValue) * 0.37
        param.value = wanted
        let racks = model.rackDocument().racks
        XCTAssertNotNil(racks[0][0]?.state)
        // Rundlauf über den Codec.
        var doc = ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: 0)))
        doc.inserts = racks
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("S.he3d")
        try doc.write(to: url)
        let back = try ProjectDocument.read(from: url)
        // Zweite Engine.
        let ae2 = AudioEngine(offlineRenderingFormat: format)
        ae2.withInsertChainForTest(0) { $0.fadeDeadline = 1 }
        let model2 = ChannelStripModel(host: ae2, catalog: [])
        model2.setRacks(back.inserts)
        settle(ae2) { model2.strips[0].slots[0].editor != nil }
        let restored = try XCTUnwrap(model2.strips[0].slots[0].editor?.unit.parameterTree?.parameter(withAddress: param.address))
        XCTAssertEqual(restored.value, wanted, accuracy: 1e-4)
    }

    /// Verbundener Wunsch: kein Zustand mitgegeben (Kette behält die Instanz).
    func test_connectedSlot_getsNoStateOnResubmit() throws {
        let host = ChannelStripModelTests.FakeHost()
        let model = ChannelStripModel(host: host, catalog: [])
        var racks = ProjectDocument.emptyRacks
        racks[0][0] = docSlot(delay, "AUDelay", try state(["a": 1]))
        model.setRacks(racks)
        var result = InsertChain.Result(slots: [.active(name: "AUDelay"), .empty, .empty, .empty], error: nil, latency: 0)
        result.editors[0] = InsertChain.EditorTarget(instance: 5, component: delay, owner: PluginHandle(AVAudioUnitEQ()), liveness: .init())
        last(host, 0)?.done(result)
        model.retry(channel: 0)
        XCTAssertNil(last(host, 0)?.specs[0]?.state)
    }

    // Codex 9cb306b P2: Sichern ändert den Zwischenspeicher erst nach Erfolg.

    private func connectedModel(stored: Data?) throws -> (ChannelStripModel, ChannelStripModelTests.FakeHost) {
        let host = ChannelStripModelTests.FakeHost()
        let model = ChannelStripModel(host: host, catalog: [])
        var racks = ProjectDocument.emptyRacks
        racks[0][0] = docSlot(delay, "AUDelay", stored)
        model.setRacks(racks)
        var result = InsertChain.Result(slots: [.active(name: "AUDelay"), .empty, .empty, .empty], error: nil, latency: 0)
        result.editors[0] = InsertChain.EditorTarget(instance: 9, component: delay, owner: PluginHandle(AVAudioUnitEQ()), liveness: .init())
        last(host, 0)?.done(result)
        return (model, host)
    }

    func test_oversizedLiveState_keepsLastSavedBytes_withNote() throws {
        let good = try state(["ok": 1])
        let (model, _) = try connectedModel(stored: good)
        let huge = try state(["blob": Data(count: ProjectDocument.maxStateBytesPerSlot + 10)])
        model.captureStateForTest = { _ in huge }
        let doc = model.rackDocument()
        XCTAssertEqual(doc.racks[0][0]?.state, good, "letzter gesicherter Stand statt zu großer Bytes")
        XCTAssertEqual(doc.notes.count, 1)
        XCTAssertNoThrow(try ProjectDocument.validate(doc.racks))
        model.adoptSaved(doc.racks)
        XCTAssertEqual(model.strips[0].slots[0].stored?.state, good)
    }

    func test_freshState_adoptedOnlyAfterSave() throws {
        let good = try state(["ok": 1])
        let (model, _) = try connectedModel(stored: good)
        let fresh = try state(["neu": 2])
        model.captureStateForTest = { _ in fresh }
        let doc = model.rackDocument()
        XCTAssertEqual(doc.racks[0][0]?.state, fresh)
        XCTAssertEqual(model.strips[0].slots[0].stored?.state, good, "vor dem Schreiben unverändert")
        model.adoptSaved(doc.racks)
        XCTAssertEqual(model.strips[0].slots[0].stored?.state, fresh)
    }

    /// Codex 87bc683 P3: Auslesen derselben Instanz scheitert → alte Bytes mit Hinweis.
    func test_failedCapture_fallsBackWithNote() throws {
        let good = try state(["ok": 1])
        let (model, _) = try connectedModel(stored: good)
        model.captureStateForTest = { _ in nil }
        let doc = model.rackDocument()
        XCTAssertEqual(doc.racks[0][0]?.state, good)
        XCTAssertEqual(doc.notes.count, 1, "Rückgriff gemeldet")
    }
}
