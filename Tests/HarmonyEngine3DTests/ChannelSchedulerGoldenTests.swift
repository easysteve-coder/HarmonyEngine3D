import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – R8-3d-1 Verhaltensgleichheit beim Herauslösen des Zeitkerns
//
// Rendert Szenarien des Notenwegs (Codex-Planprüfung R8-3d: gleiche
// Fälligkeit, verspätetes Ersatz-On, Schnitt + frisches On, dichter Block
// über dem Teilungslimit, Mindestdauer, Neustart) und vergleicht einen
// Fingerabdruck der Ausgabe mit dem Stand vor dem Umbau.

final class ChannelSchedulerGoldenTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    /// FNV-1a über die Float-Bits beider Kanäle.
    private final class Hasher64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func add(_ buffer: AVAudioPCMBuffer) {
            for ch in 0..<Int(buffer.format.channelCount) {
                let p = buffer.floatChannelData![ch]
                for i in 0..<Int(buffer.frameLength) {
                    var b = p[i].bitPattern
                    for _ in 0..<4 { h ^= UInt64(b & 0xff); h = h &* 0x100_0000_01b3; b >>= 8 }
                }
            }
        }
    }

    private func render(_ ae: AudioEngine, _ h: Hasher64, _ n: AVAudioFrameCount, times: Int = 1) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        for _ in 0..<times {
            XCTAssertEqual(try ae.renderOfflineForTest(frames: n, into: buffer), .success)
            h.add(buffer)
        }
    }

    private func now(_ ae: AudioEngine) -> (sample: Int64, epoch: Int64) {
        let s = ae.audioClock!.snapshot()!
        return (s.sampleTime + Int64(s.frameCount), s.epoch)
    }

    /// Alle Szenarien auf einer Engine; Fingerabdruck je Szenario.
    func scenarios() -> [String: UInt64] {
        var out: [String: UInt64] = [:]
        func run(_ name: String, _ body: (AudioEngine, Hasher64) -> Void) {
            let ae = AudioEngine(offlineRenderingFormat: format)
            let h = Hasher64()
            render(ae, h, 512, times: 2)
            body(ae, h)
            out[name] = h.h
        }
        run("gleicheFaelligkeit") { ae, h in
            let (t, e) = now(ae)
            for (i, n) in [60, 64, 67].enumerated() {
                ae.scheduleNoteOn(channel: 0, note: UInt8(n), velocity: 100, at: PlanInstant(sample: t + 300, epoch: e, hostTicks: 0),
                                  strike: UInt32(i + 1), holdSeconds: 0, replacing: 0)
            }
            ae.scheduleNoteOff(channel: 0, note: 64, at: PlanInstant(sample: t + 300, epoch: e, hostTicks: 0), strike: 2)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 12)
        }
        run("verspaetetesErsatzOn") { ae, h in
            ae.noteOn(channel: 1, note: 40, velocity: 90, strike: 1)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 3)
            let (t, e) = now(ae)
            ae.scheduleNoteOn(channel: 1, note: 40, velocity: 120, at: PlanInstant(sample: t - 700, epoch: e, hostTicks: 0),
                              strike: 2, holdSeconds: 0, replacing: 1)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 8)
            ae.noteOff(channel: 1, note: 40, strike: 2)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 8)
        }
        run("schnittUndFrischesOn") { ae, h in
            ae.noteOn(channel: 2, note: 72, velocity: 100, strike: 1)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 4)
            let (t, e) = now(ae)
            ae.scheduleNoteOn(channel: 2, note: 74, velocity: 100, at: PlanInstant(sample: t + 900, epoch: e, hostTicks: 0),
                              strike: 2, holdSeconds: 0, replacing: 0)
            ae.panic(heldNotes: [NoteKey(channel: 2, note: 72)])
            ae.noteOn(channel: 2, note: 76, velocity: 80, strike: 3)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 10)
        }
        run("dichterBlock") { ae, h in
            let (t, e) = now(ae)
            for i in 0..<120 {
                let n = UInt8(48 + i % 24)
                ae.scheduleNoteOn(channel: 0, note: n, velocity: 90, at: PlanInstant(sample: t + Int64(i * 30), epoch: e, hostTicks: 0),
                                  strike: UInt32(i + 1), holdSeconds: 0, replacing: 0)
                ae.scheduleNoteOff(channel: 0, note: n, at: PlanInstant(sample: t + Int64(i * 30 + 15), epoch: e, hostTicks: 0),
                                   strike: UInt32(i + 1))
            }
            ae.flushCommandsForTest()
            render(ae, h, 4096, times: 3)
        }
        run("sofortNeuanschlag") { ae, h in
            ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 4)
            // Sofortiger Ersatz der klingenden Taste (`replaces`): Off, dann On.
            ae.pushForTest(channel: 0, NoteEvent(kind: .noteOn, note: 60, velocity: 70, strike: 2, replaces: 1))
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 4)
            ae.noteOff(channel: 0, note: 60, strike: 1)                   // altes Off: wirkungslos
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 4)
            ae.noteOff(channel: 0, note: 60, strike: 2)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 8)
        }
        run("mindestdauer") { ae, h in
            let (t, e) = now(ae)
            ae.scheduleNoteOn(channel: 0, note: 62, velocity: 100, at: PlanInstant(sample: t + 100, epoch: e, hostTicks: 0),
                              strike: 1, holdSeconds: 0.05, replacing: 0)
            ae.scheduleNoteOff(channel: 0, note: 62, at: PlanInstant(sample: t + 200, epoch: e, hostTicks: 0), strike: 1)
            ae.flushCommandsForTest()
            render(ae, h, 256, times: 30)
        }
        run("neustart") { ae, h in
            let (t, e) = now(ae)
            ae.noteOn(channel: 0, note: 55, velocity: 100, strike: 1)
            ae.scheduleNoteOn(channel: 0, note: 57, velocity: 100, at: PlanInstant(sample: t + 5000, epoch: e, hostTicks: 0),
                              strike: 2, holdSeconds: 0, replacing: 0)
            ae.scheduleNoteOff(channel: 0, note: 55, at: PlanInstant(sample: t + 6000, epoch: e, hostTicks: 0), strike: 1)
            ae.flushCommandsForTest()
            render(ae, h, 512, times: 3)
            ae.simulateConfigurationChangeForTest()
            let end = Date().addingTimeInterval(3)
            while !ae.isEngineRunningForTest, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            render(ae, h, 512, times: 20)
        }
        return out
    }

    /// Stand vor dem Umbau (R8-3d-1), aufgenommen mit unverändertem Synth.
    static let golden: [String: UInt64] = [
        "dichterBlock": 0xb651942eddec42a4,
        "gleicheFaelligkeit": 0x114e0ff933d6dbb6,
        "mindestdauer": 0x20a42677bb777068,
        "neustart": 0x2e5b488c8b1fbb64,
        "schnittUndFrischesOn": 0x7dc4ad02746e2cc8,
        "sofortNeuanschlag": 0x37214fe8f56a1330,
        "verspaetetesErsatzOn": 0xceaa495cf1663a13,
    ]

    func test_deterministic_twoRuns() {
        XCTAssertEqual(scenarios(), scenarios())
    }

    func test_matchesGolden() throws {
        let got = scenarios()
        if let dir = ProcessInfo.processInfo.environment["HE3D_GOLDEN_DIR"] {
            let lines = got.keys.sorted().map { "\"\($0)\": 0x\(String(got[$0]!, radix: 16))," }
            try lines.joined(separator: "\n").write(to: URL(fileURLWithPath: dir).appendingPathComponent("golden.txt"),
                                                    atomically: true, encoding: .utf8)
        }
        guard !Self.golden.isEmpty else { throw XCTSkip("Golden noch nicht aufgenommen") }
        XCTAssertEqual(got, Self.golden)
    }
}
