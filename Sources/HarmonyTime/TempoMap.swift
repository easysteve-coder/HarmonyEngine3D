import Foundation

// MARK: – TempoMap (R8-2a)
//
// Abbildung Sample ↔ Beat. Zeitachse ist die Audio-Sampleuhr; Beat 0 liegt
// am Sample 0 des Transports (Taktanfang). Ein Beat ist eine Viertelnote
// (BPM = Viertel je Minute, MIDI-Clock 24 Ticks je Beat); ein Takt hat
// `Meter.beatsPerBar` Viertel.
//
// Ein Segment beginnt bei `startSample` mit `startBeat` und Tempo `bpmStart`;
// das Tempo läuft über `rampSamples` linear (in der Zeit) auf `bpmEnd` und
// bleibt danach konstant. `setTempo` schneidet ab dem Wechselpunkt ab und
// setzt ein neues Segment an — Beatposition stetig (kein Sprung), bei einer
// Rampe auch das Tempo selbst.
//
// Beats im Segment nach t Sekunden (T = Rampendauer, b0/b1 = BPM):
//   t ≤ T:  (b0·t + (b1−b0)·t²/(2T)) / 60
//   t > T:  (b0+b1)/2 · T/60 + b1·(t−T)/60

public struct TempoMap: Equatable, Sendable {

    public struct Segment: Equatable, Sendable {
        public let startSample: Int64
        public let startBeat: Double
        public let bpmStart: Double
        public let bpmEnd: Double
        public let rampSamples: Int64
    }

    public static let bpmRange: ClosedRange<Double> = 10...999

    public let sampleRate: Double
    public private(set) var segments: [Segment]

    public init(sampleRate: Double, bpm: Double) {
        precondition(sampleRate > 0)
        self.sampleRate = sampleRate
        let b = Self.clamp(bpm)
        segments = [Segment(startSample: 0, startBeat: 0, bpmStart: b, bpmEnd: b, rampSamples: 0)]
    }

    // MARK: Abfragen

    public func bpm(atSample s: Int64) -> Double {
        let seg = segments[index(atSample: s)]
        let t = Double(max(0, s - seg.startSample))
        guard seg.rampSamples > 0, t < Double(seg.rampSamples) else { return seg.bpmEnd }
        return seg.bpmStart + (seg.bpmEnd - seg.bpmStart) * t / Double(seg.rampSamples)
    }

    /// Beatposition an einem (auch gebrochenen) Sample.
    public func beat(atFractionalSample s: Double) -> Double {
        let seg = segments[index(atSample: Int64(s.rounded(.down)))]
        return seg.startBeat + beatsInto(seg, seconds: (s - Double(seg.startSample)) / sampleRate)
    }

    public func beat(atSample s: Int64) -> Double { beat(atFractionalSample: Double(s)) }

    /// Exakte (gebrochene) Sampleposition eines Beats.
    public func sample(atBeat b: Double) -> Double {
        var i = segments.count - 1
        while i > 0 && segments[i].startBeat > b { i -= 1 }
        let seg = segments[i]
        return Double(seg.startSample) + secondsInto(seg, beats: b - seg.startBeat) * sampleRate
    }

    // MARK: Ändern

    /// Neues Tempo ab Sample `s`. Mit `rampSeconds > 0` gleitet das Tempo vom
    /// dort geltenden Wert aus; sonst springt nur das Tempo, nie die Beatposition.
    public mutating func setTempo(_ bpm: Double, atSample s: Int64, rampSeconds: Double = 0) {
        let at = max(0, s)
        let beatThere = beat(atSample: at)
        let bpmThere = self.bpm(atSample: at)
        let target = Self.clamp(bpm)
        let ramp = Int64((max(0, rampSeconds) * sampleRate).rounded())
        segments.removeAll { $0.startSample >= at }
        if segments.isEmpty {   // Wechsel bei Sample 0 ersetzt alles
            segments = [Segment(startSample: 0, startBeat: 0,
                                bpmStart: ramp > 0 ? bpmThere : target, bpmEnd: target, rampSamples: ramp)]
            return
        }
        segments.append(Segment(startSample: at, startBeat: beatThere,
                                bpmStart: ramp > 0 ? bpmThere : target, bpmEnd: target, rampSamples: ramp))
    }

    // MARK: Intern

    private func index(atSample s: Int64) -> Int {
        var i = segments.count - 1
        while i > 0 && segments[i].startSample > s { i -= 1 }
        return i
    }

    private func beatsInto(_ seg: Segment, seconds t: Double) -> Double {
        let tt = max(0, t)
        let T = Double(seg.rampSamples) / sampleRate
        let b0 = seg.bpmStart, b1 = seg.bpmEnd
        if seg.rampSamples > 0 && tt <= T {
            return (b0 * tt + (b1 - b0) * tt * tt / (2 * T)) / 60
        }
        let rampBeats = seg.rampSamples > 0 ? (b0 + b1) / 2 * T / 60 : 0
        return rampBeats + b1 * (tt - (seg.rampSamples > 0 ? T : 0)) / 60
    }

    private func secondsInto(_ seg: Segment, beats db: Double) -> Double {
        let d = max(0, db)
        let T = Double(seg.rampSamples) / sampleRate
        let b0 = seg.bpmStart, b1 = seg.bpmEnd
        if seg.rampSamples > 0 {
            let rampBeats = (b0 + b1) / 2 * T / 60
            if d <= rampBeats {
                // (k/2)t² + b0·t − 60·d = 0, k = (b1−b0)/T; stabile Form, auch für k = 0.
                let k = (b1 - b0) / T
                let c = 60 * d
                return 2 * c / (b0 + (b0 * b0 + 2 * k * c).squareRoot())
            }
            return T + (d - rampBeats) * 60 / b1
        }
        return d * 60 / b1
    }

    private static func clamp(_ bpm: Double) -> Double {
        min(bpmRange.upperBound, max(bpmRange.lowerBound, bpm.isFinite ? bpm : 120))
    }
}
