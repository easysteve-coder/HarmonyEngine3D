import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – AudioClockTests (R8-2b)
//
// Seqlock-Schnappschuss, Epochenregeln, Gültigkeit und der Nachweis am
// Produktgraph, dass alle vier Synths dieselbe Sampelzeit sehen.

final class AudioClockSeqlockTests: XCTestCase {

    /// Unterscheidbare Paare: Hostzeit = Sampelzeit + 7.
    private func publish(_ c: AudioClockPublisher, k: Int64) {
        c.publish(sampleTime: k * 512, hostTime: UInt64(k * 512 + 7), frameCount: 512)
    }

    private final class Between {
        let clock: AudioClockPublisher
        var calls = 0
        init(_ c: AudioClockPublisher) { clock = c }
    }

    /// Ein Schreiber zwischen den Feldlesungen: der Leser darf das halb alte,
    /// halb neue Paar nicht liefern, sondern wiederholt und liefert das neue.
    func test_writerBetweenFieldReads_yieldsConsistentNewSnapshot() throws {
        let clock = AudioClockPublisher(sampleRate: 48_000)
        publish(clock, k: 1)
        let ctx = Between(clock)
        let snap = withExtendedLifetime(ctx) { () -> AudioClockSnapshot? in
            clock.read(hook: { raw in
                let b = Unmanaged<Between>.fromOpaque(raw!).takeUnretainedValue()
                b.calls += 1
                if b.calls == 1 { b.clock.publish(sampleTime: 2 * 512, hostTime: UInt64(2 * 512 + 7), frameCount: 512) }
            }, context: Unmanaged.passUnretained(ctx).toOpaque())
        }
        let s = try XCTUnwrap(snap)
        XCTAssertEqual(ctx.calls, 2, "erster Versuch verworfen, zweiter gelingt")
        XCTAssertEqual(s.sampleTime, 1024)
        XCTAssertEqual(s.hostTime, 1031, "Paar aus derselben Veröffentlichung")
    }

    /// Echte Nebenläufigkeit (TSan): jeder Schnappschuss ist ein Paar.
    func test_concurrentWriter_neverYieldsTornPairs() {
        let clock = AudioClockPublisher(sampleRate: 48_000)
        let n: Int64 = 200_000
        let done = expectation(description: "Schreiber")
        Thread.detachNewThread {
            for k in 1...n { clock.c_publish(k: k) }
            done.fulfill()
        }
        var reads = 0, lastSample: Int64 = -1
        let deadline = Date().addingTimeInterval(5)
        while reads < 300_000 && Date() < deadline {
            guard let s = clock.snapshot() else { continue }
            reads += 1
            XCTAssertEqual(s.hostTime, UInt64(s.sampleTime + 7))
            XCTAssertEqual(s.frameCount, 512)
            XCTAssertEqual(s.epoch, 1, "fortlaufende Uhr bleibt in einer Epoche")
            XCTAssertGreaterThanOrEqual(s.sampleTime, lastSample, "monoton")
            lastSample = s.sampleTime
            if s.sampleTime == n * 512 { break }
        }
        wait(for: [done], timeout: 10)
        XCTAssertGreaterThan(reads, 0)
    }

    func test_neverPublished_isNil() {
        XCTAssertNil(AudioClockPublisher(sampleRate: 48_000).snapshot())
    }
}

private extension AudioClockPublisher {
    func c_publish(k: Int64) { publish(sampleTime: k * 512, hostTime: UInt64(k * 512 + 7), frameCount: 512) }
}

final class AudioClockEpochTests: XCTestCase {

