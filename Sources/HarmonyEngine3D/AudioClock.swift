import Foundation
import AudioToolbox
import HarmonyAtomics
import HarmonyTime

// MARK: – AudioClock (R8-2b)
//
// Veröffentlicht die Sampleuhr des Audio-Renders für Planer außerhalb des
// Audio-Threads (Szene, später Raster). Vertrag:
//
//   – Genau ein Schreiber: der Rendercallback EINES Synth-Knotens (CH0,
//     `AudioEngine`). Alle vier Synths hängen an derselben Engine und sehen
//     pro Zyklus dieselbe Sampelzeit (Graph-Test `AudioClockGraphTests`).
//   – Veröffentlicht wird am Anfang jedes Callbacks: Sampelzeit und Hostzeit
//     des Blockanfangs, Blockgröße, Sample-Rate und Epoche, zusammen über
//     einen seq_cst-Seqlock (`HarmonyAtomics`). Der Schreiber wartet nie;
//     Leser versuchen es begrenzt oft und bekommen sonst `nil`.
//   – Epoche: zählt jede zusammenhängende Zeitbasis (`RenderEpochTracker`,
//     dieselben Regeln in jedem Synth). Neu beim ersten Block, nach einem
//     Block ohne gültige Sampelzeit, bei einem Sprung der Sampelzeit
//     (Stillstand mit Neubeginn, Gerätewechsel, Überlast mit Lücke), bei
//     einem Bruch der Hostzeit und auf Anforderung (`requestNewEpoch`).
//     Geplante Ereignisse tragen ihre Epoche; der Synth verwirft Starts
//     einer alten Epoche und führt deren Offs sofort aus.
//   – Die Hostzeit ist die, die CoreAudio dem Blockanfang zuordnet; live
//     gemessen liegt sie einige Millisekunden NACH dem Callback-Aufruf.
//   – Ohne gültige Hostzeit (Offline-Render) gibt es die Sampleuhr, aber
//     keine Brücke zur Hostzeit (`hostTime == nil`).
//   – Gültigkeit: `current(…)` liefert nur einen Schnappschuss, der höchstens
//     `maxAge` Sekunden Hostzeit alt ist — eine stehende Engine veröffentlicht
//     nichts mehr, ihr letzter Anker verfällt.
//   – Hörbare Zeit = Hostzeit des Samples + Ausgabelatenz (getrennt
//     ausgewiesen, `audibleHostSeconds`).

struct AudioClockSnapshot: Equatable, Sendable {
    /// Sampelzeit am Anfang des zuletzt begonnenen Renderblocks.
    let sampleTime: Int64
    /// Mach-Hostzeit desselben Samples; `nil` ohne gültige Hostzeit.
    let hostTime: UInt64?
    let sampleRate: Double
    let frameCount: Int
    let epoch: Int64
    /// Ausgabelatenz in Sekunden (Render → hörbar), separat gesetzt.
    let outputLatencySeconds: Double
    /// Folgenummer der Veröffentlichung (steigt mit jeder).
    var sequence: Int64 = 0

    /// Erstes Sample nach dem zuletzt begonnenen Block.
    var nextBlockStart: Int64 { sampleTime + Int64(frameCount) }

    /// Brücke Hostzeit ↔ Sampleuhr; `nil` ohne gültige Hostzeit.
    var hostSampleClock: HostSampleClock? {
        guard let hostTime else { return nil }
        return HostSampleClock(anchorSample: sampleTime,
                               anchorHostSeconds: HostTime.seconds(fromTicks: hostTime),
                               sampleRate: sampleRate)
    }

    /// Hostzeit (Sekunden), zu der ein Sample hörbar wird.
    func audibleHostSeconds(atSample s: Int64) -> Double? {
        hostSampleClock.map { $0.hostSeconds(atSample: s) + outputLatencySeconds }
    }
}

/// Mach-Hostzeit ↔ Sekunden.
enum HostTime {
    private static let ticksPerNanosecond: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.denom) / Double(info.numer)
    }()

    static func seconds(fromTicks t: UInt64) -> Double { Double(t) / ticksPerNanosecond * 1e-9 }
    static func ticks(fromSeconds s: Double) -> UInt64 { UInt64(max(0, s * 1e9 * ticksPerNanosecond).rounded()) }
    static func now() -> UInt64 { mach_absolute_time() }
}

/// Merkzustand eines Folgers (nur dessen Callback).
struct FollowerEpochState {
    var lastKnown: Int64 = 0
    /// Nach einem Bruch: erst eine Epoche über diesem Wert gilt — außer bei
    /// einer lokalen Lücke (siehe `followerEpoch`).
    var awaitAbove: Int64?
    /// Höchster je gesehener Blockanfang (auch in Blöcken mit unbekannter
    /// Epoche, Codex 2c0385e P2).
    var highWater: Int64?
    /// Seit dem Bruch ein Rücksprung unter `highWater`: gleiche Epoche gilt
    /// nicht mehr als lokale Lücke, bis ein Block angenommen ist.
    var sawBackJump = false
}

