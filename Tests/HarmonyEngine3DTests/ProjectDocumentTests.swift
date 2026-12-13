import XCTest
@testable import HarmonyEngine3D
import HarmonyShared
import HarmonyTime
import Combine
import simd

// MARK: – Projektdokument `.he3d` v1 (R8-UI-4): Codec und Paket

/// Nur Tests: Modus aus dem Stand **jetzt** (frei → neu, sonst genau dieses
/// Paket). Die App bindet die Zustimmung an den Zeitpunkt der Bestätigung.
extension ProjectDocument {
    func write(to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) || (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            try write(to: url, mode: .replace(Self.fingerprint(of: url)))
        } else {
            try write(to: url, mode: .createNew)
        }
    }
}

final class ProjectDocumentTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func referenceCore() throws -> HarmonyMap {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HarmonyShared/Resources/maps/reference-core.json")
        return try HarmonyMapCodec.decode(from: url)
    }

    private func sample(_ world: ProjectDocument.World) -> ProjectDocument {
        var d = ProjectDocument(world: world)
        d.performance.chordVelocity = 70
        d.performance.grid = .beat
        d.performance.bpm = 96
        d.performance.bassHoldMode = true
        d.voiceEngine = .legacy
        d.channels[1].reverbMix = 0.42
        d.channels[3].unisonVoices = 3
        d.harmony.energyLevel = 0.8
        d.harmony.enableDim7 = true
        d.magnet.rangeScale = 2
        return d
    }

    // MARK: Rundreise

    func test_roundTrip_explore() throws {
        let doc = sample(.explore(networkID: ProjectDocument.networkID(forIndex: 3)))
        let url = dir.appendingPathComponent("A.he3d")
        try doc.write(to: url)
        XCTAssertEqual(try ProjectDocument.read(from: url), doc)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathComponent("maps").path),
                       "Explore bettet keine Karte ein")
    }

    func test_roundTrip_harmonyWeb_embedsMap_readableWithoutSource() throws {
        let doc = sample(.harmonyWeb(map: try referenceCore(), layer: "modal"))
        let url = dir.appendingPathComponent("B.he3d")
        try doc.write(to: url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.appendingPathComponent(ProjectDocument.mapPath).path))
        // Lesbar allein aus dem Paket (kein Bundle-/Importzugriff im Lesepfad).
        XCTAssertEqual(try ProjectDocument.read(from: url), doc)
    }

    func test_overwrite_replaces_noTempLeftovers() throws {
        let url = dir.appendingPathComponent("C.he3d")
        try sample(.explore(networkID: ProjectDocument.networkID(forIndex: 0))).write(to: url)
        var second = sample(.explore(networkID: ProjectDocument.networkID(forIndex: 1)))
        second.performance.bpm = 140
        try second.write(to: url)
        XCTAssertEqual(try ProjectDocument.read(from: url), second)
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(names, ["C.he3d"], "keine Temp-Pakete übrig")
    }

    func test_manifest_hasNoAbsolutePaths() throws {
        let url = dir.appendingPathComponent("D.he3d")
        try sample(.harmonyWeb(map: try referenceCore(), layer: "functional")).write(to: url)
        let text = try String(contentsOf: url.appendingPathComponent(ProjectDocument.manifestName))
        XCTAssertFalse(text.contains("/Users"), "kein Benutzerpfad")
        XCTAssertFalse(text.contains("\"/"), "kein absoluter Pfad")
        XCTAssertFalse(text.contains(NSUserName()), "kein Benutzername")
    }

    // MARK: Strenges Lesen

    private func written(_ edit: (inout [String: Any]) -> Void,
                         world: ProjectDocument.World? = nil) throws -> URL {
        let url = dir.appendingPathComponent("E-\(UUID().uuidString.prefix(6)).he3d")
        try sample(world ?? .explore(networkID: ProjectDocument.networkID(forIndex: 0))).write(to: url)
        let m = url.appendingPathComponent(ProjectDocument.manifestName)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: m)) as? [String: Any])
        edit(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: m)
        return url
    }

    private func assertRejected(_ url: URL, _ expected: ProjectDocument.ProjectError,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ProjectDocument.read(from: url), file: file, line: line) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, expected, file: file, line: line)
        }
    }

    func test_rejects_wrongFormat_andVersion() throws {
        assertRejected(try written { $0["format"] = "anderes" }, .wrongFormat)
        assertRejected(try written { $0["version"] = 4 }, .unsupportedVersion(4))
    }

    func test_rejects_outOfRangeValues() throws {
        assertRejected(try written { j in
            var p = j["performance"] as! [String: Any]; p["chordVelocity"] = 300; j["performance"] = p
        }, .outOfRange("performance.chordVelocity"))
        assertRejected(try written { j in
            var p = j["performance"] as! [String: Any]; p["grid"] = "fünftel"; j["performance"] = p
        }, .outOfRange("performance.grid"))
        assertRejected(try written { j in
            var c = j["channels"] as! [[String: Any]]; c[2]["release"] = 9.0; j["channels"] = c
        }, .outOfRange("channels[2].release"))
        assertRejected(try written { j in
            var m = j["magnet"] as! [String: Any]; m["rangeScale"] = 0.0; j["magnet"] = m
        }, .outOfRange("magnet.rangeScale"))
    }

    func test_rejects_unknownNetwork() throws {
        assertRejected(try written { j in
            var w = j["world"] as! [String: Any]; w["networkID"] = "gibt-es-nicht"; j["world"] = w
        }, .unknownNetwork("gibt-es-nicht"))
    }

    func test_rejects_missingMap_andUnusableLayer() throws {
        let web = ProjectDocument.World.harmonyWeb(map: try referenceCore(), layer: "functional")
        let noMap = try written({ _ in }, world: web)
        try FileManager.default.removeItem(at: noMap.appendingPathComponent(ProjectDocument.mapPath))
        assertRejected(noMap, .invalidMap("\(ProjectDocument.mapPath) fehlt"))
        assertRejected(try written({ j in
            var w = j["world"] as! [String: Any]; w["layer"] = "nichts"; j["world"] = w
        }, world: web), .unusableLayer("nichts"))
    }

    func test_rejects_notAProject() throws {
        let plain = dir.appendingPathComponent("F.json")
        try Data("{}".utf8).write(to: plain)
        assertRejected(plain, .notAProject)
        XCTAssertThrowsError(try sample(.explore(networkID: "explore-jazz")).write(to: plain))
    }

    func test_networkIDs_areStableAndResolvable() {
        for def in NetworkParser.definitions {
            let id = ProjectDocument.networkID(forIndex: def.index)
            XCTAssertEqual(ProjectDocument.networkIndex(forID: id), def.index)
        }
    }
}

