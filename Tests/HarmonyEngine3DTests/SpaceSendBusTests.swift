import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – SpaceSendBus: eine Spur je Synth (R8-0d)
//
// 1. Spur-Vertrag deterministisch (Summe je Zeitfenster, feste Latenz bei
//    wechselnder Zugreihenfolge, kein veraltetes Material nach Leserstau).
// 2. Vier Schreiber und ein Leser auf echten Threads (unter TSan aussagekräftig).
// 3. Produktgraph: vier echte SynthNodes + DeepSpaceReturnNode an EINER
//    AVAudioEngine (Offline-Rendering) — Review R-01 verlangte genau das statt
//    des Ein-Synth-Harness.

final class SpaceSendBusTests: XCTestCase {

    /// Ein Schreiber-Zyklus: Block [t, t+frames) mit konstantem Wert.
    private func write(_ lane: SpaceSendBus.Lane, value: Float, at t: Int64, frames: Int) {
        let l = [Float](repeating: value, count: frames)
        lane.beginBlock(sampleTime: t, frameCount: frames)
        l.withUnsafeBufferPointer { p in
            lane.accumulate(left: p.baseAddress!, right: p.baseAddress!,
                            gainStart: 1, gainEnd: 1, frameCount: frames)
        }
        lane.commit()
    }

    /// Ein Leser-Zyklus für den Block [t, t+frames); liefert den (konstanten)
    /// Wert oder nil, wenn der Block nicht konstant ist.
    private func read(_ bus: SpaceSendBus, at t: Int64?, frames: Int) -> Float? {
        var out = [Float](repeating: -1, count: frames)
        out.withUnsafeMutableBufferPointer {
            bus.drain(into: $0.baseAddress!, frameCount: frames, sampleTime: t)
        }
        return Set(out).count == 1 ? out[0] : nil
    }

    func test_fourLanes_areSummedForTheSameTimeWindow() {
        let n = 64
        let bus = SpaceSendBus(laneCount: 4, capacity: n)
        for i in 0..<4 { write(bus.lane(i), value: Float(i + 1), at: 0, frames: n) }
        XCTAssertEqual(read(bus, at: Int64(n), frames: n), 10, "Fenster [0, n) einen Block später")
        XCTAssertEqual(read(bus, at: Int64(2 * n), frames: n), 0, "nicht geschriebenes Fenster ist Stille")
    }

    /// Codex-Review R8-0: wechselnde Zugreihenfolge (Synth vor/nach Raum)
    /// ergab mit dem Ring-Transport [0, 2, 0, 4, 0, 6]. Mit Zeitbezug ist die
    /// Latenz fest ein Block: Zyklus k liest den Wert von Zyklus k−1.
    func test_alternatingPullOrder_keepsAConstantOneBlockDelay() {
        let n = 16
        let bus = SpaceSendBus(laneCount: 1, capacity: n)
        var heard: [Float?] = []
        for k in 0..<8 {
            let t = Int64(k * n)
            if k % 2 == 0 {
                write(bus.lane(0), value: Float(k + 1), at: t, frames: n)
                heard.append(read(bus, at: t, frames: n))
            } else {
                heard.append(read(bus, at: t, frames: n))
                write(bus.lane(0), value: Float(k + 1), at: t, frames: n)
            }
        }
        XCTAssertEqual(heard, [0, 1, 2, 3, 4, 5, 6, 7])
    }

    /// Codex-Review R8-0: nach einem Leserstau kam früher ein alter Block
    /// (Block 4 statt 10). Jetzt: Stille, bis wieder lückenlos geschrieben
    /// ist, dann das passende Fenster — nie veraltetes Material.
    func test_stalledReader_neverHearsStaleBlocks() {
        let n = 8
        let bus = SpaceSendBus(laneCount: 1, capacity: n)
        for k in 0..<10 { write(bus.lane(0), value: Float(k + 1), at: Int64(k * n), frames: n) }
        XCTAssertGreaterThan(bus.lane(0).droppedBlocks, 0, "Ring = 8 Blöcke, Leser hat nie gelesen")

        var heard: [Float?] = []
        for k in 10..<14 {
            let t = Int64(k * n)
            write(bus.lane(0), value: Float(k + 1), at: t, frames: n)
            heard.append(read(bus, at: t, frames: n))
        }
        for (idx, v) in heard.enumerated() {
            let k = 10 + idx
            XCTAssertTrue(v == 0 || v == Float(k), "Zyklus \(k): \(String(describing: v)) ist veraltet")
        }
        XCTAssertEqual(heard.last!, 13, "nach dem Stau wieder lückenlos")
    }