    func test_epochRules() throws {
        let c = AudioClockPublisher(sampleRate: 48_000)
        c.publish(sampleTime: 0, hostTime: 100, frameCount: 256)       // Start
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).epoch, 1)
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).sampleTime, 0, "Sampelzeit 0 ist gültig")
        c.publish(sampleTime: 256, hostTime: 200, frameCount: 512)     // fortlaufend
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).epoch, 1)
        c.publish(sampleTime: 768, hostTime: 300, frameCount: 512)
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).epoch, 1)

        c.publish(sampleTime: 5_000, hostTime: 400, frameCount: 512)   // Sprung
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).epoch, 2)

        c.publish(sampleTime: nil, hostTime: 500, frameCount: 512)     // ungültig
        XCTAssertNil(c.snapshot(), "ohne gültige Sampelzeit kein Anker")
        c.publish(sampleTime: 5_512, hostTime: 600, frameCount: 512)   // passt zwar, aber nach Lücke
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).epoch, 3)

        c.requestNewEpoch()                                           // Engine-Neustart
        c.publish(sampleTime: 6_024, hostTime: 700, frameCount: 512)
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).epoch, 4)
        c.publish(sampleTime: 6_536, hostTime: 800, frameCount: 512)
        XCTAssertEqual(try XCTUnwrap(c.snapshot()).epoch, 4, "Anforderung wirkt einmal")
    }

    func test_current_requiresHostTime_andExpires() throws {
        let c = AudioClockPublisher(sampleRate: 48_000)
        c.publish(sampleTime: 0, hostTime: nil, frameCount: 512)
        XCTAssertNotNil(c.snapshot(), "Offline: Sampleuhr ohne Hostbrücke")
        XCTAssertNil(c.snapshot()?.hostSampleClock)
        XCTAssertNil(c.current())

        let now = HostTime.now()
        c.publish(sampleTime: 512, hostTime: now, frameCount: 512)
        XCTAssertNotNil(c.current(nowHostTime: now + HostTime.ticks(fromSeconds: 0.1)))
        XCTAssertNil(c.current(nowHostTime: now + HostTime.ticks(fromSeconds: 0.3)),
                     "stehende Engine: alter Anker verfällt")
    }

    func test_bridgeAndAudibleTime_areSeparate() throws {
        let c = AudioClockPublisher(sampleRate: 48_000)
        c.setOutputLatency(seconds: 0.010)
        let h = HostTime.ticks(fromSeconds: 1_000)
        c.publish(sampleTime: 96_000, hostTime: h, frameCount: 512)
        let s = try XCTUnwrap(c.snapshot())
        let bridge = try XCTUnwrap(s.hostSampleClock)
        XCTAssertEqual(bridge.hostSeconds(atSample: 144_000), 1_001, accuracy: 1e-6, "Render-Sample")
        XCTAssertEqual(try XCTUnwrap(s.audibleHostSeconds(atSample: 144_000)), 1_001.010, accuracy: 1e-6, "hörbar")
        XCTAssertEqual(s.nextBlockStart, 96_512)
    }
}

// MARK: – Produktgraph

final class AudioClockGraphTests: XCTestCase {

    func test_productGraph_allFourSynthsShareOneSampleDomain_andClockMatches() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let ae = AudioEngine(offlineRenderingFormat: format)
        let clock = try XCTUnwrap(ae.audioClock)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        ae.noteOn(channel: 0, note: 60, velocity: 100)
        ae.noteOn(channel: 2, note: 72, velocity: 100)

        var previous: Int64?
        for (i, frames) in [512, 512, 256, 1024, 512, 4096, 128, 512].enumerated() {
            XCTAssertEqual(try ae.renderOfflineForTest(frames: AVAudioFrameCount(frames), into: buffer), .success)
            let probes = ae.renderProbesForTest.map(\.value)
            let snap = try XCTUnwrap(clock.snapshot(), "Block \(i)")
            XCTAssertEqual(probes, Array(repeating: snap.sampleTime, count: 4), "Block \(i): eine Domäne")
            XCTAssertEqual(snap.epoch, 1, "Block \(i)")
            if let previous { XCTAssertGreaterThan(snap.sampleTime, previous) }
            previous = snap.sampleTime
        }
        ae.allNotesOff()
    }

    /// Epochen-Anforderung erreicht alle vier Renderpfade (Codex-Review 1).
    func test_productGraph_newEpochReachesAllFourSynths() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let ae = AudioEngine(offlineRenderingFormat: format)
        let clock = try XCTUnwrap(ae.audioClock)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        for ch in 0..<4 { ae.scheduleForTest(channel: ch, on: true, note: 60, due: 4_000, epoch: 1, strike: 1) }
        ae.flushCommandsForTest()
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(ae.epochProbesForTest.map(\.value), [1, 1, 1, 1])
        clock.requestNewEpoch()
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(ae.epochProbesForTest.map(\.value), [2, 2, 2, 2], "alle zählen gleich")
        XCTAssertEqual(clock.snapshot()?.epoch, 2)
        for ch in 0..<4 {
            XCTAssertEqual(ae.scheduleForTest(channel: ch)?.staleStarts, 1, "CH\(ch) verwirft den alten Termin")
        }
    }

    /// Gerätewechsel: Engine startet neu, Anker sofort ungültig, neue Epoche.
    func test_configurationChange_restartsEngine_andStartsNewEpoch() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let ae = AudioEngine(offlineRenderingFormat: format)
        let clock = try XCTUnwrap(ae.audioClock)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(clock.snapshot()?.epoch, 1)
        ae.simulateConfigurationChangeForTest()
        let restarted = expectation(description: "Neustart")
        DispatchQueue.main.async { restarted.fulfill() }
        wait(for: [restarted], timeout: 2)
        XCTAssertTrue(ae.isEngineRunningForTest)
        XCTAssertNil(clock.snapshot(), "alter Anker ab der Meldung ungültig")
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        XCTAssertEqual(clock.snapshot()?.epoch, 2)
        XCTAssertEqual(ae.epochProbesForTest.map(\.value), [2, 2, 2, 2])
    }

    /// Der ganze Kanalzug läuft mit der Rate der Ausgabe — keine eigene
    /// Wandlung je Synth (sonst eigene Sampelzeit je Knoten).
    func test_productGraph_runsAtOneSampleRate() {
        for rate in [48_000.0, 44_100, 96_000] {
            let ae = AudioEngine(offlineRenderingFormat: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!)
            XCTAssertEqual(ae.graphSampleRatesForTest, [rate])
            XCTAssertEqual(ae.audioClock?.sampleRate, rate)
        }
    }
}

