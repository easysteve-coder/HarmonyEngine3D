import XCTest
import Combine
import simd
import HarmonyShared
@testable import HarmonyEngine3D

// R8-0a — Thread-Grenzen Grafik ↔ Main ↔ Gamepad.
//
// Geprüft wird am Produktionsweg: Einstellungsänderung über AppSettings,
// Frame über HarmonyScene.advanceFrame (dieselbe Reihenfolge wie der
// Renderer-Delegate), L1/R1 über den Render-Befehlsweg, Sensorwerte über die
// reinen Funktionen des Motion-Handlers. Ein echter GCController lässt sich in
// Tests nicht erzeugen: Anschluss/Abzug/Identität sind hier NICHT abgedeckt.

final class ThreadBoundaryTests: XCTestCase {

    private var restore: [() -> Void] = []

    override func tearDown() {
        restore.reversed().forEach { $0() }
        restore.removeAll()
        super.tearDown()
    }

    /// Setzt eine Einstellung und stellt sie nach dem Test wieder her.
    private func change<T>(_ keyPath: ReferenceWritableKeyPath<AppSettings, T>, to value: T) {
        let settings = AppSettings.shared
        let old = settings[keyPath: keyPath]
        restore.append { settings[keyPath: keyPath] = old }
        settings[keyPath: keyPath] = value
    }

    // MARK: – Einstellungskopie

    /// Eine einzelne Änderung kommt sofort als NEUER Wert in der Kopie an.
    func test_singleChange_isPublishedAsNewValue() {
        let before = AppSettings.shared.currentSnapshot().flight.autopilotEnabled
        let generation = AppSettings.shared.snapshotMailbox.generation
        change(\.flight.autopilotEnabled, to: !before)
        XCTAssertEqual(AppSettings.shared.currentSnapshot().flight.autopilotEnabled, !before)
        XCTAssertGreaterThan(AppSettings.shared.snapshotMailbox.generation, generation)
    }

    /// Gegenprobe zum früheren Fehler: wer im `$`-Sink (willSet) die Property
    /// neu liest, sieht den ALTEN Wert. Genau so lasen die alten
    /// Flight-/MIDI-Snapshots. Bleibt dieser Test grün, ist die Begründung für
    /// den didSet-Weg weiterhin gültig.
    func test_counterexample_readingInWillSetSinkSeesOldValue() {
        let before = AppSettings.shared.flight.autopilotEnabled
        var readInSink: Bool?
        var emitted: Bool?
        let c = AppSettings.shared.$flight.dropFirst().sink { value in
            emitted = value.autopilotEnabled
            readInSink = AppSettings.shared.flight.autopilotEnabled
        }
        change(\.flight.autopilotEnabled, to: !before)
        c.cancel()
        XCTAssertEqual(emitted, !before)
        XCTAssertEqual(readInSink, before, "willSet-Lesen liefert den alten Wert")
    }

    /// Flug und Szene sehen im selben Frame dieselbe Kopie; eine Änderung
    /// mitten im Frame wirkt erst ab dem nächsten Frame.
    func test_changeDuringFrame_takesEffectNextFrame() {
        let scene = HarmonyScene(network: NetworkParser.load(index: 0))
        let before = AppSettings.shared.flight.autopilotEnabled
        scene.beginFrame()
        change(\.flight.autopilotEnabled, to: !before)
        XCTAssertEqual(scene.settings.flight.autopilotEnabled, before, "laufender Frame bleibt beim alten Stand")
        scene.beginFrame()
        XCTAssertEqual(scene.settings.flight.autopilotEnabled, !before, "nächster Frame hat den neuen Stand")
    }

    /// Kantenanzeige: die Änderung erzeugt beim Kopienvergleich genau einen
    /// Neuaufbau-Befehl; ohne Änderung keinen.
    func test_edgeToggle_isDerivedFromSnapshotDiff() {
        let a = SettingsSnapshot.defaults
        var b = a
        b.render.showNetworkEdges.toggle()
        let changed = HarmonyScene.renderCommands(settingsChangedFrom: a, to: b)
        XCTAssertEqual(changed.count, 1)
        if case .edgeRebuild = changed.first {} else { XCTFail("erwartet .edgeRebuild") }

        var c = b
        c.render.chordRadius += 1   // nicht kantenrelevant
        XCTAssertTrue(HarmonyScene.renderCommands(settingsChangedFrom: b, to: b).isEmpty)
        XCTAssertTrue(HarmonyScene.renderCommands(settingsChangedFrom: b, to: c).isEmpty)
    }

    // MARK: – L1/R1 über den Render-Befehlsweg

