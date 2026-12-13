import Foundation

// MARK: – ClockFollower (R8-2a)
//
// Folgt einer externen MIDI-Clock (24 Ticks je Viertel). Tempo aus der
// Spanne der letzten bis zu 48 Ticks (zwei Beats): mittelt Zeitstempel-Jitter
// stärker als ein gleitender Mittelwert einzelner Abstände.
//
// Ausreißer: ein Abstand außerhalb 0,6…1,6 × Schätzung wird nicht übernommen;
// eine einzelne Lücke von 2–4 Abständen zählt als verlorene Ticks.
// Drei aufeinanderfolgende Ausreißer, die untereinander auf 10 % übereinstimmen,
// gelten als Tempowechsel: das Fenster beginnt neu.
// Verlust: länger als zwei Beats kein Tick → `isLost`.
// Zeit in Sekunden (Hostzeit), vom Aufrufer geliefert.

public struct ClockFollower: Sendable {

    public static let ticksPerBeat = 24
    private static let window = 48
    private static let plausibleTick = (60.0 / (400 * 24))...(60.0 / (20 * 24))

    public private(set) var isRunning = false
    /// Angenommene Ticks mit fortlaufender Nummer (verlorene Ticks zählen mit).
    private var marks: [(n: Int, t: Double)] = []
    private var lastTick: Double?
    private var lastWasGap = false
    private var outliers: [Double] = []

    public init() { marks.reserveCapacity(Self.window + 1) }

    /// Geschätztes Tempo; `nil` bis mindestens zwei plausible Abstände da sind.
    public var bpm: Double? {
        guard let interval = tickInterval else { return nil }
        return 60 / (interval * Double(Self.ticksPerBeat))
    }

    private var tickInterval: Double? {
        guard marks.count >= 3, let first = marks.first, let last = marks.last, last.n > first.n else { return nil }
        return (last.t - first.t) / Double(last.n - first.n)
    }

    public mutating func tick(at t: Double) {
        defer { lastTick = t }
        guard let last = lastTick, let lastMark = marks.last else { marks = [(0, t)]; return }
        let dt = t - last
        guard dt > 0, dt <= Self.plausibleTick.upperBound * 4 else { reset(at: t); return }
        guard let est = tickInterval else {
            guard Self.plausibleTick.contains(dt) else { reset(at: t); return }
            append(n: lastMark.n + 1, t: t); return
        }
        let ratio = dt / est
        if (0.6...1.6).contains(ratio) {
            outliers.removeAll(); lastWasGap = false
            append(n: lastMark.n + 1, t: t); return
        }
        // Einzelne Lücke von k Abständen (verlorene Ticks): als k Ticks zählen.
        let k = ratio.rounded()
        if !lastWasGap, (2...4).contains(k), abs(ratio - k) < 0.2 {
            lastWasGap = true
            append(n: lastMark.n + Int(k), t: t); return
        }
        lastWasGap = false
        outliers.append(dt)
        if outliers.count >= 3 {
            let lo = outliers.min()!, hi = outliers.max()!
            if hi <= lo * 1.1 {
                // Tempowechsel: Fenster aus den letzten Ticks neu aufbauen.
                let mean = outliers.reduce(0, +) / Double(outliers.count)
                marks = (0...outliers.count).map { ($0, t - Double(outliers.count - $0) * mean) }
            }
            outliers.removeAll()
        }
    }

    public mutating func start(at t: Double) { isRunning = true; lastTick = nil; marks.removeAll(); outliers.removeAll() }
    public mutating func continuePlayback(at t: Double) { isRunning = true }
    public mutating func stop(at t: Double) { isRunning = false }

    /// Länger als zwei Beats (nach aktueller Schätzung) kein Tick.
    public func isLost(at now: Double) -> Bool {
        guard let last = lastTick else { return true }
        let interval = tickInterval ?? (60.0 / (120 * 24))
        return now - last > 2 * Double(Self.ticksPerBeat) * interval
    }

    private mutating func append(n: Int, t: Double) {
        marks.append((n, t))
        if marks.count > Self.window { marks.removeFirst(marks.count - Self.window) }
    }

    private mutating func reset(at t: Double) {
        marks = [(0, t)]; outliers.removeAll(); lastWasGap = false
    }
}

// MARK: – HostSampleClock (R8-2a)
//
// Umrechnung Hostzeit ↔ Sampleuhr über einen Anker (ein Renderblock
// veröffentlicht `sampleTime` und die zugehörige Hostzeit).

public struct HostSampleClock: Equatable, Sendable {
    public let anchorSample: Int64
    public let anchorHostSeconds: Double
    public let sampleRate: Double

    public init(anchorSample: Int64, anchorHostSeconds: Double, sampleRate: Double) {
        self.anchorSample = anchorSample
        self.anchorHostSeconds = anchorHostSeconds
        self.sampleRate = sampleRate
    }

    public func sample(atHostSeconds t: Double) -> Int64 {
        anchorSample + Int64(((t - anchorHostSeconds) * sampleRate).rounded())
    }

    public func hostSeconds(atSample s: Int64) -> Double {
        anchorHostSeconds + Double(s - anchorSample) / sampleRate
    }
}
