import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – R8-3d Quellwechsel in der Engine (Impuls-AU, Offline-Produktgraph)

final class SourceSwitchTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    private func binding(_ ae: AudioEngine) throws -> (InstrumentBinding, ImpulseInstrumentAU) {
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let done = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; done.fulfill() }
        wait(for: [done], timeout: 5)
        let u = try XCTUnwrap(unit)
        let b = try XCTUnwrap(InstrumentBinding(unit: u, clock: ae.audioClock, sampleRate: 48_000))
        return (b, try XCTUnwrap(u.auAudioUnit as? ImpulseInstrumentAU))
    }

    private func pump(_ ae: AudioEngine, render: Bool = true, seconds: Double = 5, _ cond: () -> Bool) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(seconds)
        while !cond(), Date() < end {
            if render { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }

    private func level(_ ae: AudioEngine, blocks: Int = 20) -> Float {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var peak: Float = 0
        for _ in 0..<blocks {
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            let p = buffer.floatChannelData![0]
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(p[i])) }
        }
        return peak
    }

    private func switchTo(_ ae: AudioEngine, _ choice: AudioEngine.SourceChoice, render: Bool = true) -> InsertChain.Result?? {
        var out: InsertChain.Result??
        ae.switchSource(channel: 0, to: choice) { out = .some($0) }
        pump(ae, render: render) { out != nil }
        return out
    }

    /// Synth → AU → Synth: Noten gehen an die gültige Quelle; die alte
    /// AU bekommt beim Weggang Offs + CC 123 und (hinter der Stille) CC 120,
    /// wird abgebaut; der Synth klingt danach wieder.
    func test_synthToInstrumentAndBack() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        _ = level(ae, blocks: 2)
        ae.noteOn(channel: 0, note: 60, velocity: 110, strike: 1)          // Synth klingt
        XCTAssertGreaterThan(level(ae), 1e-3)
        let (b, au) = try binding(ae)
        let r1 = try XCTUnwrap(switchTo(ae, .instrument(b)))
        XCTAssertNotNil(r1?.slots)
        XCTAssertTrue(ae.sourceForTest(channel: 0) === b.unit)
        ae.noteOn(channel: 0, note: 64, velocity: 100, strike: 2)
        _ = level(ae, blocks: 2)
        XCTAssertEqual(au.log.messages, ["on64"], "Note an die neue Quelle")
        var retired = false
        ae.onBindingRetired = { _ in retired = true }
        let r2 = try XCTUnwrap(switchTo(ae, .synth))
        XCTAssertNotNil(r2?.slots)
        pump(ae) { retired }
        XCTAssertTrue(retired, "Bindung abgebaut")
        XCTAssertEqual(au.log.messages, ["on64", "off64", "cc123", "cc120"])
        // Der Synth-Schnitt wurde vor dem Abziehen übergeben: bei der Rückkehr
        // lebt kein alter Ton wieder auf (sonst Ausklang von 60 hörbar).
        // Gemessen am Synth selbst (Kanal-Delays/Hall klingen hinter der
        // Rampe nach und zählen nicht).
        _ = level(ae, blocks: 1)
        XCTAssertEqual(ae.synthSilentForTest(channel: 0), true, "kein alter Synth-Ton nach der Rückkehr")
        ae.noteOn(channel: 0, note: 67, velocity: 110, strike: 3)
        XCTAssertGreaterThan(level(ae), 1e-3, "Synth spielt wieder")
    }

    /// Eine vor dem Wechsel gebuchte Note (alte Generation) erreicht keine Quelle.
    func test_bookingFromOldGeneration_isDropped() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        _ = level(ae, blocks: 2)
        let (b, au) = try binding(ae)
        let snap = try XCTUnwrap(ae.audioClock?.snapshot())
        ae.scheduleNoteOn(channel: 0, note: 70, velocity: 100,
                          at: PlanInstant(sample: snap.sampleTime + 48_000, epoch: snap.epoch, hostTicks: 0),
                          strike: 9, holdSeconds: 0, replacing: 0)       // gebucht unter Generation 1
        _ = try XCTUnwrap(switchTo(ae, .instrument(b)))
        _ = level(ae, blocks: 120)                                       // über das Ziel hinaus
        XCTAssertFalse(au.log.messages.contains("on70"), "alte Buchung nicht an die neue Quelle")
    }

    /// Ohne Render (keine Stille bestätigt) kein Umbau; mit Render fertig.
    func test_switchWaitsForConfirmedSilence() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        _ = level(ae, blocks: 2)
        let (b, _) = try binding(ae)
        var out: InsertChain.Result??
        ae.switchSource(channel: 0, to: .instrument(b)) { out = .some($0) }
        pump(ae, render: false, seconds: 0.5) { out != nil }
        XCTAssertTrue(out == nil, "wartet auf bestätigte Stille")
        XCTAssertFalse(ae.sourceForTest(channel: 0) === b.unit)
        pump(ae) { out != nil }
        XCTAssertTrue(ae.sourceForTest(channel: 0) === b.unit)
    }
}

// MARK: – Panic auf Instrument-Quelle

extension SourceSwitchTests {