    /// Der Wechsel wirkt erst beim Frame, nicht beim Tastendruck; zwei
    /// gegenläufige Drücke vor einem Frame werden je genau einmal und in
    /// Reihenfolge angewendet.
    func test_melodyPresetStep_appliesOnlyOnFrame_inOrder() {
        let scene = HarmonyScene(network: NetworkParser.load(index: 0))
        var announced: [String] = []
        scene.onMelodyPresetChanged = { announced.append($0) }
        let start = scene.currentMelodyPresetName

        scene.requestMelodyPresetStep(+1)
        scene.requestMelodyPresetStep(+1)
        scene.requestMelodyPresetStep(-1)
        XCTAssertEqual(scene.currentMelodyPresetName, start, "vor dem Frame unverändert")
        XCTAssertTrue(announced.isEmpty)

        scene.advanceFrame(cameraPosition: .zero, deltaTime: 1.0 / 60.0)
        XCTAssertEqual(announced.count, 3, "jeder Druck genau einmal")
        XCTAssertEqual(announced.last, announced.first, "+1 +1 −1 endet bei +1")
        XCTAssertEqual(scene.currentMelodyPresetName, announced.first)
        XCTAssertNotEqual(scene.currentMelodyPresetName, start)

        scene.advanceFrame(cameraPosition: .zero, deltaTime: 1.0 / 60.0)
        XCTAssertEqual(announced.count, 3, "kein zweites Anwenden")
    }

    // MARK: – Reihenfolge der Render-Befehle

    /// Ein in einer fremden Phase liegender Befehl behält seinen Platz vor
    /// später zugelassenen Befehlen derselben Phase. Im alten Ablauf wurde er
    /// hinten in die gemeinsame Inbox zurückgestellt und konnte so von einem
    /// jüngeren L1/R1 oder Netzwechsel überholt werden (Codex-Befund).
    func test_schedule_deferredCommandKeepsItsPlace() {
        var schedule = RenderCommandSchedule()
        schedule.admit([.melodyPresetStep(+1), .edgeRebuild])
        XCTAssertTrue(schedule.take(phase: .end).isEmpty)        // nichts fällig, nichts verschoben
        schedule.admit([.melodyPresetStep(-1)])                  // jüngerer Befehl
        let top = schedule.take(phase: .top).compactMap { cmd -> Int? in
            if case .melodyPresetStep(let d) = cmd { return d } else { return nil }
        }
        XCTAssertEqual(top, [+1, -1], "älterer Druck zuerst")
        XCTAssertEqual(schedule.take(phase: .postChunks).count, 1)
        XCTAssertTrue(schedule.pending.isEmpty)
    }

    func test_commandPhases_matchDrainPoints() {
        XCTAssertEqual(RenderCommand.reload.phase, .top)
        XCTAssertEqual(RenderCommand.melodyPresetStep(1).phase, .top)
        XCTAssertEqual(RenderCommand.edgeRebuild.phase, .postChunks)
        XCTAssertEqual(RenderCommand.visibilityRebuild.phase, .end)
    }

    // MARK: – Genau ein Frame-Treiber

    func test_onlyLatestFrameDriverAdvancesScene() {
        let scene = HarmonyScene(network: NetworkParser.load(index: 0))
        let a = scene.registerFrameDriver()
        let b = scene.registerFrameDriver()
        var ran: [String] = []
        XCTAssertFalse(scene.runFrame(driver: a) { ran.append("a") }, "abgelöster Treiber")
        XCTAssertTrue(scene.runFrame(driver: b) { ran.append("b") })
        scene.releaseFrameDriver(a)                                   // verspätete Abmeldung
        XCTAssertTrue(scene.runFrame(driver: b) { ran.append("b") }, "fremde Abmeldung löst b nicht ab")
        scene.releaseFrameDriver(b)
        XCTAssertFalse(scene.runFrame(driver: b) { ran.append("b") })
        XCTAssertEqual(ran, ["b", "b"])
    }

    /// Ein laufender Frame des alten Treibers überlappt nie mit dem Frame des
    /// neuen, auch wenn der Wechsel mitten im alten Frame passiert.
    func test_frameDriverSwitchDuringFrame_framesNeverOverlap() {
        let scene = HarmonyScene(network: NetworkParser.load(index: 0))
        let old = scene.registerFrameDriver()
        let inside = LockedValue(0)
        let maxInside = LockedValue(0)
        let oldStarted = DispatchSemaphore(value: 0)
        let oldDone = expectation(description: "alter Frame fertig")
        Thread {
            scene.runFrame(driver: old) {
                inside.mutate { $0 += 1 }; maxInside.mutate { $0 = max($0, inside.get()) }
                oldStarted.signal()
                Thread.sleep(forTimeInterval: 0.05)
                inside.mutate { $0 -= 1 }
            }
            oldDone.fulfill()
        }.start()
        oldStarted.wait()
        let new = scene.registerFrameDriver()
        scene.runFrame(driver: new) {
            inside.mutate { $0 += 1 }; maxInside.mutate { $0 = max($0, inside.get()) }
            inside.mutate { $0 -= 1 }
        }
        wait(for: [oldDone], timeout: 2)
        XCTAssertEqual(maxInside.get(), 1, "nie zwei Frames gleichzeitig")
    }