// MARK: – Übernahme ins laufende Programm (Schritt 2)

final class ProjectCommitTests: XCTestCase {

    private final class Spy: AudioOutput {
        var log: [String] = []
        func noteOn(channel: Int, note: UInt8, velocity: UInt8) { log.append("on \(channel):\(note)") }
        func noteOff(channel: Int, note: UInt8) { log.append("off \(channel):\(note)") }
        func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant, strike: UInt32,
                            holdSeconds: Double, replacing: UInt32) { log.append("onAt \(channel):\(note)") }
        func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) { log.append("offAt \(channel):\(note)") }
        func panic(heldNotes: [NoteKey]) { log.append("panic") }
        func allNotesOff(channel: Int) {}
        func allNotesOff() {}
        func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
    }

    private final class StepClock: PlanClock, @unchecked Sendable {
        var current: Int64 = 0
        func now() -> PlanNow? { PlanNow(current: current, earliest: current + 1_024, epoch: 1, sampleRate: 48_000, bridge: nil) }
    }

    private static let explore = WorldRuntime.Request(requested: false, mapName: "", layer: "", isExternal: false)

    /// Codex-Gegenprobe 1: wartende Rasternote, Projekt mit Raster aus —
    /// genau ein Panic, danach kein altes On.
    func test_openWithGridOff_panicsBeforeSettings_noOldOn() {
        let spy = Spy(), ledger = NoteLedger(output: spy), clock = StepClock()
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false)
        planner.setConfig(.init(grid: .bar, bpm: 60))
        planner.tick()                                                    // Ursprung = Takt 0
        clock.current = 5_000; planner.tick()                             // nächster Takt erst in ~4 s
        let fc = FlightController(), tm = TargetingOverlayModel()
        let old = WorldRuntime(request: Self.explore, networkIndex: 0, flightController: fc,
                               ledger: ledger, planner: planner, config: AppModel.outputConfig)
        old.coordinator.activate()
        old.scene.onChordActivated?(ChordData(name: "C", midiNotes: [60]))
        planner.tick()                                                    // Absicht wartet (Takt weit weg)
        XCTAssertFalse(spy.log.contains { $0.hasSuffix("0:60") }, "noch nichts gebucht")
        let before = spy.log.count
        _ = WorldRuntime.replace(old, ledger: ledger, flightController: fc, targetingModel: tm,
                                 applySettings: { planner.setConfig(.init(grid: .off, bpm: 120)) },
                                 build: { WorldRuntime(request: Self.explore, networkIndex: 0, flightController: fc,
                                                       ledger: ledger, planner: planner, config: AppModel.outputConfig) })
        let during = spy.log.dropFirst(before)
        XCTAssertEqual(during.filter { $0 == "panic" }.count, 1)
        XCTAssertFalse(during.contains { $0.hasPrefix("on") }, "kein altes On (weder vor noch nach dem Panic)")
    }

    /// R8-3c Aktivierung: Stufe mit Panic + Sperre, Graph-Bestätigung
    /// verzögert, Rasterabsicht und Fremd-Start in der Lücke — nichts klingt;
    /// danach Planer auf Panic-Stand, Freigabe, Aktivierung: neue Akkorde
    /// buchen, genau ein Panic.
    func test_stagedProject_noStartUntilActivation_onePanic() {
        let spy = Spy(), ledger = NoteLedger(output: spy), clock = StepClock()
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()
        let fc = FlightController(), tm = TargetingOverlayModel()
        let old = WorldRuntime(request: Self.explore, networkIndex: 0, flightController: fc,
                               ledger: ledger, planner: planner, config: AppModel.outputConfig)
        old.coordinator.activate()
        old.scene.onChordActivated?(ChordData(name: "C", midiNotes: [60]))  // alte Absicht wartet
        let before = spy.log.count
        let new = WorldRuntime.stage(old, panic: ledger.panicAndBlockStarts, applySettings: {},
                                     build: { WorldRuntime(request: Self.explore, networkIndex: 0, flightController: fc,
                                                           ledger: ledger, planner: planner, config: AppModel.outputConfig) })
        // Lücke bis zur Graph-Bestätigung: Szene meldet, Planer tickt, MIDI-Eingang spielt.
        new.scene.onChordActivated?(ChordData(name: "F", midiNotes: [65]))
        old.scene.onChordActivated?(ChordData(name: "G", midiNotes: [67]))
        for _ in 0..<6 { clock.current += 12_000; planner.tick() }
        ledger.noteOn(NoteOwner(.midiExternalSource), channel: 1, note: 40, velocity: 90)
        XCTAssertFalse(spy.log.dropFirst(before).contains { $0.hasPrefix("on") }, "nichts beginnt in der Lücke")
        // Bestätigt: Planer abgleichen (Sperre zu), freigeben, aktivieren.
        planner.syncAfterPanic()
        ledger.unblockStarts()
        WorldRuntime.activate(new, flightController: fc, targetingModel: tm)
        for _ in 0..<6 { clock.current += 12_000; planner.tick() }
        let during = spy.log.dropFirst(before)
        XCTAssertEqual(during.filter { $0 == "panic" }.count, 1, "genau ein Panic")
        XCTAssertFalse(during.contains { $0.hasSuffix(":60") || $0.hasSuffix(":67") }, "kein alter Ton")
        new.scene.onChordActivated?(ChordData(name: "F", midiNotes: [65]))
        for _ in 0..<6 { clock.current += 12_000; planner.tick() }
        XCTAssertTrue(spy.log.dropFirst(before).contains { $0.hasPrefix("on") && $0.hasSuffix("0:65") }, "neue Welt spielt")
        new.coordinator.deactivate()
    }

    /// Codex-Gegenprobe 2: eine vor dem Öffnen eingereihte Kartenwahl wird
    /// nach dem Projekt-Commit verworfen; eine danach gewählte kommt an.
    func test_queuedSelectionBeforeCommit_isDropped() {
        let subject = CurrentValueSubject<RuntimeWorldSelection, Never>(RuntimeWorldSelection())
        var epoch = 0
        var delivered: [RuntimeWorldSelection] = []
        let c = AppModel.epochGatedSelection(subject.eraseToAnyPublisher(), epoch: { epoch },
                                             debounce: .milliseconds(30)) { delivered.append($0) }
        var a = RuntimeWorldSelection(); a.mode = .harmonyWeb
        subject.send(a)                                                   // eingereiht (alte Epoche)
        epoch += 1                                                        // Projekt-Commit
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(delivered, [], "alte Auswahl verworfen")
        var b = a; b.harmonyWebLayer = "modal"
        subject.send(b)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(delivered, [b])
        c.cancel()
    }

    func test_projectMap_isOwnSource_identityPerOpening() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HarmonyShared/Resources/maps/reference-core.json")
        // Karten-ID, die es nur im Projekt gibt (Bundle/Import kennen sie nicht).
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["id"] = "nur-im-projekt"
        let map = try HarmonyMapCodec.decode(from: JSONSerialization.data(withJSONObject: json))
        let p1 = WorldRuntime.ProjectMap(id: UUID(), map: map), p2 = WorldRuntime.ProjectMap(id: UUID(), map: map)
        var sel = RuntimeWorldSelection()
        sel.mode = .harmonyWeb; sel.usesProjectMap = true; sel.harmonyWebLayer = "modal"
        let r1 = AppModel.worldRequest(for: sel, projectMap: p1)
        XCTAssertEqual(r1.projectMap, p1)
        XCTAssertEqual(r1.layer, "modal")
        XCTAssertNotEqual(r1, AppModel.worldRequest(for: sel, projectMap: p2), "zwei Öffnungen vertauschen nichts")
        sel.usesProjectMap = false
        XCTAssertNil(AppModel.worldRequest(for: sel, projectMap: p1).projectMap, "Bundle-Wahl verlässt die Projektkarte")
        let built = WorldRuntime.build(request: r1, networkIndex: 0)      // Standardlader nimmt die Projektkarte
        XCTAssertEqual(built.info.kind, .mapPreview)
        XCTAssertEqual(built.info.displayName, "nur-im-projekt")
        XCTAssertEqual(built.info.layer, "modal")
    }
}

