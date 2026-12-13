import XCTest
import AVFoundation
import AudioToolbox
@testable import HarmonyEngine3D

// MARK: – R8-3a Kanalzug: Umbau-Rampe und Uhrknoten (Produktgraph, offline)

final class ChannelStripTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    private func render(_ ae: AudioEngine, _ frames: AVAudioFrameCount, times: Int = 1) throws {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        for _ in 0..<times { XCTAssertEqual(try ae.renderOfflineForTest(frames: frames, into: buffer), .success) }
    }

    func test_everyChannelHasAFade_inTheChainFormat() {
        let ae = AudioEngine(offlineRenderingFormat: format)
        for ch in 0..<4 {
            let fade = ae.fadeForTest(channel: ch)
            XCTAssertNotNil(fade, "CH\(ch)")
            XCTAssertEqual(fade?.outputBusses[0].format.sampleRate, 48_000)
        }
        XCTAssertEqual(ae.graphSampleRatesForTest, [48_000], "Rampen ohne eigene Wandlung")
    }

    /// Quittung erst, wenn der Renderpfad die Rampe (10 ms = 480 Samples)
    /// tatsächlich durchlaufen hat — Wandzeit allein genügt nicht.
    func test_fadeToken_isConfirmedByRenderOnly() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        try render(ae, 512)
        let fade = try XCTUnwrap(ae.fadeForTest(channel: 0))
        let silent = fade.request(silent: true)
        Thread.sleep(forTimeInterval: 0.05)
        XCTAssertFalse(fade.reached(silent), "ohne Render keine Quittung")
        try render(ae, 256)
        XCTAssertFalse(fade.reached(silent), "256 < 480 Samples: Rampe läuft noch")
        try render(ae, 256)
        XCTAssertTrue(fade.reached(silent))
        let open = fade.request(silent: false)
        XCTAssertNotEqual(open, silent)
        try render(ae, 512)
        XCTAssertTrue(fade.reached(open))
        XCTAssertEqual(fade.request(silent: false), open, "gleiche Anforderung → gleiches Token")
    }

    /// Ein abgetrennter CH0 (Umbau) hält die Uhr nicht an: Uhrknoten an Bus 0.
    func test_clockKeepsRunning_whenCH0IsDisconnected() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let clock = try XCTUnwrap(ae.audioClock)
        try render(ae, 512)
        let before = try XCTUnwrap(clock.snapshot())
        ae.disconnectSynthForTest(channel: 0)
        try render(ae, 512, times: 3)
        let after = try XCTUnwrap(clock.snapshot())
        XCTAssertEqual(after.sampleTime, before.sampleTime + 3 * 512, "Uhr läuft lückenlos weiter")
        XCTAssertEqual(after.epoch, before.epoch, "kein Zeitbruch")
        XCTAssertEqual(ae.epochProbesForTest[1].value, after.epoch, "Folger sehen dieselbe Epoche")
    }
}

// MARK: – R8-3a Steuerseite (graphQueue)

final class GraphControlTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    /// Fader von Main: Wert kommt über die Steuerseite an (Vorbedingung in
    /// `applyFX` prüft die Queue), die Umbau-Rampe bleibt unberührt.
    func test_faderFromMain_reachesNode_viaGraphQueue_fadeUntouched() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let fade = try XCTUnwrap(ae.fadeForTest(channel: 1))
        let silent = fade.request(silent: true)
        var cfg = ChannelFXConfig.bassDefaults
        cfg.channelVolume = 0.25
        ae.applyEffectConfigBass(cfg)
        XCTAssertEqual(ae.channelGainForTest(1), ae.linearVolumeForTest(0.25), accuracy: 1e-6)
        XCTAssertEqual(fade.request(silent: true), silent, "Fader hebt die Stummanforderung nicht auf")
    }

    /// Konfigurationswechsel von einem fremden Thread: Neustart auf der Steuerseite.
    func test_configurationChange_fromBackgroundThread_restartsOnGraphQueue() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let done = expectation(description: "gemeldet")
        DispatchQueue.global().async { ae.simulateConfigurationChangeForTest(); done.fulfill() }
        wait(for: [done], timeout: 2)
        XCTAssertTrue(ae.isEngineRunningForTest)
    }
}