    /// Codex-Nachprüfung R8-0: wechselnde Blockgrößen ergaben mit `t − n`
    /// die Fenster [0,4), [6,8), [6,10) — Samples fehlten oder kamen doppelt.
    /// Der Schreiber schreibt hier die absolute Sampelzeit als Wert; der
    /// Leser muss eine lückenlose, doppelfreie Rampe hören.
    func test_varyingBlockSizes_keepWindowsContiguous() {
        let bus = SpaceSendBus(laneCount: 1, capacity: 8)
        let lane = bus.lane(0)
        var heard: [Float] = []
        var t: Int64 = 0
        for (k, n) in [4, 2, 4, 2, 2, 4, 3, 4].enumerated() {
            let ramp = (0..<n).map { Float(t + Int64($0)) }
            func write() {
                lane.beginBlock(sampleTime: t, frameCount: n)
                ramp.withUnsafeBufferPointer { p in
                    // accumulate bildet (L+R)/2 → L=R=Rampe
                    lane.accumulate(left: p.baseAddress!, right: p.baseAddress!,
                                    gainStart: 1, gainEnd: 1, frameCount: n)
                }
                lane.commit()
            }
            var out = [Float](repeating: -1, count: n)
            func readBlock() {
                out.withUnsafeMutableBufferPointer { bus.drain(into: $0.baseAddress!, frameCount: n, sampleTime: t) }
            }
            if k % 2 == 0 { write(); readBlock() } else { readBlock(); write() }
            heard.append(contentsOf: out)
            t += Int64(n)
        }
        // D = 4 ab dem ersten Block: die ersten vier Samples sind Stille,
        // danach die Rampe 0, 1, 2, … ohne Lücke und ohne Wiederholung.
        XCTAssertEqual(Array(heard.prefix(4)), [0, 0, 0, 0])
        XCTAssertEqual(Array(heard.dropFirst(4)), (0..<(heard.count - 4)).map(Float.init))
    }

    func test_invalidTimestamp_isSilence() {
        let bus = SpaceSendBus(laneCount: 1, capacity: 8)
        write(bus.lane(0), value: 1, at: 0, frames: 8)
        XCTAssertEqual(read(bus, at: nil, frames: 8), 0)
        let lane = bus.lane(0)
        lane.beginBlock(sampleTime: nil, frameCount: 8)
        lane.commit()
        XCTAssertEqual(read(bus, at: 16, frames: 8), 0, "Lücke durch ungültigen Zeitstempel")
    }

    /// Vier Schreiber-Threads (wie vier SynthNode-Callbacks) und ein Leser
    /// gleichzeitig, jeder mit eigener Zeitachse. Jede gelesene Summe muss
    /// eine Teilsumme von {1,2,4,8} sein; unter TSan kein Befund.
    func test_fourConcurrentWritersAndOneReader() {
        let n = 128
        let bus = SpaceSendBus(laneCount: 4, capacity: n)
        let group = DispatchGroup()
        let stop = LockedValue(false)

        for i in 0..<4 {
            group.enter()
            Thread {
                for k in 0..<3000 { self.write(bus.lane(i), value: Float(1 << i), at: Int64(k * n), frames: n) }
                group.leave()
            }.start()
        }
        var bad = 0
        let reader = Thread {
            var out = [Float](repeating: 0, count: n)
            var k: Int64 = 1
            while true {
                let s = stop.get()
                out.withUnsafeMutableBufferPointer {
                    bus.drain(into: $0.baseAddress!, frameCount: n, sampleTime: k * Int64(n))
                }
                for v in out where !(v >= 0 && v <= 15 && v == v.rounded()) { bad += 1 }
                k = (k % 2999) + 1
                if s { break }
            }
        }
        reader.start()
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        stop.set(true)
        while !reader.isFinished { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertEqual(bad, 0)
    }
}

// MARK: – Produktgraph: vier SynthNodes, eine Raumkette

final class SpaceSendProductGraphTests: XCTestCase {