// MARK: – Codex-Diffprüfung R8-UI-4 (P1, P3–P6)

final class ProjectReviewTests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private var explore: ProjectDocument { ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: 0))) }

    private func referenceCore() throws -> HarmonyMap {
        try HarmonyMapCodec.decode(from: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HarmonyShared/Resources/maps/reference-core.json"))
    }

    private func assertNotReplaced(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try explore.write(to: url), file: file, line: line) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .notReplaceable(url.lastPathComponent), file: file, line: line)
        }
    }

    // P1: fremde Ziele bleiben unberührt.
    func test_write_refusesForeignFolder_keepsItsContent() throws {
        let url = dir.appendingPathComponent("arbitrary.he3d")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let only = url.appendingPathComponent("wichtig.txt")
        try Data("bleibt".utf8).write(to: only)
        assertNotReplaced(url)
        XCTAssertEqual(try String(contentsOf: only), "bleibt")
    }

    func test_write_refusesProjectWithForeignExtras_andPlainFile_andNewerVersion() throws {
        let extras = dir.appendingPathComponent("extras.he3d")
        try explore.write(to: extras)
        try Data("x".utf8).write(to: extras.appendingPathComponent("notizen.txt"))
        assertNotReplaced(extras)

        let file = dir.appendingPathComponent("datei.he3d")
        try Data("x".utf8).write(to: file)
        assertNotReplaced(file)

        let newer = dir.appendingPathComponent("neuer.he3d")
        try explore.write(to: newer)
        let m = newer.appendingPathComponent(ProjectDocument.manifestName)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: m)) as? [String: Any])
        json["version"] = 4
        try JSONSerialization.data(withJSONObject: json).write(to: m)
        assertNotReplaced(newer)
    }

    func test_write_replacesOwnHarmonyWebProject() throws {
        let url = dir.appendingPathComponent("eigen.he3d")
        try ProjectDocument(world: .harmonyWeb(map: try referenceCore(), layer: "functional")).write(to: url)
        try explore.write(to: url)                                      // eigenes v1-Paket: ersetzbar
        XCTAssertEqual(try ProjectDocument.read(from: url), explore)
    }

    // P4: geschrieben wird nur, was gelesen würde; altes Paket bleibt.
    func test_write_rejectsOutOfRange_keepsOldPackageReadable() throws {
        let url = dir.appendingPathComponent("alt.he3d")
        try explore.write(to: url)
        var bad = explore
        bad.performance.chordVelocity = 128
        XCTAssertThrowsError(try bad.write(to: url)) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .outOfRange("performance.chordVelocity"))
        }
        XCTAssertEqual(try ProjectDocument.read(from: url), explore)
        var badLayer = ProjectDocument(world: .harmonyWeb(map: try referenceCore(), layer: "nichts"))
        badLayer.performance.bpm = 100
        XCTAssertThrowsError(try badLayer.write(to: dir.appendingPathComponent("neu.he3d")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("neu.he3d").path))
    }

    // P6: Bestandteile müssen im Paket liegen.
    func test_read_rejectsSymlinkedMapAndManifest() throws {
        let url = dir.appendingPathComponent("link.he3d")
        try ProjectDocument(world: .harmonyWeb(map: try referenceCore(), layer: "functional")).write(to: url)
        let mapURL = url.appendingPathComponent(ProjectDocument.mapPath)
        let outside = dir.appendingPathComponent("aussen.json")
        try FileManager.default.moveItem(at: mapURL, to: outside)
        try FileManager.default.createSymbolicLink(at: mapURL, withDestinationURL: outside)
        XCTAssertThrowsError(try ProjectDocument.read(from: url)) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .invalidMap("\(ProjectDocument.mapPath) fehlt"))
        }
        let manifest = url.appendingPathComponent(ProjectDocument.manifestName)
        let outsideManifest = dir.appendingPathComponent("aussen-project.json")
        try FileManager.default.moveItem(at: manifest, to: outsideManifest)
        try FileManager.default.createSymbolicLink(at: manifest, withDestinationURL: outsideManifest)
        XCTAssertThrowsError(try ProjectDocument.read(from: url)) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .unreadable(ProjectDocument.manifestName))
        }
    }

    // P3: strenge Vorbereitung — kein Demo-Ersatz, kein Ebenen-Fallback.
    func test_prepare_failsWithoutFallback() throws {
        XCTAssertNil(NetworkParser.loadStrict(index: NetworkParser.definitions.count), "kein Demo-Netz")
        let explore = WorldRuntime.Request(requested: false, mapName: "", layer: "", isExternal: false)
        guard case .success(.explore(let idx, let net)) = WorldRuntime.prepare(request: explore, networkIndex: 2) else {
            return XCTFail("eingebautes Netz ladbar")
        }
        XCTAssertEqual(idx, 2)
        XCTAssertFalse(net.chords.isEmpty)
        if case .success = WorldRuntime.prepare(request: explore, networkIndex: 99) { XCTFail("unbekannter Index") }
        let map = try referenceCore()
        let badLayer = WorldRuntime.Request(requested: true, mapName: map.id, layer: "nichts", isExternal: false,
                                            projectMap: .init(id: UUID(), map: map))
        if case .success = WorldRuntime.prepare(request: badLayer, networkIndex: 0) { XCTFail("kein Ebenen-Fallback") }
        let noMap = WorldRuntime.Request(requested: true, mapName: "x", layer: "functional", isExternal: false)
        if case .success = WorldRuntime.prepare(request: noMap, networkIndex: 0, loadMap: { _ in nil }) {
            XCTFail("keine Karte → Fehler statt Explore")
        }
    }

    // P5: Schnappschuss nimmt das gezeigte Netz, nicht die vorauslaufende Einstellung.
    func test_shownNetworkIndex_followsFrameNotRequest() {
        let explore = WorldRuntime.Request(requested: false, mapName: "", layer: "", isExternal: false)
        guard case .success(let prepared) = WorldRuntime.prepare(request: explore, networkIndex: 3) else {
            return XCTFail("vorbereitet")
        }
        let scene = WorldRuntime.build(prepared: prepared, request: explore).scene
        XCTAssertEqual(scene.shownNetworkIndex.get(), 3)
        let def = NetworkParser.definitions[5]
        scene.submitFromOutside(.switchNetwork(NetworkParser.load(index: 5), isCurated: def.isCurated,
                                               filename: def.filename, index: 5))
        XCTAssertEqual(scene.shownNetworkIndex.get(), 3, "Wechsel liegt noch in der Inbox")
        scene.beginFrame()
        scene.advanceFrame(cameraPosition: simd_float3(0, 0, 0), deltaTime: 1.0 / 60.0)
        XCTAssertEqual(scene.shownNetworkIndex.get(), 5, "im Frame ausgeführt")
    }
}