// MARK: – R8-3a Insert-Kette (Produktgraph, offline, Apple-Effekt)

final class InsertChainTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                  componentSubType: kAudioUnitSubType_Delay,
                                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                                  componentFlags: 0, componentFlagsMask: 0)
    private let bandpass = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                     componentSubType: kAudioUnitSubType_BandPassFilter,
                                                     componentManufacturer: kAudioUnitManufacturer_Apple,
                                                     componentFlags: 0, componentFlagsMask: 0)

    /// Rendern bis zum Ergebnis (der Umbau wartet auf die Render-Quittung).
    @discardableResult
    private func apply(_ ae: AudioEngine, channel: Int = 0, _ descs: [AudioComponentDescription?],
                       render: Bool = true) -> InsertChain.Result? {
        var result: InsertChain.Result?
        ae.setInserts(channel: channel, descs) { result = $0 }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while result == nil, Date() < end {
            if render { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        return result
    }

    /// Effektivwert über `seconds` gerenderten Ausgang.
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

    func test_insertAndRemove_appleDelay_inChainFormat() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let r = try XCTUnwrap(apply(ae, [delay]))
        guard case .active? = r.slots?[0] else { return XCTFail("\(String(describing: r.slots))") }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.count, 1)
        XCTAssertEqual(ae.graphSampleRatesForTest, [48_000], "Insert ohne eigene Wandlung")
        let removed = try XCTUnwrap(apply(ae, []))
        XCTAssertEqual(removed.slots, Array(repeating: .empty, count: 4))
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }, [])
    }

    /// Gehaltene Note über Einsetzen und Entfernen: sie klingt weiter und
    /// endet über ihr Off (kein Hänger). Gegenprobe ohne Off: bleibt laut.
    func test_heldNoteAcrossRebuild_releasesByItsOff() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        ae.noteOn(channel: 0, note: 60, velocity: 110)
        let before = try rms(ae, seconds: 0.2)
        XCTAssertGreaterThan(before, 1e-3, "Note klingt")
        apply(ae, [delay, bandpass])
        apply(ae, [delay])                          // Delay lässt das trockene Signal durch
        let during = try rms(ae, seconds: 0.2)
        // Relativ: der Raum-Send umgeht die Rampe und klänge auch bei
        // geschlossenem Kanal leise weiter (Vertrag 5).
        XCTAssertGreaterThan(during, before * 0.5, "klingt nach dem Umbau weiter (trocken)")
        ae.noteOff(channel: 0, note: 60)
        // Verlauf statt fester Schwelle: der Delay-Insert (1 s, 50 %
        // Rückkopplung) klingt lange aus; eine hängende Note hielte ihren Pegel.
        _ = try rms(ae, seconds: 3)
        let t1 = try rms(ae, seconds: 0.5)
        _ = try rms(ae, seconds: 3)
        let t2 = try rms(ae, seconds: 0.5)
        XCTAssertLessThan(t2, t1 * 0.5, "klingt weiter ab: kein Hänger")
        XCTAssertLessThan(t2, before * 0.05)
    }

    func test_heldNoteWithoutOff_staysAudible_measureIsMeaningful() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        ae.noteOn(channel: 0, note: 60, velocity: 110)
        let before = try rms(ae, seconds: 0.2)
        apply(ae, [delay])
        _ = try rms(ae, seconds: 3)
        let t1 = try rms(ae, seconds: 0.5)
        _ = try rms(ae, seconds: 3)
        let t2 = try rms(ae, seconds: 0.5)
        XCTAssertGreaterThan(t2, t1 * 0.5, "ohne Off hält sie ihren Pegel — das Maß trennt")
        XCTAssertGreaterThan(t2, before * 0.05)
        ae.allNotesOff()
    }

    /// Fällige Rasternote im Umbaufenster: kein Zeitbruch (Uhr läuft), der
    /// Termin wird ausgeführt statt verworfen; der Nachbarkanal bleibt offen.
    func test_dueNoteDuringRebuild_noTimeBreak_neighbourUntouched() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let clock = try XCTUnwrap(ae.audioClock)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        let now = try XCTUnwrap(clock.snapshot())
        ae.scheduleForTest(channel: 0, on: true, note: 64, due: now.sampleTime + 600, epoch: now.epoch, strike: 7)
        ae.scheduleForTest(channel: 0, on: false, note: 64, due: now.sampleTime + 6_000, epoch: now.epoch, strike: 7)
        ae.flushCommandsForTest()
        let neighbour = try XCTUnwrap(ae.fadeForTest(channel: 2))
        let open = neighbour.request(silent: false)
        apply(ae, [delay])
        _ = try ae.renderOfflineForTest(frames: 4096, into: buffer)
        _ = try ae.renderOfflineForTest(frames: 4096, into: buffer)
        XCTAssertEqual(ae.scheduleForTest(channel: 0)?.staleStarts, 0, "kein verworfener Termin")
        XCTAssertEqual(ae.scheduleForTest(channel: 0)?.count, 0, "On und Off ausgeführt")
        XCTAssertEqual(clock.snapshot()?.epoch, now.epoch, "kein Zeitbruch")
        XCTAssertTrue(neighbour.reached(open))
        XCTAssertEqual(neighbour.request(silent: false), open, "CH2 nie stummgeschaltet")
    }

    func test_rejectedEdge_buildsChainWithoutThatSlot() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        ae.withInsertChainForTest(0) { $0.failConnectForTest = [1] }
        let r = try XCTUnwrap(apply(ae, [delay, bandpass]))
        guard case .active? = r.slots?[0] else { return XCTFail("Slot 0") }
        XCTAssertEqual(r.slots?[1], .unavailable(reason: "Verbindung abgelehnt"))
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.count, 1)
        let fade = try XCTUnwrap(ae.fadeForTest(channel: 0))
        XCTAssertEqual(fade.requested & 1, 0, "Rampe nach dem Umbau auf „offen“ angefordert")
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 1024, into: buffer)
        XCTAssertTrue(fade.reached(fade.requested), "und vom Render erreicht")
    }

    /// Laufende Engine, aber kein Render: Umbau abgebrochen, Kette unverändert.
    func test_noRender_abortsRebuild_chainUnchanged() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        apply(ae, [delay])
        ae.withInsertChainForTest(0) { $0.fadeDeadline = 0.03 }
        let r = try XCTUnwrap(apply(ae, [bandpass], render: false))
        XCTAssertEqual(r.error, "keine Audioverarbeitung – erneut versuchen")
        guard case .active(let name)? = r.slots?[0] else { return XCTFail("verbundener Stand: alter Effekt") }
        XCTAssertNotEqual(name, "AUBandpass", "zeigt den tatsächlich verbundenen Effekt")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.count, 1, "alter Effekt bleibt verbunden")
        let fade = try XCTUnwrap(ae.fadeForTest(channel: 0))
        XCTAssertEqual(fade.requested & 1, 0, "nach dem Abbruch auf „offen“ angefordert")
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 1024, into: buffer)
        XCTAssertTrue(fade.reached(fade.requested), "und vom Render erreicht")
    }

    /// Während eines Umbaus: der neueste Auftrag gilt, ein überholter meldet nil.
    func test_queuedRequests_latestWins() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        var results: [Int: InsertChain.Result] = [:]
        ae.setInserts(channel: 0, [delay]) { results[1] = $0 }
        ae.setInserts(channel: 0, [bandpass]) { results[2] = $0 }
        ae.setInserts(channel: 0, [bandpass, delay]) { results[3] = $0 }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while results.count < 3, Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 256, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertNil(results[1]?.slots, "überholt während des Ladens: verdrahtet nicht")
        XCTAssertNil(results[2]?.slots, "überholt")
        XCTAssertEqual(results[3]?.slots?.prefix(2).filter { if case .active = $0 { return true }; return false }.count, 2)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.count, 2)
    }
}

