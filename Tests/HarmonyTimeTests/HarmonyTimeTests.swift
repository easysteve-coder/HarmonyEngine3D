import XCTest
@testable import HarmonyTime

final class TempoMapTests: XCTestCase {

    let sr = 48_000.0

    func test_constantTempo_beatAndSampleAreExactInverses() {
        let map = TempoMap(sampleRate: sr, bpm: 120)     // 1 Beat = 24 000 Samples
        XCTAssertEqual(map.beat(atSample: 24_000), 1, accuracy: 1e-12)
        XCTAssertEqual(map.sample(atBeat: 4), 96_000, accuracy: 1e-9)
        for s in stride(from: Int64(0), to: 500_000, by: 12_345) {
            XCTAssertEqual(map.sample(atBeat: map.beat(atSample: s)), Double(s), accuracy: 1e-6)
        }
    }

    func test_tempoJump_keepsBeatPositionContinuous() {
        var map = TempoMap(sampleRate: sr, bpm: 120)
        let at: Int64 = 50_000
        let before = map.beat(atSample: at)
        map.setTempo(90, atSample: at)
        XCTAssertEqual(map.beat(atSample: at), before, accuracy: 1e-9, "kein Sprung an der Naht")
        XCTAssertEqual(map.bpm(atSample: at + 1), 90)
        // Danach läuft die Zeit mit 90 BPM: 1 Beat = 32 000 Samples.
        XCTAssertEqual(map.beat(atSample: at + 32_000) - before, 1, accuracy: 1e-9)
    }

    func test_ramp_isContinuousInBeatAndTempo_andInvertible() {
        var map = TempoMap(sampleRate: sr, bpm: 100)
        let at: Int64 = 40_000
        map.setTempo(140, atSample: at, rampSeconds: 2)
        let ramp = Int64(2 * sr)
        // Stetig in Beat und Tempo an beiden Nähten.
        for seam in [at, at + ramp] {
            XCTAssertEqual(map.beat(atFractionalSample: Double(seam) - 0.5), map.beat(atFractionalSample: Double(seam) + 0.5),
                           accuracy: 100.0 / 60 / sr * 1.01 * 140 / 100, "Naht \(seam)")
            XCTAssertEqual(map.bpm(atSample: seam - 1), map.bpm(atSample: seam + 1), accuracy: 0.01)
        }
        XCTAssertEqual(map.bpm(atSample: at + ramp / 2), 120, accuracy: 0.01)
        // Rampenbeats: Mittel 120 BPM über 2 s = 4 Beats.
        XCTAssertEqual(map.beat(atSample: at + ramp) - map.beat(atSample: at), 4, accuracy: 1e-9)
        for s in stride(from: Int64(0), to: at + 3 * ramp, by: 7_777) {
            XCTAssertEqual(map.sample(atBeat: map.beat(atSample: s)), Double(s), accuracy: 1e-5, "\(s)")
        }
    }

    /// Codex-Plan R8-2: Rampe invertierbar Beat → Sample → Beat.
    func test_ramp_beatToSampleToBeat_roundTrips() {
        var map = TempoMap(sampleRate: 44_100, bpm: 72)
        map.setTempo(168, atSample: 10_000, rampSeconds: 3.3)
        map.setTempo(95, atSample: 300_000, rampSeconds: 1.1)
        for i in 0..<400 {
            let b = Double(i) * 0.137
            XCTAssertEqual(map.beat(atFractionalSample: map.sample(atBeat: b)), b, accuracy: 1e-9, "Beat \(b)")
        }
    }

    func test_setTempoAgain_replacesLaterSegments() {
        var map = TempoMap(sampleRate: sr, bpm: 120)
        map.setTempo(60, atSample: 100_000)
        map.setTempo(180, atSample: 50_000)
        XCTAssertEqual(map.segments.count, 2)
        XCTAssertEqual(map.bpm(atSample: 200_000), 180)
        map.setTempo(75, atSample: 0)
        XCTAssertEqual(map.segments.count, 1)
        XCTAssertEqual(map.beat(atSample: 0), 0)
    }

    func test_bpmIsClamped() {
        XCTAssertEqual(TempoMap(sampleRate: sr, bpm: 0).bpm(atSample: 0), TempoMap.bpmRange.lowerBound)
        XCTAssertEqual(TempoMap(sampleRate: sr, bpm: .nan).bpm(atSample: 0), 120)
    }
}

final class QuantizerTests: XCTestCase {

    let map = TempoMap(sampleRate: 48_000, bpm: 120)   // 24 000 Samples/Beat
    let meter = Meter(beatsPerBar: 4)