// MARK: – Codex-Nachprüfung 916474e (P1, P2)

final class ProjectReview2Tests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-review2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private var explore: ProjectDocument { ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: 0))) }
    private func web() throws -> ProjectDocument {
        let map = try HarmonyMapCodec.decode(from: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/HarmonyShared/Resources/maps/reference-core.json"))
        return ProjectDocument(world: .harmonyWeb(map: map, layer: "functional"))
    }

    /// Ordner unter erlaubtem Namen mit einer Datei darin: nicht ersetzbar, Datei bleibt.
    private func assertProtects(_ doc: ProjectDocument, plant: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let url = dir.appendingPathComponent("p-\(UUID().uuidString.prefix(6)).he3d")
        try doc.write(to: url)
        let folder = url.appendingPathComponent(plant)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let keep = folder.appendingPathComponent("wichtig.txt")
        try Data("bleibt".utf8).write(to: keep)
        XCTAssertThrowsError(try explore.write(to: url), file: file, line: line) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .notReplaceable(url.lastPathComponent), file: file, line: line)
        }
        XCTAssertEqual(try? String(contentsOf: keep), "bleibt", file: file, line: line)
    }

    func test_replace_refusesFoldersUnderAllowedNames() throws {
        try assertProtects(explore, plant: ".DS_Store")
        try assertProtects(try web(), plant: "maps/.DS_Store")
        try assertProtects(try web(), plant: "maps/world.json")
        try assertProtects(explore, plant: "maps")                     // Explore hat keinen maps-Ordner
    }

    func test_replace_requiresShapeOfWorldMode() throws {
        let url = dir.appendingPathComponent("ohneKarte.he3d")
        try web().write(to: url)
        try FileManager.default.removeItem(at: url.appendingPathComponent("maps"))
        XCTAssertThrowsError(try explore.write(to: url))                // HarmonyWeb ohne maps: nicht unsere Form
        let ok = dir.appendingPathComponent("finder.he3d")
        try explore.write(to: ok)
        try Data().write(to: ok.appendingPathComponent(".DS_Store"))    // echte Finder-Datei: erlaubt
        XCTAssertNoThrow(try web().write(to: ok))
    }

    func test_load_clampsLegacyIndex_likeBefore() {
        let last = NetworkParser.definitions.count - 1
        XCTAssertEqual(NetworkParser.load(index: 999).chords.map(\.name), NetworkParser.load(index: last).chords.map(\.name))
        XCTAssertNil(NetworkParser.loadStrict(index: 999), "streng bleibt streng")
        let built = WorldRuntime.build(request: .init(requested: false, mapName: "", layer: "", isExternal: false),
                                       networkIndex: 999)
        XCTAssertEqual(built.scene.shownNetworkIndex.get(), last, "bestätigt das wirklich gezeigte Netz")
        XCTAssertEqual(built.info.displayName, NetworkParser.definitions[last].name)
    }

    func test_fallbackNetwork_isNotConfirmed() {
        let built = WorldRuntime.build(request: .init(requested: false, mapName: "", layer: "", isExternal: false),
                                       networkIndex: 0)
        XCTAssertEqual(built.scene.shownNetworkIndex.get(), 0)
        built.scene.submitFromOutside(.switchNetwork(NetworkParser.demo(), isCurated: false, filename: "", index: nil))
        built.scene.beginFrame()
        built.scene.advanceFrame(cameraPosition: simd_float3(0, 0, 0), deltaTime: 1.0 / 60.0)
        XCTAssertNil(built.scene.shownNetworkIndex.get(), "Ersatz hat keine speicherbare Identität")
    }
}