// MARK: – Live-Probe an der Hardware (nur mit HE3D_LIVE_AUDIO=1)

final class AudioClockLiveProbe: XCTestCase {

    func test_liveClock_hostBridgeTracksRealTime() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HE3D_LIVE_AUDIO"] == "1")
        let ae = AudioEngine()
        let clock = try XCTUnwrap(ae.audioClock)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(ae.graphSampleRatesForTest.count, 1, "nach dem Start an der Hardware: eine Rate \(ae.graphSampleRatesForTest)")
        let a = try XCTUnwrap(clock.current(), "Hostzeit an der Hardware gültig")
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        let b = try XCTUnwrap(clock.current())
        XCTAssertEqual(a.epoch, b.epoch)
        let dSamples = Double(b.sampleTime - a.sampleTime)
        let dHost = HostTime.seconds(fromTicks: b.hostTime! - a.hostTime!)
        // Vorzeichenbehaftet: die Hostzeit eines Blocks kann vor „jetzt“ liegen.
        let now = HostTime.now()
        let age = now >= b.hostTime! ? HostTime.seconds(fromTicks: now - b.hostTime!)
                                     : -HostTime.seconds(fromTicks: b.hostTime! - now)
        let probes = ae.renderProbesForTest.map(\.value)
        print(String(format: "[LiveClock] Epochen %lld→%lld rate=%.1f gemessen=%.2f Hz  Block=%d  Alter=%.2f ms  Latenz=%.2f ms  Sonden=%@",
                     a.epoch, b.epoch, a.sampleRate, dSamples / dHost, b.frameCount, age * 1000, b.outputLatencySeconds * 1000,
                     probes.description))
        XCTAssertEqual(dSamples / dHost, a.sampleRate, accuracy: a.sampleRate * 0.002)

        // Eine Domäne: Abweichung zum Zeitgeber nur um ganze Blöcke (Lesen
        // mitten im Zyklus), nie um Bruchteile (eigener Wandler je Knoten).
        // Grenze: die vier Werte sind nicht demselben Zyklus zugeordnet —
        // die Probe schließt Bruchteil-Versätze aus, keinen Versatz um genau
        // einen Block (den deckt der Offline-Graph-Test).
        var offsets = Set<Int64>()
        for _ in 0..<200 {
            let p = ae.renderProbesForTest.map(\.value)
            if let t = p[0] { for v in p.dropFirst() { if let v { offsets.insert(v - t) } } }
            Thread.sleep(forTimeInterval: 0.003)
        }
        print("[LiveClock] Versätze zu CH0:", offsets.sorted())
        // 0 = gleicher Blockanfang; ≈ −Blockgröße = CH0 ist schon im nächsten Zyklus.
        for o in offsets {
            XCTAssertTrue(o == 0 || abs(o + Int64(b.frameCount)) <= 2, "Versatz \(o): eigene Zeitbasis")
        }
    }
}
