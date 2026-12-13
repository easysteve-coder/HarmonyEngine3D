import XCTest
import AppKit
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – R8-3b Bedienfenster: Instanzbindung, späte Rückrufe, Ersatzliste

final class PluginWindowTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private static func desc(_ sub: OSType) -> AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: sub,
                                  componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    }
    private let delay = PluginWindowTests.desc(kAudioUnitSubType_Delay)
    private let eq = PluginWindowTests.desc(kAudioUnitSubType_NBandEQ)
    private let reverb = PluginWindowTests.desc(kAudioUnitSubType_Reverb2)

    /// Offline rendert Main selbst; das Laden eines Bedienfelds kann Main
    /// länger als die 80-ms-Rampenfrist belegen (live rendert der Audio-
    /// Thread). Die Frist selbst prüfen `InsertChainTests`.
    private func engine() -> AudioEngine {
        let ae = AudioEngine(offlineRenderingFormat: format)
        ae.withInsertChainForTest(0) { $0.fadeDeadline = 1 }
        return ae
    }

    @discardableResult
    private func apply(_ ae: AudioEngine, _ descs: [AudioComponentDescription?]) throws -> InsertChain.Result {
        var result: InsertChain.Result?
        ae.setInserts(channel: 0, descs) { result = $0 }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while result == nil, Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        return try XCTUnwrap(result)
    }

    private func spin(_ seconds: Double = 0.5, until: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while !until(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    // Instanznummern: bleiben beim Behalten, neu beim Ersetzen, weg beim Entfernen.
    func test_instances_stableWhenKept_newWhenReplaced_goneWhenRemoved() throws {
        let ae = engine()
        let a = try XCTUnwrap(try apply(ae, [delay]).editors[0])
        let b = try apply(ae, [delay, eq])
        XCTAssertEqual(b.editors[0]?.instance, a.instance, "Delay behalten")
        XCTAssertNotNil(b.editors[1])
        XCTAssertNotEqual(b.editors[1]?.instance, a.instance)
        let c = try apply(ae, [eq])
        XCTAssertNotEqual(c.editors[0]?.instance, a.instance, "ersetzt: neue Instanz")
        XCTAssertNotEqual(c.editors[0]?.instance, b.editors[1]?.instance, "EQ aus Slot 2 neu geladen")
        XCTAssertNil(c.editors[1])
        XCTAssertEqual(try apply(ae, []).editors.compactMap { $0 }.count, 0)
    }

    // Abgelehnter Umbau mit Rückfall: dieselbe Instanz bleibt verbunden.
    func test_failedRebuild_keepsInstance() throws {
        let ae = engine()
        let a = try XCTUnwrap(try apply(ae, [delay]).editors[0])
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 1 }
        let r = try apply(ae, [])
        XCTAssertNotNil(r.error)
        XCTAssertEqual(r.editors[0]?.instance, a.instance)
    }

    // Fenster mit eigenem Bedienfeld (AUDelay), gebunden an die Instanz.
    func test_open_showsPluginEditor_forConnectedInstance() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [delay]).editors[0])
        let windows = PluginWindows()
        var presented = 0
        windows.present = { _ in presented += 1 }
        windows.isConnected = { $0 == target.instance }
        windows.open(target, title: "Akkorde · 1 · AUDelay")
        windows.open(target, title: "Akkorde · 1 · AUDelay")              // läuft noch: keine zweite Anforderung
        spin(2) { windows.panelForTest(instance: target.instance) != nil }
        let panel = try XCTUnwrap(windows.panelForTest(instance: target.instance))
        XCTAssertEqual(panel.title, "Akkorde · 1 · AUDelay")
        XCTAssertFalse(windows.usesParameterListForTest(instance: target.instance))
        XCTAssertEqual(windows.panelCountForTest, 1)
        XCTAssertEqual(presented, 1)
        windows.open(target, title: "x")                                  // offen: nur nach vorn
        XCTAssertEqual(presented, 2)
        XCTAssertEqual(windows.panelCountForTest, 1)
        windows.close(instance: target.instance)
        XCTAssertNil(windows.panelForTest(instance: target.instance))
    }

    // Ohne eigenes Bedienfeld (AUReverb2): allgemeine Parameterliste.
    func test_pluginWithoutEditor_getsParameterList() throws {
        let ae = engine()
        let rr = try apply(ae, [reverb])
        let target = try XCTUnwrap(rr.editors[0])
        let windows = PluginWindows()
        windows.present = { _ in }
        windows.isConnected = { _ in true }
        windows.open(target, title: "Reverb")
        spin(2) { windows.panelForTest(instance: target.instance) != nil }
        XCTAssertNotNil(windows.panelForTest(instance: target.instance))
        XCTAssertTrue(windows.usesParameterListForTest(instance: target.instance))
        let model = PluginParameterModel(target: target)
        XCTAssertGreaterThan(model.rows.count, 0)
        // Schreiben erreicht das Plugin.
        let row = try XCTUnwrap(model.rows.first)
        let mid = (row.min + row.max) / 2
        model.set(row.id, mid)
        XCTAssertEqual(try XCTUnwrap(target.unit.parameterTree?.parameter(withAddress: row.id)).value, mid, accuracy: 1e-3)
        model.stop()
        windows.close(instance: target.instance)
    }

    // Späte Rückrufe: Fenster vor dem Rückruf geschlossen → verworfen.
    func test_closeBeforeCallback_discardsLateEditor() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [delay]).editors[0])
        let windows = PluginWindows()
        windows.present = { _ in XCTFail("darf nicht erscheinen") }
        windows.isConnected = { _ in true }
        windows.open(target, title: "t")
        windows.close(instance: target.instance)                           // Entladen vor dem Rückruf
        spin(0.5)
        XCTAssertNil(windows.panelForTest(instance: target.instance))
    }

    // Späte Rückrufe: Instanz inzwischen nicht mehr verbunden → verworfen.
    func test_instanceGoneBeforeCallback_discardsLateEditor() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [delay]).editors[0])
        let windows = PluginWindows()
        windows.present = { _ in XCTFail("darf nicht erscheinen") }
        var connected = true
        windows.isConnected = { _ in connected }
        windows.open(target, title: "t")
        connected = false
        spin(0.5)
        XCTAssertNil(windows.panelForTest(instance: target.instance))
        // Danach öffnet eine neue Anforderung nicht (nicht verbunden).
        windows.open(target, title: "t")
        spin(0.3)
        XCTAssertEqual(windows.panelCountForTest, 0)
    }

    // Modell → Fenster: Ersetzen schließt das Fenster der alten Instanz; das
    // Öffnen nimmt die verbundene, nicht die gewünschte Instanz.
    func test_model_closesWindowOfReplacedInstance_opensConnectedOne() throws {
        let ae = engine()
        let model = ChannelStripModel(host: ae, catalog: [])
        let windows = PluginWindows()
        windows.present = { _ in }
        windows.isConnected = { [weak model] in model?.isConnected(instance: $0) ?? false }
        model.editors = windows
        let delayEntry = PluginEntry(name: "AUDelay", manufacturer: "Apple", description: delay)
        let eqEntry = PluginEntry(name: "AUNBandEQ", manufacturer: "Apple", description: eq)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let settle = { (cond: () -> Bool) in
            let end = Date().addingTimeInterval(5)
            while !cond(), Date() < end {
                _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
                RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            }
        }
        model.set(channel: 0, slot: 0, plugin: delayEntry)
        settle { model.strips[0].slots[0].editor != nil }
        let first = try XCTUnwrap(model.strips[0].slots[0].editor)
        model.openEditor(channel: 0, slot: 0)
        spin(2) { windows.panelForTest(instance: first.instance) != nil }
        XCTAssertNotNil(windows.panelForTest(instance: first.instance))
        model.set(channel: 0, slot: 0, plugin: eqEntry)
        // Während des Ladens: verbunden ist noch der Delay; Öffnen zeigt ihn.
        XCTAssertEqual(model.strips[0].slots[0].editor?.instance, first.instance)
        settle { (model.strips[0].slots[0].editor?.instance).map { $0 != first.instance } ?? false }
        XCTAssertNil(windows.panelForTest(instance: first.instance), "Fenster der ersetzten Instanz zu")
        let second = try XCTUnwrap(model.strips[0].slots[0].editor)
        model.openEditor(channel: 0, slot: 0)
        spin(2) { windows.panelForTest(instance: second.instance) != nil }
        XCTAssertNotNil(windows.panelForTest(instance: second.instance))
        model.set(channel: 0, slot: 0, plugin: nil)
        settle { model.strips[0].slots[0].editor == nil }
        XCTAssertEqual(windows.panelCountForTest, 0, "Entladen schließt")
    }

    // MARK: – Codex 18d2769

    private func wiredModel(_ ae: AudioEngine) -> (ChannelStripModel, PluginWindows) {
        ae.withInsertChainForTest(1) { $0.fadeDeadline = 1 }
        let model = ChannelStripModel(host: ae, catalog: [])
        let windows = PluginWindows()
        windows.present = { _ in }
        windows.isConnected = { [weak model] in model?.isConnected(instance: $0) ?? false }
        model.editors = windows
        return (model, windows)
    }

    private func settle(_ ae: AudioEngine, _ cond: () -> Bool) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while !cond(), Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }

    /// Rendern, ohne Main laufen zu lassen (Main-Nachrichten bleiben liegen).
    private func renderUntil(_ ae: AudioEngine, _ cond: () -> Bool) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while !cond(), Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    /// P1: zwei Kanäle, je eigenes Fenster; Entladen von CH1 lässt CH0 offen.
    func test_twoChannels_ownEditors_unloadOneKeepsOther() throws {
        let ae = engine()
        let (model, windows) = wiredModel(ae)
        let d = PluginEntry(name: "AUDelay", manufacturer: "Apple", description: delay)
        model.set(channel: 0, slot: 0, plugin: d)
        model.set(channel: 1, slot: 0, plugin: d)
        settle(ae) { model.strips[0].slots[0].editor != nil && model.strips[1].slots[0].editor != nil }
        let a = try XCTUnwrap(model.strips[0].slots[0].editor)
        let b = try XCTUnwrap(model.strips[1].slots[0].editor)
        XCTAssertNotEqual(a.instance, b.instance, "über alle Kanäle eindeutig")
        model.openEditor(channel: 0, slot: 0)
        spin(2) { windows.panelForTest(instance: a.instance) != nil }
        model.openEditor(channel: 1, slot: 0)
        spin(2) { windows.panelForTest(instance: b.instance) != nil }
        XCTAssertEqual(windows.panelCountForTest, 2, "CH1 fordert ein eigenes Fenster an")
        model.set(channel: 1, slot: 0, plugin: nil)
        settle(ae) { model.strips[1].slots[0].editor == nil && model.strips[1].slots[0].display == .empty }
        XCTAssertNil(windows.panelForTest(instance: b.instance))
        XCTAssertNotNil(windows.panelForTest(instance: a.instance), "CH0 bleibt offen")
        windows.close(instance: a.instance)
    }

    /// P2: Fenster offen, Instanz auf dem Graph entladen, neuer Wunsch B
    /// lädt noch (Ergebnis der Entfernung veraltet): Fenster trotzdem zu,
    /// Ziel weg — über die Lebenszyklusmeldung.
    func test_unloadedWhileNewerWishLoads_closesViaLifecycle() throws {
        let ae = engine()
        let (model, windows) = wiredModel(ae)
        model.set(channel: 0, slot: 0, plugin: PluginEntry(name: "AUDelay", manufacturer: "Apple", description: delay))
        settle(ae) { model.strips[0].slots[0].editor != nil }
        let a = try XCTUnwrap(model.strips[0].slots[0].editor)
        model.openEditor(channel: 0, slot: 0)
        spin(2) { windows.panelForTest(instance: a.instance) != nil }
        XCTAssertNotNil(windows.panelForTest(instance: a.instance))
        let hold = DispatchSemaphore(value: 0)
        ae.withInsertChainForTest(0) { $0.holdLoadForTest = hold }
        model.set(channel: 0, slot: 0, plugin: nil)                        // Entfernen (ohne Laden)
        renderUntil(ae) { !a.liveness.isAlive }                            // Graph entlädt; Main sieht es noch nicht
        XCTAssertFalse(a.liveness.isAlive, "Graph hat A entladen")
        // Erst jetzt auf Main B wählen: das Ergebnis der Entfernung ist damit veraltet.
        model.set(channel: 0, slot: 1, plugin: PluginEntry(name: "AUNBandEQ", manufacturer: "Apple", description: eq))
        spin(0.2)
        XCTAssertNil(windows.panelForTest(instance: a.instance), "Fenster zu, obwohl B noch lädt")
        XCTAssertNil(model.strips[0].slots[0].editor)
        XCTAssertFalse(model.isConnected(instance: a.instance))
        hold.signal()
        settle(ae) { model.strips[0].slots[1].editor != nil }
    }

    /// P2: Anforderung läuft, Instanz wird entladen: später Rückruf öffnet nichts.
    func test_retiredBeforeCallback_discardsEditor() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [delay]).editors[0])
        let windows = PluginWindows()
        windows.present = { _ in XCTFail("darf nicht erscheinen") }
        windows.isConnected = { _ in true }                               // Anzeige noch „verbunden“
        windows.open(target, title: "t")
        var removed: InsertChain.Result?
        ae.setInserts(channel: 0, []) { removed = $0 }
        renderUntil(ae) { !target.liveness.isAlive }                       // Graph entlädt, Main steht
        XCTAssertFalse(target.liveness.isAlive)
        _ = removed
        spin(0.5)
        XCTAssertNil(windows.panelForTest(instance: target.instance))
    }

    /// P3: überholter Beobachter-Rückruf zeigt den aktuellen Wert.
    func test_parameterList_staleObserver_showsCurrentValue() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [reverb]).editors[0])
        let model = PluginParameterModel(target: target)
        let row = try XCTUnwrap(model.rows.first)
        let param = try XCTUnwrap(target.unit.parameterTree?.parameter(withAddress: row.id))
        let low = row.min + (row.max - row.min) * 0.25, high = row.min + (row.max - row.min) * 0.8
        param.setValue(low, originator: nil)                               // Beobachter: Rückruf „low“ → Main-Schlange
        Thread.sleep(forTimeInterval: 0.05)                                // Rückruf liegt sicher auf Main
        model.set(row.id, high)                                            // Nutzer setzt danach
        spin(0.2)                                                          // jetzt kommt der alte Rückruf an
        XCTAssertEqual(model.rows.first?.value ?? .nan, high, accuracy: 1e-3, "kein alter Wert stehen geblieben")
        XCTAssertEqual(param.value, high, accuracy: 1e-3)
        model.stop()
    }

    // MARK: – Codex fc30866 P2-Rest

    /// Entladen während des Fensteraufbaus (nach der Rückrufprüfung, vor
    /// dem Zeigen): vorbereitetes Fenster verworfen.
    func test_retiredDuringBuild_discardsPreparedPanel() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [reverb]).editors[0])     // Parameterliste
        let windows = PluginWindows()
        windows.present = { _ in XCTFail("darf nicht erscheinen") }
        windows.isConnected = { _ in true }
        var built = false
        windows.afterBuildForTest = { built = true; target.liveness.retire() }   // Graph entlädt jetzt
        windows.open(target, title: "t")
        spin(2) { built }
        spin(0.1)
        XCTAssertTrue(built)
        XCTAssertNil(windows.panelForTest(instance: target.instance))
        XCTAssertFalse(windows.usesParameterListForTest(instance: target.instance))
    }

    /// Offene Parameterliste nach dem Entladen: Schreiben und Auffrischen verworfen.
    func test_parameterList_afterRetire_ignoresAccess() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [reverb]).editors[0])
        let model = PluginParameterModel(target: target)
        let row = try XCTUnwrap(model.rows.first)
        let param = try XCTUnwrap(target.unit.parameterTree?.parameter(withAddress: row.id))
        let before = param.value
        target.liveness.retire()
        model.set(row.id, row.min + (row.max - row.min) * 0.9)
        XCTAssertEqual(param.value, before, accuracy: 1e-6, "kein Schreiben nach dem Entladen")
        param.setValue(row.min, originator: nil)
        model.refresh(row.id)
        XCTAssertEqual(model.rows.first?.value ?? .nan, before, accuracy: 1e-6, "kein Auffrischen")
        model.stop()
    }

    /// `openEditor` nach Entwertung (Meldung noch nicht auf Main): nichts angefordert.
    func test_openEditor_afterRetire_beforeLifecycleMessage_requestsNothing() throws {
        let ae = engine()
        let model = ChannelStripModel(host: ae, catalog: [])
        final class Spy: PluginEditorWindows {
            var opened = 0
            func open(_ target: InsertChain.EditorTarget, title: String) { opened += 1 }
            func close(instance: UInt64) {}
        }
        let spy = Spy()
        model.editors = spy
        model.set(channel: 0, slot: 0, plugin: PluginEntry(name: "AUDelay", manufacturer: "Apple", description: delay))
        settle(ae) { model.strips[0].slots[0].editor != nil }
        let target = try XCTUnwrap(model.strips[0].slots[0].editor)
        target.liveness.retire()                                           // Graph entwertet, Main weiß es noch nicht
        model.openEditor(channel: 0, slot: 0)
        XCTAssertEqual(spy.opened, 0)
    }

    /// Nach dem Entladen bleibt der Parameterbaum des Ziels lesbar.
    func test_targetKeepsOwnerAlive_afterChainReleasedIt() throws {
        let ae = engine()
        let target = try XCTUnwrap(try apply(ae, [reverb]).editors[0])
        let count = target.unit.parameterTree?.allParameters.count ?? 0
        try apply(ae, [])
        XCTAssertFalse(target.liveness.isAlive)
        XCTAssertEqual(target.unit.parameterTree?.allParameters.count ?? 0, count, "Baum intakt")
        XCTAssertGreaterThan(count, 0)
        // Ob das Ziel der letzte Halter ist, ist nicht belegt: nach dem
        // Entladen hält noch etwas anderes (Engine/Autorelease) die Instanz.
    }

    // MARK: – Codex d8de31b: Fenster hält den Besitzer bis zum Aufräumen

    private final class WeakBox { weak var unit: AVAudioUnit? }

    /// Ziel ohne anderen Halter (eigenes Test-AU, kein Graph, kein Modell),
    /// natives Editor-Double ohne eigenen Verweis.
    private func openDetached(_ windows: PluginWindows, _ weakBox: WeakBox) -> UInt64 {
        let liveness = InsertChain.Liveness()
        let id: UInt64 = 9_000 + UInt64.random(in: 0..<1000)
        autoreleasepool {
            let unit = AVAudioUnitEQ(numberOfBands: 1)
            weakBox.unit = unit
            windows.open(InsertChain.EditorTarget(instance: id, component: unit.audioComponentDescription, owner: PluginHandle(unit), liveness: liveness), title: "t")
        }
        return id
    }

    private func nativeWindows() -> PluginWindows {
        let windows = PluginWindows()
        windows.present = { _ in }
        windows.isConnected = { _ in true }
        windows.requestEditorForTest = { _, done in done(NSViewController(nibName: nil, bundle: nil)) }
        return windows
    }

    func test_nativePanel_holdsOwnerUntilCleanup_onClose() throws {
        let windows = nativeWindows()
        let weakBox = WeakBox()
        let id = openDetached(windows, weakBox)
        spin(1) { windows.panelForTest(instance: id) != nil }
        XCTAssertNotNil(windows.panelForTest(instance: id))
        XCTAssertNotNil(weakBox.unit, "offenes Fenster hält die Instanz")
        var aliveDuringCleanup: Bool?
        windows.duringCleanupForTest = { _ in aliveDuringCleanup = weakBox.unit != nil }
        windows.close(instance: id)
        XCTAssertEqual(aliveDuringCleanup, true, "beim Lösen des Controllers noch gültig")
        spin(0.1)
        XCTAssertNil(weakBox.unit, "danach freigegeben (Fenster war letzter Halter)")
    }

    func test_nativePanel_holdsOwnerUntilCleanup_onUserClose() throws {
        let windows = nativeWindows()
        let weakBox = WeakBox()
        let id = openDetached(windows, weakBox)
        spin(1) { windows.panelForTest(instance: id) != nil }
        var aliveDuringCleanup: Bool?
        windows.duringCleanupForTest = { _ in aliveDuringCleanup = weakBox.unit != nil }
        windows.panelForTest(instance: id)?.performClose(nil)              // Nutzer schließt
        spin(0.2) { aliveDuringCleanup != nil }
        XCTAssertEqual(aliveDuringCleanup, true)
        spin(0.1)
        XCTAssertNil(weakBox.unit)
        XCTAssertNil(windows.panelForTest(instance: id))
    }
}