// MARK: – Codex-Nachprüfung 4b532bf (P1 Zielwechsel)

final class ProjectSwapTests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-swap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        ProjectDocument.testHookBeforeSwap = nil
        ProjectDocument.testHookAfterSwap = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func doc(_ i: Int) -> ProjectDocument { ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: i))) }

    /// Geprüftes Projekt wird zwischen Vorprüfung und Tausch durch einen
    /// fremden Ordner ersetzt: Fehler, fremde Datei bleibt am Ziel.
    func test_targetSwappedBeforeReplace_foreignDataKept() throws {
        let url = dir.appendingPathComponent("P.he3d")
        try doc(0).write(to: url)
        ProjectDocument.testHookBeforeSwap = { target in
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try? Data("fremd".utf8).write(to: target.appendingPathComponent("einzige.txt"))
        }
        XCTAssertThrowsError(try doc(1).write(to: url)) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .targetChanged("P.he3d"))
        }
        XCTAssertEqual(try String(contentsOf: url.appendingPathComponent("einzige.txt")), "fremd")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["P.he3d"], "keine Reste")
    }

    /// Ziel verschwindet vor dem Tausch: neues Paket wird angelegt.
    func test_targetRemovedBeforeReplace_writesNew() throws {
        let url = dir.appendingPathComponent("Q.he3d")
        try doc(0).write(to: url)
        ProjectDocument.testHookBeforeSwap = { try? FileManager.default.removeItem(at: $0) }
        try doc(2).write(to: url)
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(2))
    }

    /// Normalfall: Ersetzen lässt keine Sicherung zurück.
    func test_replace_leavesNoBackup() throws {
        let url = dir.appendingPathComponent("R.he3d")
        try doc(0).write(to: url)
        try doc(3).write(to: url)
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(3))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["R.he3d"])
    }

    func test_clampedIndex_negativeAndLarge() {
        XCTAssertEqual(NetworkParser.clampedIndex(-1), 0)
        XCTAssertEqual(NetworkParser.clampedIndex(999), NetworkParser.definitions.count - 1)
    }
}

// MARK: – Codex-Nachprüfung c165785 (Zustimmung an das Ziel gebunden, ein Tausch)

final class ProjectConsentTests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-consent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        ProjectDocument.testHookBeforeSwap = nil
        ProjectDocument.testHookAfterSwap = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func doc(_ i: Int) -> ProjectDocument { ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: i))) }
    private func assertChanged(_ body: () throws -> Void, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .targetChanged(name), file: file, line: line)
        }
    }
    private func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }

    /// Neuanlage: ein gültiges Projekt erscheint vor dem Einsetzen — bleibt.
    func test_createNew_projectAppears_isKept() throws {
        let url = dir.appendingPathComponent("N.he3d")
        let other = dir.appendingPathComponent("anders.he3d")
        try doc(4).write(to: other)
        ProjectDocument.testHookBeforeSwap = { try? FileManager.default.moveItem(at: other, to: $0) }
        assertChanged({ try doc(1).write(to: url, mode: .createNew) }, "N.he3d")
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(4))
        XCTAssertEqual(try names(), ["N.he3d"], "keine Reste")
    }

    func test_createNew_targetExists_refusedEarly() throws {
        let url = dir.appendingPathComponent("E.he3d")
        try doc(0).write(to: url)
        assertChanged({ try doc(1).write(to: url, mode: .createNew) }, "E.he3d")
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(0))
    }

    /// Ersetzen: genehmigtes A wird vor dem Tausch gegen gültiges B getauscht — B bleibt.
    func test_replace_otherValidProjectSwappedIn_isKept() throws {
        let url = dir.appendingPathComponent("A.he3d")
        try doc(0).write(to: url)
        let approved = try ProjectDocument.fingerprint(of: url)
        let b = dir.appendingPathComponent("b.he3d")
        try doc(5).write(to: b)
        ProjectDocument.testHookBeforeSwap = { target in
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: b, to: target)
        }
        assertChanged({ try doc(1).write(to: url, mode: .replace(approved)) }, "A.he3d")
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(5))
        XCTAssertEqual(try names(), ["A.he3d"])
    }

    /// Ersetzen: A wurde inzwischen geändert (gleicher Ordner) — nicht überschrieben.
    func test_replace_staleFingerprint_refused() throws {
        let url = dir.appendingPathComponent("S.he3d")
        try doc(0).write(to: url)
        let approved = try ProjectDocument.fingerprint(of: url)
        try doc(6).write(to: url)                                      // anderes Programm/anderes Fenster
        assertChanged({ try doc(1).write(to: url, mode: .replace(approved)) }, "S.he3d")
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(6))
        // Inhalt im selben Ordner geändert (Inode gleich) — auch abgewiesen.
        let inPlace = try ProjectDocument.fingerprint(of: url)
        let foreign = doc(7)
        ProjectDocument.testHookBeforeSwap = { target in
            var m = foreign.manifest; m.appVersion = "fremd"
            try? JSONEncoder().encode(m).write(to: target.appendingPathComponent(ProjectDocument.manifestName))
        }
        assertChanged({ try doc(1).write(to: url, mode: .replace(inPlace)) }, "S.he3d")
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(7))
        XCTAssertEqual(try names(), ["S.he3d"])
    }

    /// Der sichtbare Pfad ist im Tausch nie leer (ein Schritt).
    func test_replace_visiblePathNeverEmpty_andCleanAfter() throws {
        let url = dir.appendingPathComponent("V.he3d")
        try doc(0).write(to: url)
        let approved = try ProjectDocument.fingerprint(of: url)
        var seen: ProjectDocument?
        ProjectDocument.testHookBeforeSwap = { seen = try? ProjectDocument.read(from: $0) }
        var afterSwap: ProjectDocument?
        ProjectDocument.testHookAfterSwap = { afterSwap = try? ProjectDocument.read(from: $0) }
        let fp = try doc(2).write(to: url, mode: .replace(approved))
        XCTAssertEqual(seen, doc(0))
        XCTAssertEqual(afterSwap, doc(2), "direkt nach dem Tausch liegt das neue Paket am Ziel")
        XCTAssertEqual(try names(), ["V.he3d"])
        XCTAssertEqual(fp, try ProjectDocument.fingerprint(of: url), "Ergebnis = Stand am Ziel (für ⌘S)")
    }
}