    // MARK: – Nebenläufigkeit wie im Produkt (für TSan)

    /// Ein Hintergrund-Thread treibt Frames wie der SceneKit-Render-Thread,
    /// während Main Einstellungen schreibt, L1/R1 einreiht und die Stick-Kopie
    /// liest. Ohne die R8-0a-Grenzen meldet der Thread Sanitizer hier
    /// Datenwettläufe; ohne TSan prüft der Test nur, dass nichts hängt oder
    /// abstürzt und jeder Druck genau einmal ankommt.
    func test_concurrentFramesAndMainWrites_noLostPresetSteps() {
        let scene = HarmonyScene(network: NetworkParser.load(index: 0))
        let announcedLock = NSLock()
        var announced = 0
        scene.onMelodyPresetChanged = { _ in announcedLock.lock(); announced += 1; announcedLock.unlock() }

        let stop = LockedValue(false)
        let renderDone = expectation(description: "Render-Thread beendet")
        let render = Thread {
            while !stop.get() {
                scene.advanceFrame(cameraPosition: SIMD3(0, 0, 0), deltaTime: 1.0 / 120.0)
            }
            scene.advanceFrame(cameraPosition: SIMD3(0, 0, 0), deltaTime: 1.0 / 120.0)  // Rest einsammeln
            renderDone.fulfill()
        }
        render.start()

        let before = AppSettings.shared.render.morphingIntensity
        restore.append { AppSettings.shared.render.morphingIntensity = before }
        let presses = 200
        for i in 0..<presses {
            AppSettings.shared.render.morphingIntensity = Double(i % 10) / 10.0
            scene.requestMelodyPresetStep(i.isMultiple(of: 2) ? +1 : -1)
            _ = scene.nearestChordNotes
            _ = AppSettings.shared.currentSnapshot()
        }
        stop.set(true)
        wait(for: [renderDone], timeout: 10)

        announcedLock.lock(); let count = announced; announcedLock.unlock()
        XCTAssertEqual(count, presses, "jeder Druck genau einmal angewendet")
    }

    // MARK: – Sensorwerte des Motion-Handlers

    func test_tilt_usesGravityWithFusion_accelerationOnBluetooth_nilForZero() {
        let g = SIMD2<Float>(0.2, -0.3), a = SIMD2<Float>(0.5, 0.1)
        XCTAssertEqual(GamepadController.tilt(hasGravity: true,  gravity: g, acceleration: a), g)
        XCTAssertEqual(GamepadController.tilt(hasGravity: false, gravity: g, acceleration: a), a)
        XCTAssertNil(GamepadController.tilt(hasGravity: false, gravity: g, acceleration: .zero))
    }

    func test_sensorCCs_switchesAreIndependent_andMappingMatchesBestand() {
        func cfg(sensor: Bool, gyro: Bool, rotation: Bool) -> MidiRuntimeConfigSnapshot {
            MidiRuntimeConfigSnapshot(gyroSensitivity: 1, sensorEnabled: sensor, gyroEnabled: gyro,
                                      rotationEnabled: rotation, sensorMidiChannel: 0,
                                      gyroRollCC: 20, gyroPitchCC: 21, rotationCC: 22)
        }
        let tilt = SIMD2<Float>(1, -1)

        XCTAssertTrue(GamepadController.sensorCCs(tilt: tilt, rotationMagnitude: 1,
                                                  config: cfg(sensor: false, gyro: true, rotation: true)).isEmpty)

        let rotationOnly = GamepadController.sensorCCs(tilt: nil, rotationMagnitude: 0.5,
                                                       config: cfg(sensor: true, gyro: true, rotation: true))
        XCTAssertEqual(rotationOnly.map(\.cc), [22], "Rotation scheitert nicht an fehlender Neigung")
        XCTAssertEqual(rotationOnly.first?.value, 63)

        let gyroOnly = GamepadController.sensorCCs(tilt: tilt, rotationMagnitude: 1,
                                                   config: cfg(sensor: true, gyro: true, rotation: false))
        XCTAssertEqual(gyroOnly.map(\.cc), [20, 21])
        XCTAssertEqual(gyroOnly.map(\.value), [127, 0])

        XCTAssertEqual(GamepadController.sensorCCValue(0), 63)
        XCTAssertEqual(GamepadController.rotationMagnitude(3, 0, 0), 1)
        XCTAssertEqual(GamepadController.rotationMagnitude(30, 0, 0), 1, "auf 1 begrenzt")
    }
}