// MARK: – Codex-Diffprüfung 69b9137 (Rückfall, überholte Aufträge, Timeout-Zustand)

final class InsertChainReviewTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                  componentSubType: kAudioUnitSubType_Delay,
                                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                                  componentFlags: 0, componentFlagsMask: 0)

    @discardableResult
    private func apply(_ ae: AudioEngine, _ descs: [AudioComponentDescription?], render: Bool = true) -> InsertChain.Result? {
        var result: InsertChain.Result?
        ae.setInserts(channel: 0, descs) { result = $0 }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while result == nil, Date() < end {
            if render { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        return result
    }

    /// P1: Entfernen, aber Synth → Rampe abgelehnt: alte Kette bleibt verbunden.
    func test_bypassRejected_restoresPreviousChain() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        apply(ae, [delay])
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 1 }
        let r = try XCTUnwrap(apply(ae, []))
        XCTAssertEqual(r.error, "Verbindung abgelehnt – vorherige Kette bleibt")
        guard case .active? = r.slots?[0] else { return XCTFail("alter Effekt gemeldet") }
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }?.count, 1, "Delay wieder verbunden")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, true)
    }

    /// P1: auch die Rückverdrahtung scheitert: Kanalfehler statt Erfolg.
    func test_bypassAndRestoreRejected_reportsChannelError() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 3 }
        let r = try XCTUnwrap(apply(ae, [delay]))                          // Slot scheitert → Bypass scheitert
        XCTAssertEqual(r.error, "Kanal ohne Signalweg – erneut versuchen")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, false)
    }

    /// P2: Laden von A hängt, B „alles entfernen“ kommt: A verdrahtet nie.
    func test_supersededLoad_neverWires() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let hold = DispatchSemaphore(value: 0)
        ae.withInsertChainForTest(0) { $0.holdLoadForTest = hold }
        var first: InsertChain.Result?, second: InsertChain.Result?
        ae.setInserts(channel: 0, [delay]) { first = $0 }
        ae.flushGraphForTest()
        ae.setInserts(channel: 0, []) { second = $0 }
        ae.flushGraphForTest()
        hold.signal()                                                     // A lädt jetzt fertig
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while second == nil, Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 256, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        XCTAssertNotNil(first)
        XCTAssertNil(first?.slots, "A überholt")
        XCTAssertEqual(second?.slots, Array(repeating: .empty, count: 4))
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.wiredNamesForTest }, [])
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, true)
    }

    /// P3: Entfernen ohne Render: Effekt bleibt verbunden und wird so gemeldet, mit Fehler.
    func test_removalTimeout_reportsStillConnected_withError() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        apply(ae, [delay])
        ae.withInsertChainForTest(0) { $0.fadeDeadline = 0.03 }
        let r = try XCTUnwrap(apply(ae, [], render: false))
        XCTAssertEqual(r.error, "keine Audioverarbeitung – erneut versuchen")
        guard case .active? = r.slots?[0] else { return XCTFail("noch verbunden") }
        XCTAssertGreaterThanOrEqual(r.latency, 0)
    }
}