// MARK: – Codex-Nachprüfung 68c2235 (Rücktausch verdrängt ein drittes Projekt)

final class ProjectSwapBackTests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-back-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        ProjectDocument.testHookBeforeSwap = nil
        ProjectDocument.testHookAfterSwap = nil
        ProjectDocument.testHookAfterSwapBack = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func doc(_ i: Int) -> ProjectDocument { ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: i))) }

    /// A genehmigt; vor dem Tausch B statt A, nach dem Tausch C am Ziel.
    /// Rücktausch verdrängt C → C darf nicht gelöscht werden.
    func test_thirdProjectDuringSwapBack_isKept() throws {
        let url = dir.appendingPathComponent("A.he3d")
        try doc(0).write(to: url)
        let approved = try ProjectDocument.fingerprint(of: url)
        let b = dir.appendingPathComponent("b.he3d"), c = dir.appendingPathComponent("c.he3d")
        try doc(5).write(to: b); try doc(6).write(to: c)
        ProjectDocument.testHookBeforeSwap = { target in
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: b, to: target)
        }
        ProjectDocument.testHookAfterSwap = { target in             // unser Paket am Ziel → durch C ersetzt
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: c, to: target)
        }
        XCTAssertThrowsError(try doc(1).write(to: url, mode: .replace(approved))) {
            guard case .writeFailed(let m)? = $0 as? ProjectDocument.ProjectError else { return XCTFail("\($0)") }
            XCTAssertTrue(m.contains(".A.he3d.tmp-"), "Pfad des weiteren Stands gemeldet")
        }
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(5), "B zurück am Ziel")
        let hidden = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix(".A.he3d.tmp-") }
        XCTAssertEqual(hidden.count, 1)
        let copy = dir.appendingPathComponent("c-check.he3d")
        try FileManager.default.copyItem(at: dir.appendingPathComponent(hidden[0]), to: copy)
        XCTAssertEqual(try ProjectDocument.read(from: copy), doc(6), "C erhalten")
    }

    /// Ohne dritten Stand: Rücktausch, unser Paket wird verworfen, keine Reste.
    func test_swapBack_ownPackageRemoved() throws {
        let url = dir.appendingPathComponent("A.he3d")
        try doc(0).write(to: url)
        let approved = try ProjectDocument.fingerprint(of: url)
        let b = dir.appendingPathComponent("b.he3d")
        try doc(5).write(to: b)
        ProjectDocument.testHookBeforeSwap = { target in
            try? FileManager.default.removeItem(at: target)
            try? FileManager.default.moveItem(at: b, to: target)
        }
        XCTAssertThrowsError(try doc(1).write(to: url, mode: .replace(approved)))
        XCTAssertEqual(try ProjectDocument.read(from: url), doc(5))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["A.he3d"])
    }
}

// MARK: – R8-3c Format v2: Insert-Racks

final class ProjectInsertsCodecTests: XCTestCase {

    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-v2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private let explore = ProjectDocument.World.explore(networkID: ProjectDocument.networkID(forIndex: 0))

    private func state(_ dict: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    }

    private func slot(_ name: String = "AUDelay", state: Data? = nil, type: UInt32 = ProjectDocument.effectType) -> ProjectDocument.InsertSlot {
        .init(type: type, subType: 0x6464_6c79, manufacturer: 0x6170_706c, name: name, version: 0x10000, state: state)
    }

    private func manifestURL(_ url: URL) -> URL { url.appendingPathComponent(ProjectDocument.manifestName) }