    func test_gridPoints_areExactSamples() {
        XCTAssertEqual(Quantizer.target(earliest: 1, grid: .beat, meter: meter, map: map), 24_000)
        XCTAssertEqual(Quantizer.target(earliest: 24_000, grid: .beat, meter: meter, map: map), 24_000,
                       "Rasterpunkt genau auf dem Wunsch zählt")
        XCTAssertEqual(Quantizer.target(earliest: 24_001, grid: .beat, meter: meter, map: map), 48_000)
        XCTAssertEqual(Quantizer.target(earliest: 1, grid: .bar, meter: meter, map: map), 96_000)
        XCTAssertEqual(Quantizer.target(earliest: 1, grid: .bar, meter: Meter(beatsPerBar: 3), map: map), 72_000)
        XCTAssertEqual(Quantizer.target(earliest: 1, grid: .sixteenth, meter: meter, map: map), 6_000)
        XCTAssertEqual(Quantizer.target(earliest: 777, grid: .off, meter: meter, map: map), 777)
    }

    func test_targetNeverBeforeEarliest_underRampAndOddRates() {
        var m = TempoMap(sampleRate: 44_100, bpm: 97.3)
        m.setTempo(131.7, atSample: 33_333, rampSeconds: 1.7)
        for e in stride(from: Int64(0), to: 600_000, by: 4_321) {
            for g in [QuantizeGrid.beat, .eighth, .bar] {
                let t = Quantizer.target(earliest: e, grid: g, meter: meter, map: m)
                XCTAssertGreaterThanOrEqual(t, e)
                let beats = m.beat(atSample: t) / g.stepBeats(meter)!
                XCTAssertEqual(beats, beats.rounded(), accuracy: 0.0005, "auf dem Raster (±1 Sample)")
            }
        }
    }
}

final class ClockFollowerTests: XCTestCase {

    /// Deterministischer Jitter (LCG), kein Zufall im Test.
    private func ticks(bpm: Double, count: Int, from start: Double, jitter: Double, seed: inout UInt64) -> [Double] {
        let dt = 60 / (bpm * 24)
        return (0..<count).map { i in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let u = Double(seed >> 11) / Double(1 << 53) * 2 - 1
            return start + Double(i) * dt + u * jitter
        }
    }

    func test_followsTempoWithinHalfBpm_underOneMillisecondJitter() throws {
        var f = ClockFollower(); var seed: UInt64 = 7
        f.start(at: 0)
        for t in ticks(bpm: 123, count: 96, from: 0, jitter: 0.001, seed: &seed) { f.tick(at: t) }
        XCTAssertEqual(try XCTUnwrap(f.bpm), 123, accuracy: 0.5)
        XCTAssertTrue(f.isRunning)
    }

    func test_tempoJump_isFollowedWithinTwoBeats() throws {
        var f = ClockFollower(); var seed: UInt64 = 3
        let a = ticks(bpm: 100, count: 72, from: 0, jitter: 0.0005, seed: &seed)
        for t in a { f.tick(at: t) }
        let b = ticks(bpm: 140, count: 48, from: a.last! + 60 / (140 * 24), jitter: 0.0005, seed: &seed)
        for t in b { f.tick(at: t) }
        XCTAssertEqual(try XCTUnwrap(f.bpm), 140, accuracy: 1)
    }

    func test_singleDroppedTick_doesNotDisturbTheEstimate() throws {
        var f = ClockFollower(); var seed: UInt64 = 1
        var t = ticks(bpm: 120, count: 60, from: 0, jitter: 0, seed: &seed)
        t.remove(at: 40)                                 // ein verlorener Tick
        for x in t { f.tick(at: x) }
        XCTAssertEqual(try XCTUnwrap(f.bpm), 120, accuracy: 0.5)
    }

    func test_lostAfterTwoBeatsWithoutTicks() {
        var f = ClockFollower(); var seed: UInt64 = 1
        let t = ticks(bpm: 120, count: 30, from: 0, jitter: 0, seed: &seed)
        for x in t { f.tick(at: x) }
        XCTAssertFalse(f.isLost(at: t.last! + 0.9))      // < 2 Beats (1 s bei 120)
        XCTAssertTrue(f.isLost(at: t.last! + 1.1))
    }
}

final class HostSampleClockTests: XCTestCase {
    func test_roundTrip() {
        let c = HostSampleClock(anchorSample: 1_000_000, anchorHostSeconds: 500, sampleRate: 48_000)
        XCTAssertEqual(c.sample(atHostSeconds: 501), 1_048_000)
        XCTAssertEqual(c.hostSeconds(atSample: 1_024_000), 500.5, accuracy: 1e-12)
    }
}
