import Foundation

// MARK: – Takt und Raster (R8-2a)

public struct Meter: Equatable, Sendable {
    public let beatsPerBar: Int
    public init(beatsPerBar: Int = 4) { self.beatsPerBar = max(1, beatsPerBar) }
}

public enum QuantizeGrid: String, CaseIterable, Sendable {
    case off, bar, half, beat, eighth, sixteenth

    /// Rasterabstand in Beats; `nil` = nicht quantisieren.
    public func stepBeats(_ meter: Meter) -> Double? {
        switch self {
        case .off:       return nil
        case .bar:       return Double(meter.beatsPerBar)
        case .half:      return 2
        case .beat:      return 1
        case .eighth:    return 0.5
        case .sixteenth: return 0.25
        }
    }
}

public enum Quantizer {

    /// Frühester Rasterpunkt, dessen Sample ≥ `earliest` liegt, als
    /// nächstliegendes ganzes Sample. Ohne Raster: `earliest` selbst.
    /// Ein Rasterpunkt genau auf `earliest` zählt (kein unnötiges Warten).
    public static func target(earliest: Int64, grid: QuantizeGrid, meter: Meter, map: TempoMap) -> Int64 {
        guard let step = grid.stepBeats(meter) else { return earliest }
        let b = map.beat(atSample: earliest)
        var n = (b / step - 1e-9).rounded(.up)
        while true {
            let s = Int64(map.sample(atBeat: n * step).rounded())
            if s >= earliest { return s }
            n += 1   // Rundung landete vor `earliest`: nächster Rasterpunkt
        }
    }
}