// MARK: – Codex 69b9137 P4: Kanalwerte vor den ersten Noten (Schranke)

final class GraphBarrierTests: XCTestCase {
    func test_awaitGraph_appliesQueuedChannelValues_evenWhenQueueIsHeld() {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        ae.holdGraphForTest(seconds: 0.15)                              // verzögerte Steuerseite
        var cfg = ChannelFXConfig.chordToneDefaults
        cfg.channelVolume = 0                                           // Projekt mit CH3 stumm
        ae.applyEffectConfigChordTone(cfg)
        ae.awaitGraph()
        XCTAssertEqual(ae.channelGainUnsyncedForTest(3), 0, "Wert steht, bevor die Welt Noten startet")
    }
}

// MARK: – Codex-Nachprüfung f0d7c4d (kein Signalweg, frische Marke)

final class InsertChainRecoveryTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                  componentSubType: kAudioUnitSubType_Delay,
                                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                                  componentFlags: 0, componentFlagsMask: 0)

    @discardableResult
    private func apply(_ ae: AudioEngine, _ descs: [AudioComponentDescription?]) -> InsertChain.Result? {
        var result: InsertChain.Result?
        ae.setInserts(channel: 0, descs) { result = $0 }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while result == nil, Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 256, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        return result
    }

    /// Bypass, Rückverdrahtung und zweiter Bypass scheitern: kein Signalweg,
    /// alter Effekt gelöst; „Erneut versuchen“ repariert nachweislich.
    func test_noSignalPath_releasesOldUnits_retryReallyReconnects() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        apply(ae, [delay])
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 3 }
        let failed = try XCTUnwrap(apply(ae, []))
        XCTAssertEqual(failed.error, "Kanal ohne Signalweg – erneut versuchen")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, false)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.attachedInsertCountForTest }, 0, "aufgegebener Effekt gelöst")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.noSignalPath }, true)
        let retried = try XCTUnwrap(apply(ae, []))                        // gleiche Belegung: kein Schnellpfad
        XCTAssertNil(retried.error)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, true, "Synth wieder an der Rampe")
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.noSignalPath }, false)
    }

    /// Zweiter Bypass gelingt: Meldung sagt „ohne Effekte“, alter Effekt gelöst.
    func test_secondBypassSucceeds_reportsDryChannel() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        apply(ae, [delay])
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 2 }
        let r = try XCTUnwrap(apply(ae, []))
        XCTAssertEqual(r.error, "Verbindung abgelehnt – Kanal ohne Effekte")
        XCTAssertEqual(r.slots, Array(repeating: .empty, count: 4))
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, true)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.attachedInsertCountForTest }, 0)
    }

    /// Nach einem Neustart zählt eine alte Quittung nicht: frische Marke,
    /// erst ein neuer Renderblock quittiert.
    func test_freshToken_needsNewRender() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let fade = try XCTUnwrap(ae.fadeForTest(channel: 0))
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let old = fade.request(silent: true)
        _ = try ae.renderOfflineForTest(frames: 1024, into: buffer)
        XCTAssertTrue(fade.reached(old))
        XCTAssertEqual(fade.request(silent: true), old, "gewöhnlich: gleiche Marke")
        let reached = LockedValue<Bool?>(nil)                         // Abschluss läuft auf der Steuerseite
        ae.withInsertChainForTest(0) { chain in chain.waitForSilenceAfterRestartForTest { reached.set($0) } }
        let fresh = fade.requested
        XCTAssertNotEqual(fresh, old)
        XCTAssertFalse(fade.reached(fresh), "ohne neuen Render keine Quittung")
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        ae.flushGraphForTest()
        XCTAssertNil(reached.get(), "wartet weiter auf Render")
        _ = try ae.renderOfflineForTest(frames: 1024, into: buffer)
        XCTAssertTrue(fade.reached(fresh))
        let end = Date().addingTimeInterval(1)
        while reached.get() == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)); ae.flushGraphForTest() }
        XCTAssertEqual(reached.get(), true)
    }
}