    private func edit(_ url: URL, _ change: (inout [String: Any]) -> Void) throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL(url))) as? [String: Any])
        change(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: manifestURL(url))
    }

    private func assertRejected(_ url: URL, _ expected: ProjectDocument.ProjectError, line: UInt = #line) {
        XCTAssertThrowsError(try ProjectDocument.read(from: url), line: line) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, expected, line: line)
        }
    }

    func test_roundTrip_withSlotsAndState() throws {
        var doc = ProjectDocument(world: explore)
        doc.inserts[0][0] = slot(state: try state(["data": Data([1, 2, 3]), "name": "Mein Preset"]))
        doc.inserts[2][3] = slot("AUNBandEQ")
        let url = dir.appendingPathComponent("R.he3d")
        try doc.write(to: url)
        let back = try ProjectDocument.read(from: url)
        XCTAssertEqual(back, doc)
        XCTAssertEqual(back.inserts[0][0]?.state, doc.inserts[0][0]?.state, "Zustand bytegenau")
        let head = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL(url))) as? [String: Any])
        XCTAssertEqual(head["version"] as? Int, 3, "geschrieben wird v3")
    }

    func test_equality_seesInserts() {
        var a = ProjectDocument(world: explore), b = a
        b.inserts[1][0] = slot()
        XCTAssertNotEqual(a, b)
        a.inserts[1][0] = slot()
        XCTAssertEqual(a, b)
    }

    func test_v1_migratesToEmptyRacks_andIsReplaceable() throws {
        let url = dir.appendingPathComponent("alt.he3d")
        try ProjectDocument(world: explore).write(to: url)
        try edit(url) { $0["version"] = 1; $0.removeValue(forKey: "inserts"); $0.removeValue(forKey: "sources") }
        let doc = try ProjectDocument.read(from: url)
        XCTAssertEqual(doc.inserts, ProjectDocument.emptyRacks)
        XCTAssertNoThrow(try ProjectDocument.checkReplaceable(url), "altes eigenes Projekt bleibt ersetzbar")
        var next = doc; next.inserts[0][0] = slot()
        try next.write(to: url)                                         // v1 → v2 sichern
        XCTAssertEqual(try ProjectDocument.read(from: url).inserts[0][0]?.name, "AUDelay")
    }

    func test_rejects_invalidRacks() throws {
        func written(_ change: (inout [String: Any]) -> Void) throws -> URL {
            let url = dir.appendingPathComponent("E-\(UUID().uuidString.prefix(6)).he3d")
            var doc = ProjectDocument(world: explore)
            doc.inserts[0][0] = slot(state: try state(["a": 1]))
            try doc.write(to: url)
            try edit(url, change)
            return url
        }
        func rack(_ j: [String: Any]) -> [[Any]] { j["inserts"] as! [[Any]] }
        assertRejected(try written { $0["version"] = 1 }, .outOfRange("inserts (v1)"))
        assertRejected(try written { $0.removeValue(forKey: "inserts") }, .outOfRange("inserts"))
        assertRejected(try written { j in var r = rack(j); r.removeLast(); j["inserts"] = r }, .outOfRange("inserts"))
        assertRejected(try written { j in var r = rack(j); r[1].append(NSNull()); j["inserts"] = r }, .outOfRange("inserts[1]"))
        assertRejected(try written { j in
            var r = rack(j); var s = r[0][0] as! [String: Any]; s["type"] = 0x6175_6d75; r[0][0] = s; j["inserts"] = r
        }, .outOfRange("inserts[0][0].type"))
        assertRejected(try written { j in
            var r = rack(j); var s = r[0][0] as! [String: Any]; s["name"] = ""; r[0][0] = s; j["inserts"] = r
        }, .outOfRange("inserts[0][0].name"))
        assertRejected(try written { j in
            var r = rack(j); var s = r[0][0] as! [String: Any]; s["state"] = Data("keine plist".utf8).base64EncodedString()
            r[0][0] = s; j["inserts"] = r
        }, .outOfRange("inserts[0][0].state"))
    }

    func test_rejects_oversizedState_perSlot_andTotal() throws {
        var doc = ProjectDocument(world: explore)
        let big = try state(["blob": Data(count: ProjectDocument.maxStateBytesPerSlot + 1)])
        doc.inserts[0][0] = slot(state: big)
        XCTAssertThrowsError(try doc.write(to: dir.appendingPathComponent("gross.he3d"))) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .outOfRange("inserts[0][0].state (Größe)"))
        }
        var doc2 = ProjectDocument(world: explore)
        let chunk = try state(["blob": Data(count: ProjectDocument.maxStateBytesPerSlot - 200)])
        for c in 0..<4 { for i in 0..<2 { doc2.inserts[c][i] = slot(state: chunk) } }   // 8 × ~2 MB > 8 MB
        XCTAssertThrowsError(try doc2.write(to: dir.appendingPathComponent("summe.he3d"))) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .outOfRange("inserts (Zustände gesamt)"))
        }
    }

    // Codex-Planprüfung 3c: v2-Pfade, binäre Plist, begrenztes Manifest, v1 → v2.

    func test_v2_rejects_nullRacks_andXMLState() throws {
        let url = dir.appendingPathComponent("n.he3d")
        var doc = ProjectDocument(world: explore)
        doc.inserts[0][0] = slot(state: try state(["a": 1]))
        try doc.write(to: url)
        try edit(url) { $0["inserts"] = NSNull() }
        assertRejected(url, .outOfRange("inserts"))
        let xml = try PropertyListSerialization.data(fromPropertyList: ["a": 1], format: .xml, options: 0)
        var doc2 = ProjectDocument(world: explore)
        doc2.inserts[0][0] = slot(state: xml)
        XCTAssertThrowsError(try doc2.write(to: dir.appendingPathComponent("x.he3d"))) {
            XCTAssertEqual($0 as? ProjectDocument.ProjectError, .outOfRange("inserts[0][0].state"))
        }
    }

    func test_oversizedManifest_rejectedInEveryReadPath() throws {
        let url = dir.appendingPathComponent("riesig.he3d")
        try ProjectDocument(world: explore).write(to: url)
        try edit(url) { $0["padding"] = String(repeating: "x", count: ProjectDocument.maxManifestBytes) }
        XCTAssertThrowsError(try ProjectDocument.read(from: url)) {
            guard case .unreadable = $0 as? ProjectDocument.ProjectError else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try ProjectDocument.checkReplaceable(url))
        XCTAssertThrowsError(try ProjectDocument.fingerprint(of: url))
        XCTAssertThrowsError(try ProjectDocument.readWithFingerprint(from: url))
    }

    func test_realV1Package_savedAsV2_withFingerprint() throws {
        let url = dir.appendingPathComponent("v1.he3d")
        try ProjectDocument(world: explore).write(to: url)
        try edit(url) { $0["version"] = 1; $0.removeValue(forKey: "inserts"); $0.removeValue(forKey: "sources") }
        let (doc, fp) = try ProjectDocument.readWithFingerprint(from: url)
        var next = doc
        next.inserts[3][1] = slot("AUDynamicsProcessor", state: try state(["k": "v"]))
        let written = try next.write(to: url, mode: .replace(fp))       // ⌘S auf dem v1-Paket
        XCTAssertEqual(try ProjectDocument.fingerprint(of: url), written)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL(url))) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 3)
        XCTAssertEqual(try ProjectDocument.read(from: url), next)
        try edit(url) { $0["version"] = 4 }
        assertRejected(url, .unsupportedVersion(4))
    }

    // Codex 2b4a137: v1 mit `null`, Rundlauf nahe 8 MiB.

    func test_v1_withNullInserts_rejected() throws {
        let url = dir.appendingPathComponent("v1null.he3d")
        try ProjectDocument(world: explore).write(to: url)
        try edit(url) { $0["version"] = 1; $0["inserts"] = NSNull() }
        assertRejected(url, .outOfRange("inserts (v1)"))
    }

    func test_roundTrip_nearTotalStateLimit_staysUnderManifestLimit() throws {
        var doc = ProjectDocument(world: explore)
        // Schlimmster Fall: 0xFF-Bytes → Base64 fast nur `/` (maskiert doppelt
        // so lang); vier Slots knapp unter 2 MiB.
        for c in 0..<4 {
            let blob = Data(repeating: 0xFF, count: ProjectDocument.maxStateBytesPerSlot - 120)
            doc.inserts[c][0] = slot(state: try state(["blob": blob]))
        }
        let url = dir.appendingPathComponent("gross.he3d")
        try doc.write(to: url)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: manifestURL(url).path)[.size] as? Int)
        XCTAssertLessThanOrEqual(size, ProjectDocument.maxManifestBytes)
        XCTAssertEqual(try ProjectDocument.read(from: url), doc, "Bytes unverändert zurück")
    }
}