    /// Mit Render: Offs/CC 123 + CC 120 quittiert, Kanal bleibt offen.
    /// Ohne Render (keine Quittung): Kanal stumm und gemeldet; ein
    /// Kettenauftrag öffnet nicht; erst der Quellwechsel hebt es auf.
    func test_panicOnInstrument_acked_or_muted() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!, frameCapacity: 4096)!
        func render(_ n: Int) { for _ in 0..<n { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) } }
        func spin(_ s: Double, render r: Bool) {
            let end = Date().addingTimeInterval(s)
            while Date() < end { if r { render(1) }; RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        }
        render(2)
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let made = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; made.fulfill() }
        wait(for: [made], timeout: 5)
        let b = try XCTUnwrap(InstrumentBinding(unit: try XCTUnwrap(unit), clock: ae.audioClock, sampleRate: 48_000))
        let au = try XCTUnwrap(unit?.auAudioUnit as? ImpulseInstrumentAU)
        var switched = false
        ae.switchSource(channel: 0, to: .instrument(b)) { _ in switched = true }
        while !switched { render(1); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        var muted: [Int] = []
        ae.onChannelMuted = { muted.append($0) }
        ae.panicAckTimeout = 0.2

        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        render(2)
        ae.allNotesOff()
        spin(0.5, render: true)
        XCTAssertEqual(au.log.messages, ["on60", "off60", "cc123", "cc120"])
        XCTAssertEqual(muted, [], "quittiert: offen")
        XCTAssertFalse(ae.isMutedForTest(channel: 0))

        ae.allNotesOff(channel: 0)
        spin(0.5, render: false)                                         // Render steht: keine Quittung
        XCTAssertEqual(muted, [0], "ohne Quittung stumm und gemeldet")
        XCTAssertTrue(ae.isMutedForTest(channel: 0))
        var racked = false                                               // Kettenauftrag öffnet nicht
        let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_Delay,
                                              componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        ae.setInserts(channel: 0, [delay]) { _ in racked = true }
        while !racked { render(1); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        XCTAssertEqual((ae.fadeForTest(channel: 0)?.requested ?? 0) & 1, 1, "Rampe bleibt zu")
        var back = false
        ae.switchSource(channel: 0, to: .synth) { _ in back = true }
        while !back { render(1); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        XCTAssertFalse(ae.isMutedForTest(channel: 0), "Quellwechsel hebt auf")
    }
}

// MARK: – Codex 0173821: Renderfehler, CC-120-Ordnung, Unverbundene Altquelle

extension SourceSwitchTests {

    private func instrumentOn0(_ ae: AudioEngine) throws -> (InstrumentBinding, ImpulseInstrumentAU) {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let made = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; made.fulfill() }
        wait(for: [made], timeout: 5)
        let b = try XCTUnwrap(InstrumentBinding(unit: try XCTUnwrap(unit), clock: ae.audioClock, sampleRate: 48_000))
        var switched = false
        ae.switchSource(channel: 0, to: .instrument(b)) { _ in switched = true }
        while !switched { _ = try ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        return (b, try XCTUnwrap(unit?.auAudioUnit as? ImpulseInstrumentAU))
    }

    private func spin(_ ae: AudioEngine, _ seconds: Double) {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
    }

    /// P1: Panic im gescheiterten Zyklus zugestellt, Folgezyklen erfolgreich —
    /// trotzdem keine Quittung; der Kanal wird stumm gehalten, und ein
    /// Wechsel weg von der gestörten Bindung hängt nicht.
    func test_renderErrorAfterPanic_noAck_mutes_switchStillCompletes() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        ae.panicAckTimeout = 0.2
        var muted: [Int] = []
        ae.onChannelMuted = { muted.append($0) }
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        au.failures.remaining = 1
        ae.allNotesOff()
        spin(ae, 0.6)
        XCTAssertTrue(au.log.messages.contains("cc120"), "im gescheiterten Zyklus zugestellt")
        XCTAssertTrue(b.isFaulted)
        XCTAssertEqual(muted, [0], "keine Quittung trotz erfolgreicher Folgezyklen → stumm")
        var back = false
        ae.switchSource(channel: 0, to: .synth) { _ in back = true }
        let end = Date().addingTimeInterval(5)
        while !back, Date() < end { spin(ae, 0.01) }
        XCTAssertTrue(back, "Wechsel weg von der gestörten Bindung endet")
        XCTAssertFalse(ae.isMutedForTest(channel: 0))
    }

    /// P2: frisches On direkt nach Panic — CC 120 kommt vor dem On, nicht danach.
    func test_panicSoundOff_precedesFreshOn() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (_, au) = try instrumentOn0(ae)
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        ae.allNotesOff()
        ae.noteOn(channel: 0, note: 67, velocity: 100, strike: 2)         // derselbe Ausschnitt
        spin(ae, 0.1)
        let m = au.log.messages
        let cc = try XCTUnwrap(m.lastIndex(of: "cc120")), on = try XCTUnwrap(m.lastIndex(of: "on67"))
        XCTAssertLessThan(cc, on, "CC 120 vor dem neuen On: \(m)")
    }

    /// P2: Klangparameter, während ein Instrument spielt, füllen den ruhenden
    /// Synth-Ring nicht; nach der Rückkehr klingt der erste Anschlag.
    func test_paramsWhileInstrument_doNotFillIdleSynthRing() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        _ = try instrumentOn0(ae)
        var cfg = ChannelFXConfig.chordDefaults
        for i in 0..<400 {                                               // mehr als der Ring fasst
            cfg.channelVolume = Float(i % 40) / 40 + 0.01
            ae.applyEffectConfigChord(cfg)
        }
        ae.flushGraphForTest()
        var back = false
        ae.switchSource(channel: 0, to: .synth) { _ in back = true }
        // Rendern nur, bis die Route wieder auf dem Synth liegt: der erste
        // Anschlag erreicht den Ring, bevor der Synth je wieder gezogen wurde.
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        while !(ae.routes.route(0)?.target is SynthNode) {
            _ = try ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        while !back { RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        ae.noteOn(channel: 0, note: 60, velocity: 110, strike: 9)
        ae.flushCommandsForTest()
        spin(ae, 0.05)
        XCTAssertEqual(ae.synthSilentForTest(channel: 0), false, "erster Anschlag nach Rückkehr klingt")
    }

    /// P1: ein Insert-Auftrag während des Wechsels überholt ihn nicht — der
    /// Wechsel endet mit der neuen Quelle, der Insert-Auftrag danach.
    func test_insertJobDuringSwitch_doesNotOvertakeSource() throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let ae = AudioEngine(offlineRenderingFormat: fmt)
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let made = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; made.fulfill() }
        wait(for: [made], timeout: 5)
        let b = try XCTUnwrap(InstrumentBinding(unit: try XCTUnwrap(unit), clock: ae.audioClock, sampleRate: 48_000))
        let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_Delay,
                                              componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        // Laufender Insert-Auftrag → Quellauftrag wartet → neuer Insert-Auftrag
        // (darf den wartenden Quellauftrag nicht ersetzen) …
        var first: InsertChain.Result?
        ae.setInserts(channel: 0, [delay]) { first = $0 }
        var switched: InsertChain.Result??
        ae.switchSource(channel: 0, to: .instrument(b)) { switched = .some($0) }
        var racked: InsertChain.Result?
        ae.setInserts(channel: 0, [delay, delay]) { racked = $0 }
        _ = first
        let end = Date().addingTimeInterval(5)
        while (switched == nil || racked == nil), Date() < end {
            _ = try ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        let s = try XCTUnwrap(switched)
        XCTAssertNotNil(s?.slots, "Wechsel nicht überholt")
        XCTAssertTrue(ae.sourceForTest(channel: 0) === b.unit, "neue Quelle verbunden")
        guard case .active = racked?.slots?[1] else { return XCTFail("Insert danach: \(String(describing: racked?.slots))") }
    }
}

// MARK: – Codex db504ea: Off im Fehlerzyklus, Panic an gleicher Ringposition, ohne Rampe

extension SourceSwitchTests {