// MARK: – Codex ddc1831 P1: CH0 ohne Pfad, Uhr und CH1 laufen, Reparatur

final class ChannelGapRejoinTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                  componentSubType: kAudioUnitSubType_Delay,
                                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                                  componentFlags: 0, componentFlagsMask: 0)

    @discardableResult
    private func apply(_ ae: AudioEngine, _ descs: [AudioComponentDescription?]) -> InsertChain.Result? {
        var result: InsertChain.Result?
        ae.setInserts(channel: 0, descs) { result = $0 }
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(5)
        while result == nil, Date() < end {
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        return result
    }

    private func peak(_ b: AVAudioPCMBuffer) -> Float {
        guard let d = b.floatChannelData else { return 0 }
        var m: Float = 0
        for i in 0..<Int(b.frameLength) { m = max(m, abs(d[0][i])) }
        return m
    }

    func test_repairedChannel_playsNewlyBookedNote_inUnchangedEpoch() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let clock = try XCTUnwrap(ae.audioClock)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(ae.epochProbesForTest[0].value, 1)
        // CH0 ohne Signalweg (Slot, Bypass und zweiter Bypass abgelehnt).
        ae.withInsertChainForTest(0) { $0.failFadeEdgeForTest = 3 }
        XCTAssertEqual(apply(ae, [delay])?.error, "Kanal ohne Signalweg – erneut versuchen")
        // Altbestand: Termin in der Lücke (fällt in die Zeit ohne Pull).
        let gapDue = try XCTUnwrap(clock.snapshot()).sampleTime + 1024
        ae.scheduleForTest(channel: 0, on: true, note: 64, due: gapDue, epoch: 1, strike: 7)
        ae.flushCommandsForTest()
        for _ in 0..<8 { _ = try ae.renderOfflineForTest(frames: 512, into: buffer) }   // Uhr + CH1 laufen
        XCTAssertEqual(clock.snapshot()?.epoch, 1, "kein globaler Bruch")
        XCTAssertEqual(ae.epochProbesForTest[1].value, 1)
        // Codex 0d8c74c: alter Start über den echten Buchungsweg, Befehlsseite
        // hängt über den Wiedereinstieg hinweg.
        let release = DispatchSemaphore(value: 0)
        ae.holdCommandsForTest(until: release)
        ae.scheduleNoteOn(channel: 0, note: 65, velocity: 100, at: PlanInstant(sample: gapDue + 256, epoch: 1, hostTicks: 0),
                          strike: 9, holdSeconds: 0, replacing: 0)
        // Reparatur.
        XCTAssertNil(apply(ae, [])?.error)
        XCTAssertEqual(ae.withInsertChainForTest(0) { $0.fadeIsFedForTest }, true)
        // Erster Block nach dem Wiederanschließen: noch ohne gültige Zeit
        // (beobachtet im Offline-Graphen), ab dem zweiten dabei.
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(ae.epochProbesForTest[0].value, 1, "CH0 wieder in der laufenden Epoche")
        let sched = try XCTUnwrap(ae.scheduleForTest(channel: 0))
        XCTAssertEqual(sched.staleStarts, 1, "Termin aus der Lücke nicht nachgeholt")
        XCTAssertEqual(sched.lateEvents, 0)
        for _ in 0..<4 { _ = try ae.renderOfflineForTest(frames: 512, into: buffer) }
        XCTAssertLessThan(peak(buffer), 1e-4, "nichts klingt aus der Lücke")
        XCTAssertEqual(ae.gapGenerationForTest(channel: 0), 1, "Wiedereinstieg erkannt")
        // Befehlsseite frei: die alte Buchung kommt erst jetzt an — verworfen.
        release.signal()
        ae.flushCommandsForTest()
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(sched.staleStarts, 2, "verzögert zugestellte alte Buchung verworfen")
        XCTAssertLessThan(peak(buffer), 1e-4)
        // Frisch nach der Reparatur gebucht, gleiches vergangenes Ziel
        // (Tastenschranke): spielt verspätet, wird nicht verworfen.
        ae.scheduleNoteOn(channel: 0, note: 67, velocity: 100, at: PlanInstant(sample: gapDue + 256, epoch: 1, hostTicks: 0),
                          strike: 10, holdSeconds: 0, replacing: 0)
        ae.flushCommandsForTest()
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(sched.staleStarts, 2)
        XCTAssertEqual(sched.lateEvents, 1, "verspätet ausgeführt")
        XCTAssertGreaterThan(peak(buffer), 1e-3, "frischer Start klingt")
        // Off dazu (echter Buchungsweg) löst ihn.
        let offDue = try XCTUnwrap(clock.snapshot()).sampleTime + 512 + 10
        ae.scheduleNoteOff(channel: 0, note: 67, at: PlanInstant(sample: offDue, epoch: 1, hostTicks: 0), strike: 10)
        ae.flushCommandsForTest()
        // Akkordkanal + Raum klingen lange aus (~4 s): ohne Off bliebe der
        // Pegel bei ~0,03 stehen.
        for _ in 0..<400 { _ = try ae.renderOfflineForTest(frames: 512, into: buffer) }
        XCTAssertEqual(sched.count, 0)
        XCTAssertLessThan(peak(buffer), 1e-4, "Off ausgeführt, Release abgeklungen")
        // Neu gebuchte Note für die unveränderte Epoche läuft am Ziel.
        let due = try XCTUnwrap(clock.snapshot()).sampleTime + 1024 + 100   // im zweiten Block
        ae.scheduleForTest(channel: 0, on: true, note: 60, due: due, epoch: 1, strike: 8)
        ae.flushCommandsForTest()
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(sched.count, 1, "wartet auf sein Ziel")
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(sched.count, 0, "am Ziel ausgeführt")
        XCTAssertEqual(sched.staleStarts, 2, "nicht verworfen (2 = die beiden Lückenstarts)")
        XCTAssertGreaterThan(peak(buffer), 1e-3, "CH0 klingt")
        ae.allNotesOff()
    }
}