    /// Rendert vier echte SynthNodes mit je eigener Spur und den
    /// DeepSpaceReturnNode in EINER Engine. Die Synths gehen über einen
    /// stummen Mixer (sie müssen gezogen werden), gemessen wird nur der Raum.
    private func renderRoom(playing channels: Set<Int>, frames total: Int, withClock: Bool = false) throws -> [Float] {
        let sampleRate = 48_000.0
        // Mit Uhr wie im Produkt: CH0 Zeitgeber, alle anderen und der Raum folgen.
        let clock: AudioClockPublisher? = withClock ? AudioClockPublisher(sampleRate: sampleRate) : nil
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let bus = SpaceSendBus(laneCount: 4)
        var params = SynthParams.defaults
        params.voiceEngine = .atmospheric
        params.spaceSend = 1.0
        params.spaceSendChannelGain = 1.0

        let engine = AVAudioEngine()
        let dryMute = AVAudioMixerNode()
        engine.attach(dryMute)
        dryMute.outputVolume = 0
        engine.connect(dryMute, to: engine.mainMixerNode, format: format)

        var synths: [SynthNode] = []
        for i in 0..<4 {
            let s = SynthNode()
            s.prepare(sampleRate: sampleRate, params: params, spaceSendBus: bus.lane(i),
                      clock: clock, publishesClock: i == 0)
            engine.attach(s.sourceNode)
            engine.connect(s.sourceNode, to: dryMute, format: format)
            synths.append(s)
        }
        let room = DeepSpaceReturnNode(bus: bus)
        room.prepare(sampleRate: sampleRate, clock: clock)
        engine.attach(room.sourceNode)
        engine.connect(room.sourceNode, to: engine.mainMixerNode, format: format)

        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        try engine.start()
        defer { engine.stop() }

        for i in channels { synths[i].noteOn(note: UInt8(48 + 7 * i), velocity: 110) }

        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
        var out: [Float] = []
        while out.count < total {
            let status = try engine.renderOffline(512, to: buffer)
            XCTAssertEqual(status, .success)
            out.append(contentsOf: UnsafeBufferPointer(start: buffer.floatChannelData![0],
                                                       count: Int(buffer.frameLength)))
        }
        return out
    }

    private func rms(_ x: [Float]) -> Float {
        (x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count))).squareRoot()
    }

    func test_eachOfFourSynths_reachesTheSharedRoom() throws {
        for ch in 0..<4 {
            let room = try renderRoom(playing: [ch], frames: 24_000)
            XCTAssertGreaterThan(rms(room), 1e-4, "Kanal \(ch) speist den Raum nicht")
        }
    }

    /// Mit gemeinsamer Uhr (Epoche auf Schreiber- und Leserseite): jeder
    /// Kanal erreicht den Raum weiterhin.
    func test_withSharedClock_eachChannelStillReachesTheRoom() throws {
        for ch in 0..<4 {
            let room = try renderRoom(playing: [ch], frames: 24_000, withClock: true)
            XCTAssertGreaterThan(rms(room), 1e-4, "Kanal \(ch) speist den Raum nicht (mit Uhr)")
        }
    }

    func test_allFourTogether_areFiniteAndLouderThanOne() throws {
        let one = try renderRoom(playing: [0], frames: 24_000)
        let all = try renderRoom(playing: [0, 1, 2, 3], frames: 24_000)
        XCTAssertTrue(all.allSatisfy(\.isFinite))
        XCTAssertGreaterThan(rms(all), rms(one))
    }
}