    /// P1: gewöhnliches Off im Fehlerzyklus → Kanal selbständig stumm,
    /// neue Noten erreichen die gestörte Bindung nicht; Wechsel weg gelingt
    /// auch bei dauerndem Fehler (Rampe läuft weiter).
    func test_offInFaultCycle_mutesItself_blocksNewNotes_switchAwayUnderPersistentError() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        var muted: [Int] = []
        ae.onChannelMuted = { muted.append($0) }
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        au.failures.remaining = 1
        ae.noteOff(channel: 0, note: 60, strike: 1)                      // kein Panic
        spin(ae, 0.3)
        XCTAssertTrue(b.isFaulted)
        XCTAssertEqual(muted, [0], "ohne Panic selbständig stumm")
        XCTAssertTrue(ae.isMutedForTest(channel: 0))
        ae.noteOn(channel: 0, note: 62, velocity: 100, strike: 2)
        spin(ae, 0.05)
        XCTAssertFalse(au.log.messages.contains("on62"), "gestörte Bindung bekommt keine neuen Noten")
        au.failures.remaining = 1_000_000                                // dauernder Fehler
        var back = false
        ae.switchSource(channel: 0, to: .synth) { _ in back = true }
        let end = Date().addingTimeInterval(5)
        while !back, Date() < end { spin(ae, 0.01) }
        XCTAssertTrue(back, "Wechsel weg trotz dauerndem Fehler")
        au.failures.remaining = 0
        ae.noteOn(channel: 0, note: 64, velocity: 110, strike: 3)
        spin(ae, 0.05)
        XCTAssertEqual(ae.synthSilentForTest(channel: 0), false, "Synth spielt wieder")
    }

    /// P2: zweiter Panic ohne Ring-Eintrag seit dem ersten (gleiche
    /// Schreibposition) — CC 120 trotzdem vor dem frischen On.
    func test_repeatedPanicAtSameRingPosition_soundOffPrecedesFreshOn() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (_, au) = try instrumentOn0(ae)
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        ae.allNotesOff()
        spin(ae, 0.05)                                                   // erster Schnitt abgearbeitet
        ae.allNotesOff()                                                 // gleiche Schreibposition
        ae.noteOn(channel: 0, note: 69, velocity: 100, strike: 2)
        spin(ae, 0.1)
        let m = au.log.messages
        let cc = try XCTUnwrap(m.lastIndex(of: "cc120")), on = try XCTUnwrap(m.lastIndex(of: "on69"))
        XCTAssertLessThan(cc, on, "CC 120 vor dem neuen On: \(m)")
    }

    /// P2: Kanal ohne Rampe — gewünschter Synth gilt als geprüfter Stand;
    /// ein nicht herstellbares Instrument nimmt den Kanal aus dem Routing.
    func test_noFade_synthConfirmed_instrumentRemovesRoute() throws {
        AudioEngine.failFadesForTest = [2]
        defer { AudioEngine.failFadesForTest = [] }
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        spin(ae, 0.02)
        XCTAssertNil(ae.fadeForTest(channel: 2))
        var r1: InsertChain.Result??
        ae.switchSource(channel: 2, to: .synth) { r1 = .some($0) }
        while r1 == nil { spin(ae, 0.01) }
        XCTAssertNotNil(r1??.slots, "direkter Synth bestätigt")
        let b = try XCTUnwrap(ChannelSourceModelTests.bindingOrNil())
        var r2: InsertChain.Result??
        ae.switchSource(channel: 2, to: .instrument(b)) { r2 = .some($0) }
        while r2 == nil { spin(ae, 0.01) }
        XCTAssertNil(r2!, "ohne Rampe kein Instrument")
        var muted = false
        ae.muteChannel(2) { muted = true }
        while !muted { spin(ae, 0.01) }
        XCTAssertNil(ae.routes.route(2)?.target, "aus dem Notenrouting genommen")
        spin(ae, 0.5)                                                    // Ausklang des Schnitts
        ae.noteOn(channel: 2, note: 72, velocity: 110, strike: 5)
        spin(ae, 0.05)
        XCTAssertEqual(ae.synthSilentForTest(channel: 2), true, "keine Note mehr am direkt verbundenen Synth")
        // Codex a4a5241 P2: ausdrücklich „Eigener Synth“ → Direktkante geprüft,
        // neu geroutet; die erste neue Note erreicht den Synth.
        var r3: InsertChain.Result??
        ae.switchSource(channel: 2, to: .synth) { r3 = .some($0) }
        while r3 == nil { spin(ae, 0.01) }
        XCTAssertNotNil(r3??.slots, "Synth-Rückkehr bestätigt")
        XCTAssertTrue(ae.routes.route(2)?.target is SynthNode)
        ae.noteOn(channel: 2, note: 74, velocity: 110, strike: 6)
        spin(ae, 0.05)
        XCTAssertEqual(ae.synthSilentForTest(channel: 2), false, "erste neue Note im Synth")
    }

    /// P2 (Codex a4a5241): Panic und frisches On treffen zwischen dem Lesen
    /// der Panic-ID und dem Ausschnitt ein — CC 120 vor dem On, das On
    /// bleibt stehen (kein Off im Folgeblock).
    func test_panicBetweenIdReadAndDrain_freshOnSurvives() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (_, au) = try instrumentOn0(ae)
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        var fired = false
        InstrumentBinding.testHookBeforeDrain = {
            guard !fired else { return }
            fired = true
            ae.allNotesOff()
            ae.noteOn(channel: 0, note: 71, velocity: 100, strike: 2)
            ae.flushCommandsForTest()                                    // beides im Ring, bevor ausgeschnitten wird
        }
        defer { InstrumentBinding.testHookBeforeDrain = nil }
        spin(ae, 0.1)
        XCTAssertTrue(fired)
        let m = au.log.messages
        let cc = try XCTUnwrap(m.lastIndex(of: "cc120")), on = try XCTUnwrap(m.lastIndex(of: "on71"))
        XCTAssertLessThan(cc, on, "CC 120 vor dem frischen On: \(m)")
        XCTAssertFalse(m[on...].contains("off71"), "frisches On wird nicht nachträglich gelöscht: \(m)")
    }

    /// Ersatzweg: Ring voll → Panic per ID nach dem Ausschnitt; Offs,
    /// CC 123, CC 120 kommen, die Quittung auch.
    func test_panicWithFullRing_usesFallback_andAcks() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        for i in 0..<300 { ae.noteOff(channel: 0, note: UInt8(70 + i % 10), strike: 0) }   // Ring füllen (ohne Render)
        ae.flushCommandsForTest()
        var id: Int64 = 0
        ae.runOnCommandQueueForTest { id = b.requestPanic() }
        XCTAssertEqual(b.panicFallbacksForTest, 1, "Ring voll: Ersatzweg")
        spin(ae, 0.1)
        XCTAssertTrue(b.isAcked(panic: id))
        XCTAssertTrue(au.log.messages.contains("cc120"))
        XCTAssertTrue(au.log.messages.contains("off60"))
    }

    /// P2 (Codex 2ca1dce): Ersatzweg bei vollem Ring — Panic trifft kurz vor
    /// dem Ausschnitt ein, das frische On kommt in den nächsten Block; es
    /// bleibt stehen (Panic läuft am abdeckenden Schnitt, nicht danach).
    func test_fullRingFallback_freshOnInNextBlockSurvives() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        for i in 0..<300 { ae.noteOff(channel: 0, note: UInt8(70 + i % 10), strike: 0) }   // Ring voll
        ae.flushCommandsForTest()
        var id: Int64 = 0
        var fired = false
        InstrumentBinding.testHookBeforeDrain = {
            guard !fired else { return }
            fired = true
            ae.runOnCommandQueueForTest { id = b.requestPanic() }
        }
        defer { InstrumentBinding.testHookBeforeDrain = nil }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)       // Block 1: Panic trifft ein
        XCTAssertTrue(fired)
        XCTAssertEqual(b.panicFallbacksForTest, 1, "Ring voll: Ersatzweg")
        ae.noteOn(channel: 0, note: 74, velocity: 100, strike: 2)
        ae.flushCommandsForTest()
        for _ in 0..<4 { _ = try ae.renderOfflineForTest(frames: 256, into: buffer) }
        let m = au.log.messages
        let cc = try XCTUnwrap(m.lastIndex(of: "cc120")), on = try XCTUnwrap(m.lastIndex(of: "on74"))
        XCTAssertLessThan(cc, on, "Panic vor dem frischen On: \(m)")
        XCTAssertFalse(m[on...].contains("off74"), "frisches On bleibt stehen: \(m)")
        XCTAssertTrue(b.isAcked(panic: id))
    }

    /// P1 (Codex 2ca1dce): Engine-Start gescheitert — Quellwechsel und
    /// Stummschaltung enden mit Fehlerergebnis, ohne Absturz.
    func test_engineStartFailed_switchReturnsNil_noCrash() throws {
        AudioEngine.failStartForTest = true
        defer { AudioEngine.failStartForTest = false }
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        for c in 0..<4 {
            var r: InsertChain.Result??
            ae.switchSource(channel: c, to: .synth) { r = .some($0) }
            let end = Date().addingTimeInterval(3)
            while r == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            XCTAssertTrue(r != nil, "CH\(c) meldet")
            XCTAssertNil(r!, "CH\(c): kein Stand ohne Graph")
            var muted = false
            ae.muteChannel(c) { muted = true }
            while !muted { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)          // kein Absturz
        ae.allNotesOff()
        ae.flushCommandsForTest()
    }

    /// P2 (Codex c8c1805): Producer hält im Ersatzweg an, während der Render
    /// den Ring abarbeitet; danach kommt der Schnitt — Panic wird am Schnitt
    /// ausgeführt und quittiert, ein frisches On danach bleibt stehen.
    func test_fullRingFallback_producerPausedBeforeCut_panicStillExecuted() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        for i in 0..<300 { ae.noteOff(channel: 0, note: UInt8(70 + i % 10), strike: 0) }   // Ring voll
        ae.flushCommandsForTest()
        var paused = false
        InstrumentBinding.testHookBeforeFallbackCut = {
            paused = true
            for _ in 0..<3 { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) }   // Ring abarbeiten
        }
        defer { InstrumentBinding.testHookBeforeFallbackCut = nil }
        var id: Int64 = 0
        ae.runOnCommandQueueForTest { id = b.requestPanic() }
        XCTAssertTrue(paused)
        XCTAssertEqual(b.panicFallbacksForTest, 1)
        for _ in 0..<3 { _ = try ae.renderOfflineForTest(frames: 256, into: buffer) }
        XCTAssertTrue(b.isAcked(panic: id), "Panic am Schnitt ausgeführt und quittiert")
        let before = au.log.messages.count
        ae.noteOn(channel: 0, note: 76, velocity: 100, strike: 2)
        spin(ae, 0.05)
        let tail = Array(au.log.messages[before...])
        XCTAssertTrue(au.log.messages.contains("cc120"))
        XCTAssertEqual(tail, ["on76"], "frisches On bleibt stehen: \(tail)")
    }

    /// P2 (Codex 345cd93): weicher Schnitt an W steht schon an (überzähliges
    /// Off bei vollem Ring); Producer hält nach der Wahl des Ersatzwegs vor
    /// der ID; der Render verarbeitet W. Danach: CC 120 und Quittung genau
    /// einmal, vor dem ersten neuen On.
    func test_fullRingFallback_softCutAtSamePositionConsumedFirst() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        // Ring füllen (ohne Render); das überzählige Off setzt den weichen Schnitt W.
        for i in 0..<(NoteEventQueue.capacity + 1) { ae.noteOff(channel: 0, note: UInt8(70 + i % 10), strike: 0) }
        ae.flushCommandsForTest()
        let logBefore = au.log.messages.count
        var paused = false
        InstrumentBinding.testHookOnFallbackChosen = {
            paused = true
            for _ in 0..<3 { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) }   // W verarbeiten
        }
        defer { InstrumentBinding.testHookOnFallbackChosen = nil }
        var id: Int64 = 0
        ae.runOnCommandQueueForTest { id = b.requestPanic() }
        XCTAssertTrue(paused)
        XCTAssertEqual(b.panicFallbacksForTest, 1)
        for _ in 0..<3 { _ = try ae.renderOfflineForTest(frames: 256, into: buffer) }
        XCTAssertTrue(b.isAcked(panic: id), "Panic am neuen Schnitt gleicher Position ausgeführt")
        ae.noteOn(channel: 0, note: 77, velocity: 100, strike: 2)
        spin(ae, 0.05)
        let tail = Array(au.log.messages[logBefore...])
        XCTAssertEqual(tail.filter { $0 == "cc120" }.count, 1, "CC 120 genau einmal: \(tail)")
        let cc = try XCTUnwrap(tail.firstIndex(of: "cc120")), on = try XCTUnwrap(tail.firstIndex(of: "on77"))
        XCTAssertLessThan(cc, on, "vor dem ersten neuen On: \(tail)")
        XCTAssertFalse(tail[on...].contains("off77"))
    }

    /// P2 (Codex cf6cfb2): zwei Vollring-Panics A und B an verschiedenen
    /// Positionen; B wird veröffentlicht, während der Render A's Schnitt
    /// verarbeitet, und hält vor seinem eigenen Schnitt. A: CC 120 vor on77,
    /// Quittung im selben Zyklus; danach B regulär.
    func test_twoFullRingPanics_secondDoesNotDisplaceFirst() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        ae.noteOn(channel: 0, note: 61, velocity: 100, strike: 1)
        spin(ae, 0.05)
        let fill = { for i in 0..<NoteEventQueue.capacity { b.noteOff(note: UInt8(80 + i % 10), strike: 0) } }
        var idA: Int64 = 0, idB: Int64 = 0
        ae.runOnCommandQueueForTest { fill(); idA = b.requestPanic() }   // A: Ersatzweg
        XCTAssertEqual(b.panicFallbacksForTest, 1)
        let bPublished = DispatchSemaphore(value: 0), releaseB = DispatchSemaphore(value: 0)
        var fired = false
        InstrumentBinding.testHookInRingCut = {
            guard !fired else { return }
            fired = true
            ae.runOnCommandQueueForTestAsync {
                b.noteOn(note: 77, velocity: 100, strike: 2)             // frisches On hinter A
                fill()                                                    // wieder voll
                InstrumentBinding.testHookBeforeFallbackCut = { bPublished.signal(); releaseB.wait() }
                idB = b.requestPanic()                                    // B: höhere Position, hält vor dem Schnitt
                InstrumentBinding.testHookBeforeFallbackCut = nil
            }
            XCTAssertEqual(bPublished.wait(timeout: .now() + 5), .success, "B veröffentlicht")
        }
        defer { InstrumentBinding.testHookInRingCut = nil; InstrumentBinding.testHookBeforeFallbackCut = nil }
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)       // Zyklus mit A's Schnitt
        XCTAssertTrue(fired)
        XCTAssertTrue(b.isAcked(panic: idA), "A im selben Zyklus quittiert")
        XCTAssertTrue(au.log.messages.contains("cc120"), "CC 120 für A: \(au.log.messages)")
        releaseB.signal()
        ae.flushCommandsForTest()
        XCTAssertEqual(b.panicFallbacksForTest, 2)
        for _ in 0..<4 { _ = try ae.renderOfflineForTest(frames: 256, into: buffer) }
        XCTAssertTrue(b.isAcked(panic: idB))
        let m = au.log.messages
        let firstCC = try XCTUnwrap(m.firstIndex(of: "cc120"))
        if let on = m.firstIndex(of: "on77") { XCTAssertLessThan(firstCC, on, "A's CC 120 vor on77: \(m)") }
    }

    /// P2 (Codex a85a7f3): acht weitere Vollring-Panics an höherer Position,
    /// während der Render A's Schnitt verarbeitet — A: CC 120 vor on77,
    /// Quittung im selben Zyklus.
    func test_eightFullRingPanicsDuringCut_doNotDisplaceFirst() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        ae.noteOn(channel: 0, note: 61, velocity: 100, strike: 1)
        spin(ae, 0.05)
        let fill = { for i in 0..<NoteEventQueue.capacity { b.noteOff(note: UInt8(80 + i % 10), strike: 0) } }
        var idA: Int64 = 0
        ae.runOnCommandQueueForTest { fill(); idA = b.requestPanic() }
        // Producer genau zwischen Übernahme des Ausschnitts und `.cut`.
        // Der Ring ist dort noch voll (nichts gelesen): die acht späteren
        // Panics nehmen den Ersatzweg an derselben Position; on77 passt erst
        // nach dem Ausschnitt hinein (danach wieder voll, Panics an höherer
        // Position) — beide Lagen in einem Lauf.
        var fired = false
        NoteEventQueue.testHookAfterBeginBatch = {
            guard !fired, Thread.isMainThread else { return }
            fired = true
            ae.runOnCommandQueueForTest {
                for _ in 0..<8 { _ = b.requestPanic() }
            }
        }
        var later = false
        InstrumentBinding.testHookInRingCut = {
            guard fired, !later else { return }
            later = true
            ae.runOnCommandQueueForTest {
                b.noteOn(note: 77, velocity: 100, strike: 2)
                fill()
                for _ in 0..<8 { _ = b.requestPanic() }                  // acht Ersatz-Panics an höherer Position
            }
        }
        defer { NoteEventQueue.testHookAfterBeginBatch = nil; InstrumentBinding.testHookInRingCut = nil }
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        XCTAssertTrue(fired)
        XCTAssertGreaterThanOrEqual(b.panicFallbacksForTest, 17)
        XCTAssertTrue(b.isAcked(panic: idA), "A im selben Zyklus quittiert")
        let first = au.log.messages
        XCTAssertTrue(first.contains("cc120"), "CC 120 für A: \(first)")
        XCTAssertFalse(first.contains("on77"), "on77 erst hinter A")
        for _ in 0..<4 { _ = try ae.renderOfflineForTest(frames: 256, into: buffer) }
        let m = au.log.messages
        let cc = try XCTUnwrap(m.firstIndex(of: "cc120"))
        if let on = m.firstIndex(of: "on77") { XCTAssertLessThan(cc, on) }
        // Die späteren Panics gelten an ihrem eigenen Schnitt (nicht schon an
        // A’s): dort ein zweites CC 120, und die letzte ID ist quittiert.
        XCTAssertEqual(m.filter { $0 == "cc120" }.count, 2, "A und die späteren je an ihrem Schnitt: \(m)")
    }

    /// P2 (Codex 96ce3dc): 255 gepufferte Ereignisse, Panic, zwei Offs vor
    /// dem Render — der zweite Off läuft über (weicher Schnitt). Panic geht
    /// nicht verloren: CC 120 und Quittung im selben Zyklus.
    func test_panicThenOffOverflow_panicSurvivesSoftCut() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        spin(ae, 0.05)
        var id: Int64 = 0
        ae.runOnCommandQueueForTest {
            for i in 0..<(NoteEventQueue.capacity - 1) { b.noteOff(note: UInt8(80 + i % 10), strike: 0) }
            id = b.requestPanic()
            b.noteOff(note: 90, strike: 0)
            b.noteOff(note: 91, strike: 0)
        }
        XCTAssertEqual(b.panicFallbacksForTest, 0, "Panic bei noch freiem Platz angefordert")
        let before = au.log.messages.count
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        XCTAssertTrue(b.isAcked(panic: id), "Quittung im selben Zyklus")
        XCTAssertEqual(Array(au.log.messages[before...]).filter { $0 == "cc120" }.count, 1,
                       "CC 120: \(au.log.messages[before...])")
    }

    /// Reihenfolge (Codex 96ce3dc): on77 vor der Übernahme des Ausschnitts
    /// eingereiht, hinter Panic A; acht spätere Panics zwischen Übernahme und
    /// `.cut`. CC 120 vor dem tatsächlich ausgegebenen on77; A im ersten
    /// Zyklus quittiert, die letzte ID erst am späteren Schnitt.
    func test_panicA_thenOn_laterPanicsDuringBatch_ordered() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let (b, au) = try instrumentOn0(ae)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        ae.noteOn(channel: 0, note: 61, velocity: 100, strike: 1)
        spin(ae, 0.05)
        var idA: Int64 = 0, idLast: Int64 = 0
        ae.runOnCommandQueueForTest {
            idA = b.requestPanic()
            b.noteOn(note: 77, velocity: 100, strike: 2)
        }
        var fired = false
        NoteEventQueue.testHookAfterBeginBatch = {
            guard !fired, Thread.isMainThread else { return }
            fired = true
            ae.runOnCommandQueueForTest { for _ in 0..<8 { idLast = b.requestPanic() } }
        }
        defer { NoteEventQueue.testHookAfterBeginBatch = nil }
        let before = au.log.messages.count
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        XCTAssertTrue(fired)
        XCTAssertTrue(b.isAcked(panic: idA), "A im ersten Zyklus quittiert")
        XCTAssertFalse(b.isAcked(panic: idLast), "letzte ID erst am späteren Schnitt")
        let first = Array(au.log.messages[before...])
        let cc = try XCTUnwrap(first.firstIndex(of: "cc120"), "CC 120 für A: \(first)")
        let on = try XCTUnwrap(first.firstIndex(of: "on77"), "on77 im ersten Zyklus: \(first)")
        XCTAssertLessThan(cc, on)
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        XCTAssertTrue(b.isAcked(panic: idLast), "letzte ID am späteren Schnitt quittiert")
        let all = Array(au.log.messages[before...])
        XCTAssertEqual(all.filter { $0 == "cc120" }.count, 2, "\(all)")
        XCTAssertLessThan(try XCTUnwrap(all.firstIndex(of: "on77")), try XCTUnwrap(all.lastIndex(of: "off77")),
                          "späterer Panic löst on77")
    }

    /// Prüflauf R8-3d (22.11.): Cardinal Synth legt beim Laden ein Fenster
    /// an — abseits von Main bricht AppKit ab. Instrument und Insert werden
    /// deshalb auf Main instanziiert (wie Planarium).
    func test_pluginsAreInstantiatedOnMain() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        _ = ImpulseInstrumentAU.registered
        _ = ThreadProbeEffectAU.registered
        ImpulseInstrumentAU.createdOnMain = nil
        ThreadProbeEffectAU.createdOnMain = nil
        var made: Result<InstrumentBinding, InstrumentLoadError>?
        ae.makeInstrument(ImpulseInstrumentAU.desc, state: nil) { made = $0 }
        let end = Date().addingTimeInterval(5)
        while made == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        XCTAssertNotNil(try? made?.get())
        XCTAssertEqual(ImpulseInstrumentAU.createdOnMain, true, "Instrument auf Main instanziiert")
        var racked: InsertChain.Result?
        ae.setInserts(channel: 0, [ThreadProbeEffectAU.desc]) { racked = $0 }
        while racked == nil, Date() < end.addingTimeInterval(5) { _ = try ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        XCTAssertEqual(ThreadProbeEffectAU.createdOnMain, true, "Insert auf Main instanziiert")
    }

    /// Codex 05dbfd4 P2: ein synchrones Instrument, das erst nach der Frist
    /// zurückkehrt, darf nicht gewinnen (Timer und Aufruf lagen auf Main).
    func test_slowSynchronousInstrument_afterDeadline_fails() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        _ = ImpulseInstrumentAU.registered
        ImpulseInstrumentAU.initDelay = 0.2
        defer { ImpulseInstrumentAU.initDelay = 0 }
        var made: Result<InstrumentBinding, InstrumentLoadError>?
        ae.makeInstrument(ImpulseInstrumentAU.desc, state: nil, deadline: 0.05) { made = $0 }
        let end = Date().addingTimeInterval(3)
        while made == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        guard case .failure(let e)? = made else { return XCTFail("nach der Frist darf kein Erfolg kommen: \(String(describing: made))") }
        XCTAssertEqual(e.reason, "Laden dauert zu lange")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))           // kein zweiter Abschluss
    }

    /// Codex 05dbfd4 P2: Inserts laden auf Main nacheinander. Abgelaufene
    /// Aufträge starten das Plugin nicht mehr; ein später Rückruf wird nicht
    /// mehr vorbereitet. 4 Slots × 0,3 s bei 0,5 s Frist: der erste geladene
    /// ist bei 0,3 s fertig, der zweite kehrt bei 0,6 s zu spät zurück, die
    /// übrigen starten nicht —
    /// zwei Plugins erzeugt, drei Slots abgelaufen (Spielraum für TSan).
    func test_expiredInsertLoads_doNotStartOrPrepare() throws {
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        _ = ThreadProbeEffectAU.registered
        ThreadProbeEffectAU.created = 0
        ThreadProbeEffectAU.initDelay = 0.3
        defer { ThreadProbeEffectAU.initDelay = 0 }
        ae.withInsertChainForTest(0) { $0.loadDeadline = 0.5 }
        var racked: InsertChain.Result?
        ae.setInserts(channel: 0, Array(repeating: ThreadProbeEffectAU.desc, count: 4)) { racked = $0 }
        let end = Date().addingTimeInterval(5)
        while racked == nil, Date() < end { _ = try ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))           // ausstehende Main-Aufträge abarbeiten
        XCTAssertEqual(ThreadProbeEffectAU.created, 2, "abgelaufene Aufträge starten das Plugin nicht")
        // Reihenfolge der Slots auf Main ist nicht festgelegt: genau einer kam
        // rechtzeitig, die drei anderen sind abgelaufen.
        let slots = try XCTUnwrap(racked?.slots)
        let expired = slots.filter { $0 == .unavailable(reason: "Zeitgrenze beim Laden") }.count
        XCTAssertEqual(expired, 3, "drei Slots abgelaufen: \(slots)")
    }

    // MARK: Lebensdauer-Vertrag (Codex, Architektur-Einschätzung 22.11.)

    private func spinMain(_ ae: AudioEngine?, _ seconds: Double) {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let ae { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
    }

    /// Instrument ohne Testreferenz: laden, verbinden, zurück zum Synth; ein
    /// eingefrorener Routen-Schnappschuss und ein verspäteter Editor-Abschluss
    /// halten die Bindung auf anderen Queues und lassen sie erst nach dem
    /// Abhängen los. Erwartet: genau ein Deinit, auf Main, kein Eintrag übrig.
    func test_instrumentReleasedOnMain_evenWhenLastHolderIsOffMain() throws {
        spinMain(nil, 0.3)                                                // Freigaben früherer Tests abarbeiten
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        spinMain(ae, 0.02)
        _ = ImpulseInstrumentAU.registered
        let sub = ImpulseInstrumentAU.desc.componentSubType
        let base = PluginRegistry.countForTest(subType: sub)
        let attachedBase = PluginRegistry.removedWhileAttachedForTest
        ImpulseInstrumentAU.deinitOnMain = []
        ImpulseInstrumentAU.midiBlockRetainsSelf = true                    // native Beigabe hält das Plugin
        defer { ImpulseInstrumentAU.midiBlockRetainsSelf = false }
        let lateRoute = DispatchQueue(label: "test.lateRoute"), lateEditor = DispatchQueue(label: "test.lateEditor")
        let releaseLate = DispatchSemaphore(value: 0)
        var phase = 0
        ae.makeInstrument(ImpulseInstrumentAU.desc, state: nil) { result in
            guard case .success(let b) = result else { return XCTFail("Laden") }
            // Späte Halter abseits von Main (Routing-Schnappschuss, Editor).
            let snap = Handoff(b), editor = Handoff(InsertChain.EditorTarget(instance: 1, component: ImpulseInstrumentAU.desc,
                                                                              owner: b.plugin, liveness: .init()))
            lateRoute.async { releaseLate.wait(); _ = snap }
            lateEditor.async { releaseLate.wait(); _ = editor }
            ae.switchSource(channel: 0, to: .instrument(b)) { _ in phase = 1 }
        }
        let end = Date().addingTimeInterval(5)
        while phase < 1, Date() < end { spinMain(ae, 0.01) }
        XCTAssertEqual(PluginRegistry.countForTest(subType: sub), base + 1)
        ae.switchSource(channel: 0, to: .synth) { _ in phase = 2 }
        while phase < 2, Date() < end { spinMain(ae, 0.01) }
        spinMain(ae, 0.2)                                                 // Abbau der alten Bindung
        XCTAssertTrue(ae.sourceForTest(channel: 0) is AVAudioSourceNode, "Route zurück auf dem Synth")
        XCTAssertEqual(ImpulseInstrumentAU.deinitOnMain, [], "Register hält die Instanz noch")
        releaseLate.signal(); releaseLate.signal()                        // späte Halter lassen los (abseits von Main)
        lateRoute.sync {}; lateEditor.sync {}
        spinMain(ae, 0.2)
        XCTAssertEqual(ImpulseInstrumentAU.deinitOnMain, [true], "genau ein Deinit, auf Main")
        XCTAssertEqual(PluginRegistry.countForTest(subType: sub), base, "kein Eintrag übrig")
        XCTAssertEqual(PluginRegistry.removedWhileAttachedForTest, attachedBase, "nichts im angehängten Zustand freigegeben")
    }

    /// Verworfenes (abgelaufenes) Instrument und nie übernommene Insert-
    /// Kandidaten enden ebenfalls auf Main, ohne Registereintrag.
    func test_discardedLoadsReleasedOnMain() throws {
        spinMain(nil, 0.3)                                                // Freigaben früherer Tests abarbeiten
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        spinMain(ae, 0.02)
        _ = ImpulseInstrumentAU.registered
        _ = ThreadProbeEffectAU.registered
        let instBase = PluginRegistry.countForTest(subType: ImpulseInstrumentAU.desc.componentSubType)
        let fxBase = PluginRegistry.countForTest(subType: ThreadProbeEffectAU.desc.componentSubType)
        ImpulseInstrumentAU.deinitOnMain = []
        ThreadProbeEffectAU.deinitOnMain = []
        // Instrument nach der Frist
        ImpulseInstrumentAU.initDelay = 0.15
        defer { ImpulseInstrumentAU.initDelay = 0; ThreadProbeEffectAU.initDelay = 0 }
        var made: Result<InstrumentBinding, InstrumentLoadError>?
        ae.makeInstrument(ImpulseInstrumentAU.desc, state: nil, deadline: 0.05) { made = $0 }
        let end = Date().addingTimeInterval(5)
        while made == nil, Date() < end { spinMain(ae, 0.01) }
        made = nil
        // Inserts: 4 × 0,3 s bei 0,5 s Frist — zwei erzeugt, einer verbunden
        // (wird danach wieder entfernt), einer nie übernommen.
        ImpulseInstrumentAU.initDelay = 0
        ThreadProbeEffectAU.initDelay = 0.3
        ae.withInsertChainForTest(0) { $0.loadDeadline = 0.5 }
        var racked: InsertChain.Result?
        ae.setInserts(channel: 0, Array(repeating: ThreadProbeEffectAU.desc, count: 4)) { racked = $0 }
        while racked == nil, Date() < end { spinMain(ae, 0.01) }
        spinMain(ae, 0.8)
        ThreadProbeEffectAU.initDelay = 0
        racked = nil
        spinMain(ae, 0.3)
        // Beide erzeugten Effekte (rechtzeitig, aber wegen blockiertem Main
        // ohne Rampen-Quittung nicht übernommen, bzw. zu spät) sind frei.
        XCTAssertEqual(ThreadProbeEffectAU.deinitOnMain, [true, true], "verworfene Kandidaten auf Main: \(ThreadProbeEffectAU.deinitOnMain)")
        XCTAssertEqual(ImpulseInstrumentAU.deinitOnMain, [true], "verworfenes Instrument auf Main")

        // Verbundener Effekt, dessen Bedienfeld-Ziel abseits von Main noch
        // gehalten wird, wenn die Kette ihn entfernt.
        ThreadProbeEffectAU.deinitOnMain = []
        ae.withInsertChainForTest(0) { $0.loadDeadline = 5 }
        var one: InsertChain.Result?
        ae.setInserts(channel: 0, [ThreadProbeEffectAU.desc]) { one = $0 }
        while one == nil, Date() < end.addingTimeInterval(5) { spinMain(ae, 0.01) }
        let late = DispatchQueue(label: "test.lateInsertEditor"), releaseLate = DispatchSemaphore(value: 0)
        do {                                                              // keine Testreferenz außerhalb dieses Blocks
            let editors = Handoff((one?.editors ?? []).compactMap { $0 })
            XCTAssertEqual(editors.value.count, 1, "ein Effekt verbunden: \(String(describing: one?.slots))")
            late.async { releaseLate.wait(); _ = editors }
        }
        one = nil
        var cleared: InsertChain.Result?
        ae.setInserts(channel: 0, [nil, nil, nil, nil]) { cleared = $0 }
        while cleared == nil, Date() < end.addingTimeInterval(10) { spinMain(ae, 0.01) }
        cleared = nil
        spinMain(ae, 0.3)
        XCTAssertEqual(ThreadProbeEffectAU.deinitOnMain, [], "Register hält den entfernten Effekt noch")
        releaseLate.signal(); late.sync {}
        spinMain(ae, 0.3)
        XCTAssertEqual(ThreadProbeEffectAU.deinitOnMain, [true], "entfernter Effekt auf Main: \(ThreadProbeEffectAU.deinitOnMain)")
        XCTAssertEqual(PluginRegistry.countForTest(subType: ImpulseInstrumentAU.desc.componentSubType), instBase, "kein Instrument-Eintrag übrig")
        XCTAssertEqual(PluginRegistry.countForTest(subType: ThreadProbeEffectAU.desc.componentSubType), fxBase, "kein Effekt-Eintrag übrig")
    }

    /// Codex 0804646 P2: vorbereitete Racks geben ihren Besitz beim Verwerfen
    /// bzw. Übernehmen ab — auch wenn die Hülle weiterlebt.
    func test_preparedRacks_releaseOnDiscardAndTake_whileShellLives() throws {
        spinMain(nil, 0.3)
        let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!)
        spinMain(ae, 0.02)
        _ = ThreadProbeEffectAU.registered
        let sub = ThreadProbeEffectAU.desc.componentSubType
        let base = PluginRegistry.countForTest(subType: sub)
        func prepare() -> AudioEngine.PreparedRacks? {
            var r: AudioEngine.PreparedRacks?
            ae.prepareRacks([[InsertChain.InsertSpec(desc: ThreadProbeEffectAU.desc, fresh: true)], [], [], []]) { r = $0 }
            let end = Date().addingTimeInterval(5)
            while r == nil, Date() < end { spinMain(ae, 0.01) }
            return r
        }
        // Verwerfen
        ThreadProbeEffectAU.deinitOnMain = []
        let a = try XCTUnwrap(prepare())
        XCTAssertEqual(PluginRegistry.countForTest(subType: sub), base + 1)
        a.discard()
        spinMain(ae, 0.1)
        XCTAssertEqual(a.heldSlotCountForTest, 0)
        XCTAssertEqual(PluginRegistry.countForTest(subType: sub), base, "nach discard kein Eintrag, Hülle lebt")
        XCTAssertEqual(ThreadProbeEffectAU.deinitOnMain, [true])
        // Übernehmen, danach Kette leeren — Hülle lebt weiter
        ThreadProbeEffectAU.deinitOnMain = []
        let b = try XCTUnwrap(prepare())
        var committed: [InsertChain.Result?]?
        ae.commitRacks(b) { committed = $0 }
        let end = Date().addingTimeInterval(5)
        while committed == nil, Date() < end { spinMain(ae, 0.01) }
        XCTAssertEqual(b.heldSlotCountForTest, 0, "take leert die Hülle")
        committed = nil
        var cleared: InsertChain.Result?
        ae.setInserts(channel: 0, [nil, nil, nil, nil]) { cleared = $0 }
        while cleared == nil, Date() < end.addingTimeInterval(5) { spinMain(ae, 0.01) }
        cleared = nil
        spinMain(ae, 0.2)
        XCTAssertEqual(PluginRegistry.countForTest(subType: sub), base, "nach Übernahme und Leeren kein Eintrag, Hülle lebt")
        XCTAssertEqual(ThreadProbeEffectAU.deinitOnMain, [true])
        withExtendedLifetime((a, b)) {}
    }

    /// Grenze Host-Ende (Codex 0804646): fällt der letzte Handle bei noch
    /// angehängtem Knoten, wird das gezählt und keine Ressource unter der
    /// Engine freigegeben.
    func test_registryRemoval_whileAttached_doesNotDeallocate() throws {
        let engine = AVAudioEngine()
        let eq = AVAudioUnitEQ()
        var handle: PluginHandle? = PluginHandle(eq)
        engine.attach(eq)
        try eq.auAudioUnit.allocateRenderResources()
        let before = PluginRegistry.removedWhileAttachedForTest
        handle = nil
        XCTAssertNil(handle)
        XCTAssertEqual(PluginRegistry.removedWhileAttachedForTest, before + 1)
        XCTAssertTrue(eq.auAudioUnit.renderResourcesAllocated, "keine Freigabe unter der Engine")
        engine.detach(eq)
    }

    /// Codex 69a2950: letzter Handle bei angehängtem Knoten (Host-Abbau) —
    /// das spätere Abhängen auf einer Hintergrund-Queue ist nicht die letzte
    /// Referenz; der Knoten endet auf Main, genau einmal.
    func test_lastHandleWhileAttached_detachOffMain_releasesOnMain() throws {
        _ = ThreadProbeEffectAU.registered
        ThreadProbeEffectAU.deinitOnMain = []
        let engine = AVAudioEngine()
        let bg = DispatchQueue(label: "test.hostTeardown")
        try autoreleasepool {                                             // keine autoreleasten Testreferenzen
            var unit: AVAudioUnit?
            let made = expectation(description: "instanz")
            AVAudioUnit.instantiate(with: ThreadProbeEffectAU.desc, options: []) { u, _ in unit = u; made.fulfill() }
            wait(for: [made], timeout: 5)
            let node = try XCTUnwrap(unit)
            engine.attach(node)
            _ = PluginHandle(node)                                      // letzter Handle fällt sofort, Knoten hängt
            unit = nil
        }
        spinMain(nil, 0.1)
        XCTAssertEqual(ThreadProbeEffectAU.deinitOnMain, [], "geparkt, solange angehängt")
        XCTAssertGreaterThanOrEqual(PluginRegistry.parkedCountForTest, 1)
        // Abhängen wirklich auf der Hintergrund-Queue (`async`, nicht `sync`).
        bg.async { autoreleasepool { for n in engine.attachedNodes where n is AVAudioUnit { engine.detach(n) } } }
        bg.sync {}
        spinMain(nil, 0.3)
        XCTAssertEqual(ThreadProbeEffectAU.deinitOnMain, [true], "nach dem Abhängen genau einmal auf Main")
        XCTAssertEqual(PluginRegistry.parkedCountForTest, 0)
    }
}
