import XCTest
@testable import HarmonyEngine3D
import HarmonyShared

// MARK: – Weltwechsel ohne Neustart (R8-UI-3)

final class WorldSwitchTests: XCTestCase {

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

    private static let exploreRequest = WorldRuntime.Request(requested: false, mapName: "", layer: "", isExternal: false)

    private static func referenceCore(_ r: WorldRuntime.Request) -> HarmonyMap? {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HarmonyShared/Resources/maps/reference-core.json")
        return try? HarmonyMapCodec.decode(from: url)
    }

    // MARK: Szene stilllegen

    /// `retire` wartet einen laufenden Frame ab und lässt danach keinen Frame
    /// und keinen neuen Treiber mehr zu.
    func test_retire_waitsForRunningFrame_thenBlocksForever() {
        let scene = HarmonyScene(network: NetworkParser.load(index: 0))
        let driver = scene.registerFrameDriver()
        let inFrame = expectation(description: "Frame läuft")
        let finished = LockedValue(false)
        DispatchQueue.global().async {
            scene.runFrame(driver: driver) {
                inFrame.fulfill()
                Thread.sleep(forTimeInterval: 0.15)
                finished.set(true)
            }
        }
        wait(for: [inFrame], timeout: 2)
        scene.retire()
        XCTAssertTrue(finished.get(), "retire kehrt erst nach dem laufenden Frame zurück")
        XCTAssertFalse(scene.runFrame(driver: driver) {}, "kein Frame mehr")
        let again = scene.registerFrameDriver()
        XCTAssertFalse(scene.runFrame(driver: again) {}, "kein neuer Treiber")
        XCTAssertTrue(scene.isRetired)
    }

    // MARK: Aufbau ≠ Aktivierung

    func test_coordinator_bindsOnlyWhenActive_andIsInertAfterDeactivate() {
        let spy = Spy(), ledger = NoteLedger(output: spy)
        let planner = ScenePlanner(ledger: ledger, clock: nil, runsTimer: false)
        let fc = FlightController()
        let world = WorldRuntime(request: Self.exploreRequest, networkIndex: 0, flightController: fc,
                                 ledger: ledger, planner: planner, config: AppModel.outputConfig)
        XCTAssertNil(world.scene.onChordActivated, "Kandidat bindet nichts")
        world.coordinator.activate()
        let chord = ChordData(name: "C", midiNotes: [60, 64, 67])
        world.scene.onChordActivated?(chord)
        XCTAssertTrue(spy.log.contains("on 0:60"), "aktiv: Akkord klingt")
        world.coordinator.deactivate()
        spy.log.removeAll()
        world.scene.onChordActivated?(ChordData(name: "D", midiNotes: [62]))
        XCTAssertEqual(spy.log, [], "entwertet: nichts mehr")
    }

    // MARK: Übergabe

    /// Eine schon gebuchte Rasternote der alten Welt wird vom Panic erfasst;
    /// danach ist nur die neue Welt aktiv.
    func test_handOver_panicsAfterBooking_oldInert_newActive() {
        let spy = Spy(), ledger = NoteLedger(output: spy)
        let clock = StepClock()
        let planner = ScenePlanner(ledger: ledger, clock: clock, runsTimer: false)
        planner.setConfig(.init(grid: .beat, bpm: 120))
        planner.tick()
        let fc = FlightController(), tm = TargetingOverlayModel()
        let old = WorldRuntime(request: Self.exploreRequest, networkIndex: 0, flightController: fc,
                               ledger: ledger, planner: planner, config: AppModel.outputConfig)
        old.coordinator.activate()
        old.scene.onChordActivated?(ChordData(name: "C", midiNotes: [60]))
        var t: Int64 = 0
        while !spy.log.contains("onAt 0:60") && t < 48_000 { t += 240; clock.current = t; planner.tick() }
        XCTAssertTrue(spy.log.contains("onAt 0:60"), "gebucht")
        let new = WorldRuntime(request: Self.exploreRequest, networkIndex: 0, flightController: fc,
                               ledger: ledger, planner: planner, config: AppModel.outputConfig)
        fc.melodyPresetName = "Alte Welt"
        WorldRuntime.handOver(from: old, to: new, ledger: ledger, flightController: fc, targetingModel: tm)
        XCTAssertEqual(spy.log.last, "panic", "Schnitt nach der Buchung erreicht Ausgang")
        XCTAssertEqual(fc.melodyPresetName, new.scene.interactionRuntime.currentMelodyPresetName,
                       "Preset-Anzeige aus der neuen Welt")
        XCTAssertTrue(old.scene.isRetired)
        XCTAssertFalse(old.coordinator.isActive)
        XCTAssertTrue(new.coordinator.isActive)
        spy.log.removeAll()
        old.scene.onChordActivated?(ChordData(name: "D", midiNotes: [62]))
        planner.tick()
        XCTAssertEqual(spy.log, [], "alte Welt bucht nichts mehr")
    }