// MARK: – R8-3d Quellen je Kanal (v3)

final class ProjectSourcesCodecTests: XCTestCase {

    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("he3d-src-\(UUID().uuidString)")
    private let explore = ProjectDocument.World.explore(networkID: ProjectDocument.networkID(forIndex: 0))

    override func setUpWithError() throws { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func instrument(_ name: String, bytes: Int = 0) throws -> ProjectDocument.InsertSlot {
        let state = bytes == 0 ? nil
            : try PropertyListSerialization.data(fromPropertyList: ["b": Data(repeating: 7, count: bytes)], format: .binary, options: 0)
        return .init(type: ProjectDocument.instrumentType, subType: 0x696D_7073, manufacturer: 0x7465_7374,
                     name: name, version: 1, state: state)
    }

    private func edit(_ url: URL, _ change: (inout [String: Any]) -> Void) throws {
        let m = url.appendingPathComponent(ProjectDocument.manifestName)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: m)) as? [String: Any])
        change(&json)
        try JSONSerialization.data(withJSONObject: json).write(to: m)
    }

    private func rejected(_ url: URL, _ field: String, line: UInt = #line) {
        XCTAssertThrowsError(try ProjectDocument.read(from: url), line: line) { e in
            XCTAssertEqual(e as? ProjectDocument.ProjectError, .outOfRange(field), line: line)
        }
    }

    func test_roundTrip_sourcesWithState() throws {
        var doc = ProjectDocument(world: explore)
        doc.sources[0] = try instrument("Piano", bytes: 100)
        doc.sources[2] = try instrument("Lead")
        let url = dir.appendingPathComponent("a.he3d")
        try doc.write(to: url)
        XCTAssertEqual(try ProjectDocument.read(from: url), doc)
    }

    func test_v2_migratesToBuiltInSynth_butMayNotCarrySources() throws {
        let url = dir.appendingPathComponent("v2.he3d")
        try ProjectDocument(world: explore).write(to: url)
        try edit(url) { $0["version"] = 2; $0.removeValue(forKey: "sources") }
        XCTAssertEqual(try ProjectDocument.read(from: url).sources, ProjectDocument.emptySources)
        try edit(url) { $0["sources"] = NSNull() }
        rejected(url, "sources (v2)")
    }

    func test_v3_requiresSources_andRejectsBadEntries() throws {
        let url = dir.appendingPathComponent("v3.he3d")
        try ProjectDocument(world: explore).write(to: url)
        try edit(url) { $0.removeValue(forKey: "sources") }
        rejected(url, "sources")
        var ch3 = ProjectDocument(world: explore)
        ch3.sources[3] = try instrument("X")                             // CH3 wählbar (Stephan 22.11.)
        let ch3URL = dir.appendingPathComponent("ch3.he3d")
        try ch3.write(to: ch3URL)
        XCTAssertEqual(try ProjectDocument.read(from: ch3URL).sources[3]?.name, "X")
        var five = ProjectDocument(world: explore)
        five.sources.append(nil)
        XCTAssertThrowsError(try five.write(to: dir.appendingPathComponent("five.he3d")), "genau vier Quellen")
        var effect = ProjectDocument(world: explore)
        var e = try instrument("E"); e.type = ProjectDocument.effectType
        effect.sources[0] = e
        XCTAssertThrowsError(try effect.write(to: dir.appendingPathComponent("fx.he3d")), "nur aumu")
    }

    /// Ein Budget für Racks und Quellen zusammen.
    func test_stateBudget_isShared() throws {
        var doc = ProjectDocument(world: explore)
        let near = ProjectDocument.maxStateBytesPerSlot - 200
        for c in 0..<3 { doc.sources[c] = try instrument("I\(c)", bytes: near) }
        doc.inserts[0][0] = ProjectDocument.InsertSlot(type: ProjectDocument.effectType, subType: 1, manufacturer: 1, name: "FX", version: 1,
                                  state: try PropertyListSerialization.data(fromPropertyList: ["b": Data(repeating: 1, count: near)],
                                                                            format: .binary, options: 0))
        XCTAssertNoThrow(try ProjectDocument.validate(doc.inserts, sources: doc.sources), "4 × knapp 2 MiB passt")
        doc.inserts[1][0] = doc.inserts[0][0]
        XCTAssertThrowsError(try ProjectDocument.validate(doc.inserts, sources: doc.sources), "fünfter sprengt das Gesamtbudget")
    }
}