final class AudioClockPublisher: @unchecked Sendable {

    private enum Field: Int, CaseIterable {
        case valid, sampleTime, hostValid, hostTime, frameCount, epoch, seenResets
    }
    private static let fieldCount = Int32(Field.allCases.count)
    static let readAttempts: Int32 = 64

    let sampleRate: Double

    // Geteilte Zellen — nur über HarmonyAtomics.
    private let seq: UnsafeMutablePointer<Int64>
    private let cells: UnsafeMutablePointer<Int64>
    private let resetRequests: UnsafeMutablePointer<Int64>
    private let latencyBits: UnsafeMutablePointer<Int64>

    // Nur der Schreiber (Audio-Thread) — keine Freigabe an andere Threads.
    private let values: UnsafeMutablePointer<Int64>
    private var writerTracker = RenderEpochTracker()

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        seq = .allocate(capacity: 1); seq.initialize(to: 0)
        cells = .allocate(capacity: Int(Self.fieldCount)); cells.initialize(repeating: 0, count: Int(Self.fieldCount))
        values = .allocate(capacity: Int(Self.fieldCount)); values.initialize(repeating: 0, count: Int(Self.fieldCount))
        resetRequests = .allocate(capacity: 1); resetRequests.initialize(to: 0)
        latencyBits = .allocate(capacity: 1); latencyBits.initialize(to: Int64(bitPattern: (0.0).bitPattern))
    }

    deinit {
        for p in [seq, resetRequests, latencyBits] { p.deallocate() }
        cells.deallocate(); values.deallocate()
    }

    // MARK: Schreiber (nur Rendercallback des Zeitgebers)

    /// Epoche der letzten Veröffentlichung — nur der Schreiber liest sie.
    var writerEpoch: Int64 { writerTracker.epoch }

    /// Am Anfang des Callbacks. Keine Allokation, kein Lock, wartet nie.
    /// Rückgabe: mit diesem Block beginnt eine neue Epoche.
    @discardableResult
    func publish(sampleTime: Int64?, hostTime: UInt64?, frameCount: Int) -> Bool {
        let fresh = writerTracker.observe(sampleTime: sampleTime, hostTime: hostTime, frameCount: frameCount,
                                          sampleRate: sampleRate, resets: resetCount)
        guard let s = sampleTime else {
            values[Field.valid.rawValue] = 0
            values[Field.hostValid.rawValue] = 0
            he_seqlock_write(seq, cells, values, Self.fieldCount)
            return false
        }
        values[Field.valid.rawValue] = 1
        values[Field.sampleTime.rawValue] = s
        values[Field.hostValid.rawValue] = hostTime == nil ? 0 : 1
        values[Field.hostTime.rawValue] = Int64(bitPattern: hostTime ?? 0)
        values[Field.frameCount.rawValue] = Int64(frameCount)
        values[Field.epoch.rawValue] = writerTracker.epoch
        values[Field.seenResets.rawValue] = writerTracker.seenResetCount
        he_seqlock_write(seq, cells, values, Self.fieldCount)
        return fresh
    }

    /// Unbekannte Epoche (Folger/Raum vor der Veröffentlichung nach einem Bruch).
    static let unknownEpoch = Int64.min

    /// Epoche für den Callback eines Folgers (anderer Synth, Raum) — die
    /// eine Quelle ist der Zeitgeber. Bekannt, wenn der Zeitgeber diesen
    /// Block schon veröffentlicht hat, oder wenn der Folger selbst keinen
    /// Bruch sieht und keine Anforderung offen ist (dann gilt die letzte).
    /// Sonst `unknownEpoch`: der Folger nimmt in diesem Block keine Termine
    /// an und der Raum liest nichts (Codex-Nachprüfung 2: Folger vor CH0).
    /// `state`: Merkzustand dieses Folgers. Nach einem eigenen Bruch gilt
    /// eine Veröffentlichung nur für genau diesen Block (gleiche Sampelzeit)
    /// und nur, wenn sie
    ///  – eine GRÖSSERE Epoche als vor dem Bruch trägt (globaler Bruch), oder
    ///  – bei gleicher Epoche nach allem liegt, was der Folger je sah (auch
    ///    unbekannte Blöcke) und seit dem Bruch kein Rücksprung kam:
    ///    Sprung nach vorn = lokale Lücke (Folger wurde nicht gezogen, Uhr
    ///    lief weiter, Codex ddc1831 P1). Eine Sampelzeit nach allem, was der
    ///    Folger kannte, kann nur der Zeitgeber in diesem Durchlauf
    ///    veröffentlicht haben; eine offene Neustart-Anforderung sperrt
    ///    `snapshot()` ohnehin.
    /// Rücksprung auf eine früher veröffentlichte Sampelzeit bleibt
    /// unbekannt (Codex-Nachprüfung 7e87c1e).
    func followerEpoch(sampleTime: Int64?, localBreak: Bool, state: inout FollowerEpochState) -> Int64 {
        if localBreak || sampleTime == nil { state.awaitAbove = state.awaitAbove ?? state.lastKnown }
        guard let s = sampleTime else { return Self.unknownEpoch }
        let before = state.highWater
        if let hw = before, s <= hw, state.awaitAbove != nil { state.sawBackJump = true }
        state.highWater = max(before ?? s, s)
        guard let snap = snapshot() else { return Self.unknownEpoch }
        if let floor = state.awaitAbove {
            guard snap.sampleTime == s else { return Self.unknownEpoch }
            let forwardGap = snap.epoch == floor && !state.sawBackJump && before.map { s > $0 } == true
            guard snap.epoch > floor || forwardGap else { return Self.unknownEpoch }
            state.awaitAbove = nil
            state.sawBackJump = false
            state.highWater = s                                      // neue Zeitlinie (global) oder dieselbe
        }
        state.lastKnown = snap.epoch
        return snap.epoch
    }

    /// Anforderungen neuer Epochen (alle Synths lesen ihn, Audio-Thread).
    var resetCount: Int64 { he_atomic_load_acquire(resetRequests) }

    // MARK: Steuerseite

    /// Nächster Block beginnt eine neue Epoche (Engine-Neustart, Gerätewechsel).
    func requestNewEpoch() { _ = he_atomic_fetch_add_relaxed(resetRequests, 1) }

    func setOutputLatency(seconds: Double) {
        he_atomic_store_release(latencyBits, Int64(bitPattern: max(0, seconds).bitPattern))
    }

    // MARK: Leser (beliebiger Thread)

    /// Letzter Schnappschuss; `nil`: nie veröffentlicht, ungültig oder kein
    /// konsistenter Lesevorgang in `readAttempts` Versuchen.
    func snapshot() -> AudioClockSnapshot? {
        read(hook: nil, context: nil)
    }

    /// Nur mit gültiger Hostzeit, höchstens `maxAge` Sekunden alt und
    /// höchstens `maxLead` voraus (live liegt der Anker einige ms nach dem
    /// Aufruf; weiter voraus ist er kein glaubwürdiger Anker).
    func current(nowHostTime: UInt64 = HostTime.now(), maxAge: Double = 0.25,
                 maxLead: Double = 0.1) -> AudioClockSnapshot? {
        guard let snap = snapshot(), let h = snap.hostTime else { return nil }
        if h >= nowHostTime { return HostTime.seconds(fromTicks: h - nowHostTime) <= maxLead ? snap : nil }
        return HostTime.seconds(fromTicks: nowHostTime - h) <= maxAge ? snap : nil
    }

    /// Test-Einstieg: `between` läuft zwischen den Feldlesungen.
    func read(hook: (@convention(c) (UnsafeMutableRawPointer?) -> Void)?,
              context: UnsafeMutableRawPointer?) -> AudioClockSnapshot? {
        withUnsafeTemporaryAllocation(of: Int64.self, capacity: Int(Self.fieldCount)) { out in
            let base = out.baseAddress!
            let sequence = he_seqlock_read_hooked(seq, cells, base, Self.fieldCount, Self.readAttempts, hook, context)
            guard sequence > 0, base[Field.valid.rawValue] == 1 else { return nil }
            // Angeforderte, vom Schreiber noch nicht übernommene neue Epoche:
            // der alte Anker gilt ab der Anforderung nicht mehr.
            guard base[Field.seenResets.rawValue] == resetCount else { return nil }
            return AudioClockSnapshot(
                sampleTime: base[Field.sampleTime.rawValue],
                hostTime: base[Field.hostValid.rawValue] == 1 ? UInt64(bitPattern: base[Field.hostTime.rawValue]) : nil,
                sampleRate: sampleRate,
                frameCount: Int(base[Field.frameCount.rawValue]),
                epoch: base[Field.epoch.rawValue],
                outputLatencySeconds: Double(bitPattern: UInt64(bitPattern: he_atomic_load_acquire(latencyBits))),
                sequence: sequence)
        }
    }
}

// MARK: – Sampelzeit-Sonde je Synth (Diagnose, R8-2b)
//
// Jeder SynthNode legt die Sampelzeit seines Blockanfangs ab (eine relaxte
// atomare Speicherung je Callback). Nur für den Nachweis, dass alle Synths
// dieselbe Domäne sehen; plant nichts.

final class RenderSampleProbe: @unchecked Sendable {
    static let invalid = Int64.min
    private let cell: UnsafeMutablePointer<Int64>
    init() { cell = .allocate(capacity: 1); cell.initialize(to: Self.invalid) }
    deinit { cell.deallocate() }
    func store(_ v: Int64?) { he_atomic_store_relaxed(cell, v ?? Self.invalid) }
    var value: Int64? { let v = he_atomic_load_relaxed(cell); return v == Self.invalid ? nil : v }
}