    /// Ein HUD-Job der alten Welt, schon eingereiht, wird nach dem Wechsel verworfen.
    func test_lateHUDJob_ofOldWorld_isDropped() {
        let fc = FlightController()
        // Semaphor statt `wait(for:)`: Main blockiert, ohne die Queue
        // abzuarbeiten — der HUD-Job der alten Welt liegt danach sicher noch an.
        let done = DispatchSemaphore(value: 0)
        let settings = AppSettings.shared.currentSnapshot()           // wie der Renderpfad: Frame-Kopie
        DispatchQueue.global().async {
            fc.update(deltaTime: 0.016, autopilotTarget: nil, harmonicMagnetInfluence: nil,
                      magnetTarget: nil, autopilotNextChordName: "Alt", settings: settings)
            done.signal()
        }
        done.wait()
        fc.resetForNewWorld()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(fc.autopilotNextChord, "", "alter HUD-Stand verworfen")
        // Probe, dass der Job überhaupt etwas schreibt: ohne Wechsel kommt „Neu“ an.
        let again = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            fc.update(deltaTime: 0.016, autopilotTarget: nil, harmonicMagnetInfluence: nil,
                      magnetTarget: nil, autopilotNextChordName: "Neu", settings: settings)
            again.signal()
        }
        again.wait()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(fc.autopilotNextChord, "Neu")
    }

    // MARK: Aufbau

    func test_build_curatedExplore_appliesCuratedLayout_withoutProceduralChunks() {
        guard let idx = NetworkParser.definitions.firstIndex(where: { $0.isCurated }) else {
            return XCTFail("kein kuratiertes Netz")
        }
        let index = NetworkParser.definitions[idx].index
        let a = WorldRuntime.build(request: Self.exploreRequest, networkIndex: index)
        XCTAssertTrue(a.scene.curatedMode, "kuratiert schon beim Aufbau (auch Start)")
        // Die Aufstellung ist ein Pseudo-Chunk; prozedurale Chunks kämen dazu.
        XCTAssertEqual(a.scene.loadedChunks.count, 1, "keine prozeduralen Objekte neben der Aufstellung")
        XCTAssertFalse(a.scene.chordDataMap.isEmpty)
        let back = WorldRuntime.build(request: Self.exploreRequest, networkIndex: index)   // Rückkehr
        XCTAssertEqual(Set(a.scene.chordDataMap.keys), Set(back.scene.chordDataMap.keys))
    }

    // MARK: Auswahl

    /// A → B → A im Entprellfenster: kein Neuaufbau (kein Panic); `force` lädt neu.
    func test_gate_returnToActiveSelection_doesNotRebuild() {
        let a = Self.exploreRequest
        let b = WorldRuntime.Request(requested: true, mapName: "reference-core", layer: "functional", isExternal: false)
        var gate = WorldSwitchGate(applied: a)
        XCTAssertNil(gate.accept(a), "entprellt wieder A: nichts")
        XCTAssertEqual(gate.accept(b), b)
        XCTAssertNil(gate.accept(b))
        XCTAssertEqual(gate.accept(b, force: true), b, "bewusst neu laden")
    }

    func test_build_chosenLayer_isUsed_andLayersListed() {
        let r = WorldRuntime.Request(requested: true, mapName: "reference-core", layer: "modal", isExternal: false)
        let built = WorldRuntime.build(request: r, networkIndex: 0, loadMap: Self.referenceCore)
        XCTAssertEqual(built.info.layer, "modal")
        XCTAssertNil(built.notice)
        XCTAssertEqual(built.info.availableLayers, ["functional", "modal"])
    }

    func test_build_missingMap_fallsBackToExplore_withNotice() {
        let r = WorldRuntime.Request(requested: true, mapName: "gibt-es-nicht", layer: "functional", isExternal: false)
        let built = WorldRuntime.build(request: r, networkIndex: 0, loadMap: { _ in nil })
        XCTAssertEqual(built.info.kind, .explore)
        XCTAssertNotNil(built.notice)
    }

    func test_build_unknownLayer_usesFirstViableLayer_withNotice() throws {
        let map = try XCTUnwrap(Self.referenceCore(Self.exploreRequest))
        let r = WorldRuntime.Request(requested: true, mapName: "reference-core", layer: "gibt-es-nicht", isExternal: false)
        let built = WorldRuntime.build(request: r, networkIndex: 0, loadMap: Self.referenceCore)
        XCTAssertEqual(built.info.kind, .mapPreview)
        XCTAssertNotNil(built.notice)
        XCTAssertTrue(map.layers.map(\.id).contains(built.info.layer ?? ""))
    }

    func test_build_sameSeed_sameWorld() throws {
        let r = WorldRuntime.Request(requested: true, mapName: "reference-core", layer: "functional", isExternal: false)
        let a = WorldRuntime.build(request: r, networkIndex: 0, seed: 42, loadMap: Self.referenceCore)
        let b = WorldRuntime.build(request: r, networkIndex: 0, seed: 42, loadMap: Self.referenceCore)
        let sa = try XCTUnwrap(a.session), sb = try XCTUnwrap(b.session)
        XCTAssertEqual(sa.snapshot.nodeIDs, sb.snapshot.nodeIDs)
        let start = try XCTUnwrap(sa.snapshot.nodeIDs.first)
        var pa: [String] = [], pb: [String] = []
        var ca = start, cb = start
        for _ in 0..<20 {
            ca = sa.graphEngine.weightedChoice(from: ca)?.id ?? start; pa.append(ca)
            cb = sb.graphEngine.weightedChoice(from: cb)?.id ?? start; pb.append(cb)
        }
        XCTAssertEqual(pa, pb, "gleicher Seed → gleicher Weg")
        // Der Seed kommt wirklich an: Weg = direkt mit Seed 42 gebaute Session,
        // ein anderer Seed ergibt einen anderen Weg.
        func path(seed: UInt64) throws -> [String] {
            let map = try XCTUnwrap(Self.referenceCore(r))
            let s = try WorldSession(map: map, activeLayer: "functional", seed: seed)
            var c = start, out: [String] = []
            for _ in 0..<20 { c = s.graphEngine.weightedChoice(from: c)?.id ?? start; out.append(c) }
            return out
        }
        XCTAssertEqual(pa, try path(seed: 42))
        XCTAssertNotEqual(try path(seed: 42), try path(seed: 7), "Seed wirkt")
    }

    // MARK: Codex 937ba62

    /// reference-core plus eine leere Ebene „empty“ (gültig mit Warnung).
    private static func withEmptyLayer(_ r: WorldRuntime.Request) -> HarmonyMap? {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/HarmonyShared/Resources/maps/reference-core.json")
        guard let data = try? Data(contentsOf: url),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var layers = json["layers"] as? [[String: Any]] else { return nil }
        layers.append(["id": "empty", "name": "Empty", "relationTypes": ["V-I"]])
        json["layers"] = layers
        guard let out = try? JSONSerialization.data(withJSONObject: json) else { return nil }
        return try? HarmonyMapCodec.decode(from: out)
    }

    private func world(_ layer: String) -> WorldRuntime {
        let spy = Spy(), ledger = NoteLedger(output: spy)
        return WorldRuntime(request: .init(requested: true, mapName: "reference-core", layer: layer, isExternal: false),
                            networkIndex: 0, loadMap: Self.withEmptyLayer, flightController: FlightController(),
                            ledger: ledger, planner: ScenePlanner(ledger: ledger, clock: nil, runsTimer: false),
                            config: AppModel.outputConfig)
    }

    func test_emptyLayer_notOffered_andResolvesToActiveWorld() {
        let active = world("functional")
        XCTAssertEqual(active.info.availableLayers, ["functional", "modal"], "leere Ebene nicht zur Wahl")
        let candidate = world("empty")                                  // fällt auf functional zurück
        XCTAssertEqual(candidate.info.layer, "functional")
        XCTAssertEqual(candidate.resolved, active.resolved, "kein sichtbarer Wechsel → kein Neuaufbau")
        XCTAssertNotEqual(world("modal").resolved, active.resolved)
    }

    func test_layerChoice_onlyForLoadedMap() {
        let status = WorldStatus()
        status.update(world("functional"))
        let same = WorldRuntime.Request(requested: true, mapName: "reference-core", layer: "modal", isExternal: false)
        let other = WorldRuntime.Request(requested: true, mapName: "harmony-web-c-center", layer: "functional", isExternal: false)
        XCTAssertTrue(status.layerChoiceAvailable(for: same))
        XCTAssertFalse(status.layerChoiceAvailable(for: other), "Kartenwechsel ausstehend: Ebenenwahl gesperrt")
    }

    // MARK: Codex f75c15b

    func test_layerWrite_rechecksMap_andOverrideHidesChoice() {
        let status = WorldStatus()
        status.update(world("functional"))
        let shown = status.request
        var sel = RuntimeWorldSelection()
        sel.mode = .harmonyWeb; sel.harmonyWebMap = .referenceCore; sel.externalMapFileName = nil
        XCTAssertEqual(status.selecting(layer: "modal", shownFor: shown, in: sel, overrideActive: false)?.harmonyWebLayer,
                       "modal")
        var moved = sel
        moved.harmonyWebMap = HarmonyWebMapCatalog.allCases.first { $0 != .referenceCore } ?? .referenceCore
        XCTAssertNil(status.selecting(layer: "modal", shownFor: shown, in: moved, overrideActive: false),
                     "verspätete Aktion nach Kartenwechsel schreibt nichts")
        XCTAssertFalse(status.layerChoiceAvailable(for: shown, overrideActive: true), "Override: keine Ebenenwahl")
        XCTAssertNil(status.selecting(layer: "modal", shownFor: shown, in: sel, overrideActive: true))
    }

    func test_skippedSwitch_updatesNotice() {
        let status = WorldStatus()
        let fallback = world("gibt-es-nicht")                            // Ersatz-Layer + Meldung
        status.update(fallback)
        XCTAssertNotNil(status.notice)
        status.updateNotice(world("functional").notice)                  // Ersatzebene ausdrücklich gewählt
        XCTAssertNil(status.notice, "erledigte Warnung verschwindet")
    }
}
