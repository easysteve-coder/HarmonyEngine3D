import XCTest
import AVFoundation
import AudioToolbox
@testable import HarmonyEngine3D

// MARK: – Probe R8-3d-0: Zeitbasis eines Instrument-AU im Produktgraphen
//
// Keine Produktänderung. Misst (a) Renderzeitstempel von Instrument (Pre-
// Render-Beobachter), Kanalrampe CH0 und veröffentlichter Uhr je Zyklus —
// wechselnde Blöcke und Neustart; (b) ob `scheduleMIDIEventBlock` mit
// `AUEventSampleTimeImmediate + offset` aus dem Pre-Render den Offset
// einhält (DLS-Einsatz − Ziel konstant über verschiedene Offsets), auch
// für Offsets ≥ 4096 in einer eigenen Engine mit 8192er-Blöcken.
// Bericht nach HE3D_PROBE_DIR (sonst nur Konsole).

final class InstrumentTimingProbe: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private static let dls = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
                                                       componentSubType: kAudioUnitSubType_DLSSynth,
                                                       componentManufacturer: kAudioUnitManufacturer_Apple,
                                                       componentFlags: 0, componentFlagsMask: 0)
    private var report: [String] = []
    private func log(_ s: String) { report.append(s); print("[Probe3d0] \(s)") }

    override func tearDown() {
        if let dir = ProcessInfo.processInfo.environment["HE3D_PROBE_DIR"] {
            try? (report.joined(separator: "\n") + "\n").write(
                to: URL(fileURLWithPath: dir).appendingPathComponent("probe-3d0-\(name.components(separatedBy: " ").last!.dropLast()).txt"),
                atomically: true, encoding: .utf8)
        }
    }

    /// Feste Aufzeichnung (vorab allokiert; offline rendert der Testthread).
    final class Stamps: @unchecked Sendable {
        let cap = 4096
        let sample: UnsafeMutablePointer<Int64>
        let frames: UnsafeMutablePointer<Int32>
        let flags: UnsafeMutablePointer<UInt32>
        var count = 0
        init() {
            sample = .allocate(capacity: cap); frames = .allocate(capacity: cap); flags = .allocate(capacity: cap)
        }
        deinit { sample.deallocate(); frames.deallocate(); flags.deallocate() }
        func add(_ ts: AudioTimeStamp, _ n: AUAudioFrameCount) {
            guard count < cap else { return }
            sample[count] = ts.mFlags.contains(.sampleTimeValid) ? Int64(ts.mSampleTime) : Int64.min
            frames[count] = Int32(n); flags[count] = ts.mFlags.rawValue; count += 1
        }
        var last: (Int64, Int32)? { count == 0 ? nil : (sample[count - 1], frames[count - 1]) }
    }

    /// Eine Note im nächsten Pre-Render an `offset`.
    final class Pending: @unchecked Sendable {
        var offset: Int64 = -1
        var bytes: (UInt8, UInt8, UInt8) = (0x90, 60, 110)
        var sentAt: Int64 = .min                     // Blockanfang des sendenden Zyklus
    }

    private func instantiate(_ desc: AudioComponentDescription) throws -> AVAudioUnit {
        var unit: AVAudioUnit?
        let done = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: desc, options: []) { u, _ in unit = u; done.fulfill() }
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(unit)
    }

    /// Pre-Render-Beobachter: Zeitstempel aufzeichnen, ggf. Note senden.
    private func observe(_ au: AUAudioUnit, _ stamps: Stamps, _ pending: Pending?) -> Int {
        let midi = au.scheduleMIDIEventBlock
        return au.token(byAddingRenderObserver: { flags, ts, n, bus in
            guard flags.contains(.unitRenderAction_PreRender), bus == 0 else { return }
            stamps.add(ts.pointee, n)
            if let p = pending, p.offset >= 0, let midi {
                var b = [p.bytes.0, p.bytes.1, p.bytes.2]   // Probe: Allokation hier bewusst egal
                b.withUnsafeMutableBufferPointer { midi(AUEventSampleTimeImmediate + p.offset, 0, 3, $0.baseAddress!) }
                p.sentAt = Int64(ts.pointee.mSampleTime)
                p.offset = -1
            }
        })
    }

    // MARK: (a) Zeitdomänen im Produktgraphen

    func test_a_timeDomains_productGraph() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let inst = try instantiate(Self.dls)
        ae.attachToMixerForTest(inst)
        let instStamps = Stamps(), fadeStamps = Stamps()
        _ = observe(inst.auAudioUnit, instStamps, nil)
        let fade = try XCTUnwrap(ae.fadeForTest(channel: 0))
        _ = observe(fade, fadeStamps, nil)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var mismatches = 0, cycles = 0
        func cycle(_ n: AVAudioFrameCount, tag: String) throws {
            let i0 = instStamps.count, f0 = fadeStamps.count
            XCTAssertEqual(try ae.renderOfflineForTest(frames: n, into: buffer), .success)
            let clock = ae.audioClock?.snapshot()
            let inst = instStamps.count > i0 ? instStamps.last : nil
            let fd = fadeStamps.count > f0 ? fadeStamps.last : nil
            cycles += 1
            let same = inst?.0 == fd?.0 && inst?.0 == clock?.sampleTime
            if !same { mismatches += 1 }
            if !same || cycles <= 3 || tag != "fest" {
                log("\(tag) n=\(n): inst=\(inst.map { "\($0.0)/\($0.1)" } ?? "–") (\(instStamps.count - i0)×) fade=\(fd.map { "\($0.0)/\($0.1)" } ?? "–") (\(fadeStamps.count - f0)×) uhr=\(clock.map { "\($0.sampleTime)/\($0.frameCount) e\($0.epoch)" } ?? "–")")
            }
        }
        for _ in 0..<20 { try cycle(512, tag: "fest") }
        for n: AVAudioFrameCount in [256, 1024, 100, 4096, 333, 512] { try cycle(n, tag: "wechselnd") }
        ae.simulateConfigurationChangeForTest()
        let end = Date().addingTimeInterval(3)
        while !ae.isEngineRunningForTest, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        for _ in 0..<4 { try cycle(512, tag: "nach Neustart") }
        log("Zyklen \(cycles), Abweichungen \(mismatches); Instrument-Aufrufe \(instStamps.count), Rampe \(fadeStamps.count)")
        XCTAssertEqual(mismatches, 0, "Instrument, Rampe und Uhr in derselben Sampeldomäne")
        log("Flags Instrument (erster): 0x\(String(instStamps.flags[0], radix: 16))")
    }

    /// (a2) Codex 075da8f: derselbe Nachweis über den Produktweg — Instrument
    /// als Kanalquelle (`makeInstrument` + `switchSource`) → echter Insert
    /// (AUDelay) → Rampe → Gain; Uhrknoten am Mixer-Bus 0 vor den Kanälen.
    /// Je Zyklus: genau ein Aufruf von Instrument und Rampe, Blockgröße =
    /// Zyklus, Sampelzeit gültig und gleich der Uhr, Folgezeit lückenlos
    /// (außer über den Neustart).
    func test_a2_timeDomains_throughSourceAndInsert() throws {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 512, into: buffer)
        var made: Result<InstrumentBinding, InstrumentLoadError>?
        ae.makeInstrument(Self.dls, state: nil) { made = $0 }
        while made == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        let binding = try XCTUnwrap(try? made?.get())
        var switched = false
        ae.switchSource(channel: 0, to: .instrument(binding)) { _ in switched = true }
        while !switched { _ = try ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        let delay = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_Delay,
                                              componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var racked: InsertChain.Result?
        ae.setInserts(channel: 0, [delay]) { racked = $0 }
        while racked == nil { _ = try ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        guard case .active = racked?.slots?[0] else { return XCTFail("Insert nicht verbunden: \(String(describing: racked?.slots))") }
        XCTAssertTrue(ae.sourceForTest(channel: 0) === binding.unit)

        let instStamps = Stamps(), fadeStamps = Stamps()
        _ = observe(binding.unit.auAudioUnit, instStamps, nil)
        _ = observe(try XCTUnwrap(ae.fadeForTest(channel: 0)), fadeStamps, nil)
        var failures: [String] = []
        var expectedNext: Int64?
        func cycle(_ n: AVAudioFrameCount, tag: String) throws {
            let i0 = instStamps.count, f0 = fadeStamps.count
            XCTAssertEqual(try ae.renderOfflineForTest(frames: n, into: buffer), .success)
            let clock = ae.audioClock?.snapshot()
            let ic = instStamps.count - i0, fc = fadeStamps.count - f0
            var problems: [String] = []
            if ic != 1 { problems.append("Instrument \(ic)×") }
            if fc != 1 { problems.append("Rampe \(fc)×") }
            if let inst = instStamps.last, ic >= 1 {
                if inst.0 == Int64.min { problems.append("Sampelzeit ungültig") }
                if inst.1 != Int32(n) { problems.append("Blockgröße \(inst.1) statt \(n)") }
                if inst.0 != clock?.sampleTime { problems.append("≠ Uhr (\(inst.0) vs \(clock.map { "\($0.sampleTime)" } ?? "–"))") }
                if let fd = fadeStamps.last, fc >= 1, fd.0 != inst.0 { problems.append("≠ Rampe (\(fd.0))") }
                if let e = expectedNext, tag != "erster nach Neustart", inst.0 != e { problems.append("Lücke: \(inst.0) statt \(e)") }
                expectedNext = inst.0 + Int64(n)
            }
            if !problems.isEmpty { failures.append("\(tag) n=\(n): " + problems.joined(separator: ", ")) }
            log("\(tag) n=\(n): inst=\(instStamps.last.map { "\($0.0)/\($0.1)" } ?? "–") (\(ic)×) Rampe (\(fc)×) uhr=\(clock.map { "\($0.sampleTime) e\($0.epoch)" } ?? "–")")
        }
        for _ in 0..<10 { try cycle(512, tag: "fest") }
        for n: AVAudioFrameCount in [256, 1024, 100, 4096, 333, 512, 1] { try cycle(n, tag: "wechselnd") }
        ae.simulateConfigurationChangeForTest()
        let end = Date().addingTimeInterval(3)
        while !ae.isEngineRunningForTest, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try cycle(512, tag: "erster nach Neustart")
        for _ in 0..<3 { try cycle(512, tag: "nach Neustart") }
        log("Befunde: \(failures.isEmpty ? "keine" : failures.joined(separator: " | "))")
        XCTAssertEqual(failures, [], "eine Domäne, ein Aufruf je Zyklus, lückenlos")
    }

    // MARK: (b) Offset-Treue

    /// Erster hörbarer Sample-Index im Gesamtstrom (−1: keiner).
    private func onset(render: (AVAudioPCMBuffer) throws -> Bool, frames: AVAudioFrameCount,
                       cycles: Int, buffer: AVAudioPCMBuffer, from start: Int64) rethrows -> Int64 {
        var pos = start
        for _ in 0..<cycles {
            guard try render(buffer) else { return -1 }
            let p = buffer.floatChannelData![0]
            for i in 0..<Int(buffer.frameLength) where abs(p[i]) > 1e-5 { return pos + Int64(i) }
            pos += Int64(buffer.frameLength)
        }
        return -1
    }

    func test_b_offsetFidelity_productGraph() throws {
        var deltas: [Int64] = []
        for offset: Int64 in [0, 1, 100, 255, 511] {
            let ae = AudioEngine(offlineRenderingFormat: format)
            let inst = try instantiate(Self.dls)
            ae.attachToMixerForTest(inst)
            let stamps = Stamps(), pending = Pending()
            _ = observe(inst.auAudioUnit, stamps, pending)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            for _ in 0..<8 { _ = try ae.renderOfflineForTest(frames: 512, into: buffer) }   // einschwingen
            pending.offset = offset
            let blockStart = Int64(stamps.last!.0) + 512
            let hit = try onset(render: { try ae.renderOfflineForTest(frames: 512, into: $0) == .success },
                                frames: 512, cycles: 40, buffer: buffer, from: blockStart)
            let target = pending.sentAt == .min ? -1 : pending.sentAt + offset
            log("Produktgraph Block 512, Offset \(offset): gesendet im Block \(pending.sentAt), Ziel \(target), Einsatz \(hit), Δ \(hit - target)")
            deltas.append(hit - target)
        }
        log("Δ je Offset: \(deltas) — konstant = Offset eingehalten")
    }

    /// Eigene Engine, 8192er-Blöcke: Offsets ≥ 4096 (Apple dokumentiert < 4096).
    func test_c_largeBlockOffsets_rawEngine() throws {
        var deltas: [String] = []
        for offset: Int64 in [0, 2000, 4095, 4096, 6000, 8000] {
            let engine = AVAudioEngine()
            let inst = try instantiate(Self.dls)
            engine.attach(inst)
            engine.connect(inst, to: engine.mainMixerNode, format: format)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 8192)
            try engine.start()
            let stamps = Stamps(), pending = Pending()
            _ = observe(inst.auAudioUnit, stamps, pending)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)!
            for _ in 0..<4 { _ = try engine.renderOffline(8192, to: buffer) }
            pending.offset = offset
            let blockStart = stamps.last!.0 + 8192
            let hit = try onset(render: { try engine.renderOffline(8192, to: $0) == .success },
                                frames: 8192, cycles: 10, buffer: buffer, from: blockStart)
            let target = pending.sentAt == .min ? -1 : pending.sentAt + offset
            deltas.append("\(offset):\(hit - target)")
            log("Rohe Engine Block 8192, Offset \(offset): Block \(pending.sentAt), Ziel \(target), Einsatz \(hit), Δ \(hit - target)")
            engine.stop()
        }
        log("Δ je Offset (8192): \(deltas)")
    }

    // MARK: (d) Deterministischer Empfänger (AUv3 im Prozess)

    /// Impuls genau am Ereignis: Δ muss 0 sein; Rohwerte zeigen, wie das
    /// AU die Ereigniszeit sieht (absolut oder relativ).
    func test_d_impulseReceiver_exactOffsets() throws {
        _ = ImpulseInstrumentAU.registered
        var results: [String] = []
        for (block, offset) in [(512, 0), (512, 1), (512, 511), (4096, 4095), (333, 200)] as [(AVAudioFrameCount, Int64)] {
            let ae = AudioEngine(offlineRenderingFormat: format)
            let inst = try instantiate(ImpulseInstrumentAU.desc)
            ae.attachToMixerForTest(inst)
            let stamps = Stamps(), pending = Pending()
            _ = observe(inst.auAudioUnit, stamps, pending)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            for _ in 0..<4 { _ = try ae.renderOfflineForTest(frames: block, into: buffer) }
            pending.offset = offset
            let blockStart = stamps.last!.0 + Int64(block)
            let hit = try onset(render: { try ae.renderOfflineForTest(frames: block, into: $0) == .success },
                                frames: block, cycles: 6, buffer: buffer, from: blockStart)
            let target = pending.sentAt + offset
            let au = try XCTUnwrap(inst.auAudioUnit as? ImpulseInstrumentAU)
            let raw = au.log.count > 0 ? "Ereigniszeit \(au.log.eventTime[0]) im Block \(au.log.blockStart[0])" : "kein Ereignis"
            log("Impuls Block \(block), Offset \(offset): Ziel \(target), Einsatz \(hit), Δ \(hit - target); \(raw)")
            results.append("\(block)/\(offset):\(hit - target)")
            XCTAssertEqual(hit, target, "sampelgenau")
        }
        log("Δ Impuls: \(results)")
    }

    /// Offset ≥ Blocklänge: wird das Ereignis im nächsten Block am richtigen
    /// Sample geliefert, verspätet am Blockanfang oder verworfen?
    func test_e_offsetBeyondBlock() throws {
        _ = ImpulseInstrumentAU.registered
        for offset: Int64 in [512, 600, 1500] {
            let ae = AudioEngine(offlineRenderingFormat: format)
            let inst = try instantiate(ImpulseInstrumentAU.desc)
            ae.attachToMixerForTest(inst)
            let stamps = Stamps(), pending = Pending()
            _ = observe(inst.auAudioUnit, stamps, pending)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
            for _ in 0..<4 { _ = try ae.renderOfflineForTest(frames: 512, into: buffer) }
            pending.offset = offset
            let blockStart = stamps.last!.0 + 512
            let hit = try onset(render: { try ae.renderOfflineForTest(frames: 512, into: $0) == .success },
                                frames: 512, cycles: 6, buffer: buffer, from: blockStart)
            let au = try XCTUnwrap(inst.auAudioUnit as? ImpulseInstrumentAU)
            let raw = (0..<au.log.count).map { "t\(au.log.eventTime[$0])@\(au.log.blockStart[$0])" }
            log("Block 512, Offset \(offset): Ziel \(pending.sentAt + offset), Einsatz \(hit), Ereignisse \(raw)")
        }
    }
}
