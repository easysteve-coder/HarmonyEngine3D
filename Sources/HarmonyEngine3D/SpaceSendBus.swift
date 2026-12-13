import Foundation
import HarmonyAtomics

// MARK: – SpaceSendBus
//
// W-03c (`.agent_handoff/latest_codex.md`, Runde 072): der Software-Sammelbus
// zwischen den vier `SynthNode`-Renderpfaden und der gemeinsamen
// `AudioCoreDeepSpace`-Kette (`DeepSpaceReturnNode`).
//
// ── Warum ein Softwarebus und kein reiner AVAudioNode-Abgriff ──────────────
//
// Der Space-Send ist PRO STIMME gewichtet: `AudioCoreAtmosphericVoice`
// exponiert `spaceSendLevel` als eigenes Modulationsziel (siehe dort,
// "Sonderfall unter den sieben Modulationszielen"). Dieser Wert existiert nur
// innerhalb des `VoicePool`, vor der Summierung der Stimmen. Ein Abgriff auf
// Graphebene — also hinter `gainX` — koennte ihn prinzipiell nicht mehr
// anwenden, weil dort nur noch die fertige Kanalsumme liegt.
//
// Der Send entsteht deshalb dort, wo die einzelne Stimme noch sichtbar ist,
// und wird ueber diesen Bus an die eine gemeinsame Raumkette gereicht.
//
// ── Verhaeltnis zu `AudioGraphSendTopology` ────────────────────────────────
//
// Der in S-07a getestete Topologie-Deskriptor bleibt eingehalten:
//
//   – CH1/Bass `preChannelDynamics`: der Send entsteht vor `compressorBass`
//     und laeuft nicht durch ihn. Stephans Option-A-Entscheidung vom
//     2026-07-30 ist damit erfuellt — sogar strenger als gefordert, weil der
//     Abgriff noch vor dem Kanal-Gain liegt.
//   – CH0/CH2/CH3 `postGain`: der Kanalfader wirkt trotzdem auf den Send.
//     `AudioEngine` reicht denselben linearen Faderwert, den es auf
//     `gainX.outputVolume` setzt, als `SynthParams.spaceSendChannelGain` in
//     den Pool; der Send ist dadurch post-fader wie ein Abgriff hinter dem
//     Gain. Nicht uebernommen wird die Pan-Position von `gainX` — die Kette
//     ist mono-in (siehe `AudioCoreDeepSpace`, "Mono-Eingang"), eine
//     Pan-Position waere dort ohne Bedeutung.
//
// ── Threading, Zeitbezug und Realtime-Vertrag (R8-0d) ────────────────────
//
// Je `SynthNode` eine eigene **Spur** (`Lane`) mit genau einem Schreiber (der
// Rendercallback dieses Synths) und genau einem Leser (der Rendercallback des
// `DeepSpaceReturnNode`). Kein Speicher hat zwei Schreiber — vorher (bis
// 3.9.12) addierten alle vier Synths in EINEN Puffer, und die
// Ein-Thread-Annahme stand nur im Kommentar (Review R-01).
//
// Zeitbezug: Samples werden über die **Render-Sampelzeit** adressiert
// (`AudioTimeStamp.mSampleTime`, für alle Knoten eines Renderzyklus gleich).
// Der Schreiber legt seinen Block [t, t+n) an seine Zeitposition; der Leser
// liest für seinen Block [t, t+n) das Fenster [t−D, t−D+n) mit fester
// Verzögerung D = größte bisher gesehene Blockgröße. Aufeinanderfolgende
// Fenster schließen damit lückenlos aneinander, auch bei wechselnden
// Blockgrößen, und sind immer schon geschrieben (D ≥ jeder Schreibblock) —
// gleichgültig, in welcher Reihenfolge oder wie parallel AVAudioEngine die
// Callbacks ausführt. Alle Spuren summieren dasselbe Zeitfenster. Wächst D
// (größerer Block als je zuvor), springt das Fenster einmal zurück; dieser
// Block bleibt still, weil die Leser-Untergrenze nur vorwärts läuft. Ein Fenster, das der Schreiber nicht lückenlos
// geschrieben hat (Synth nicht gezogen, Zeitstempel ungültig, Block
// verworfen), ist Stille, nie veraltete Daten.
//
// Atomare Zellen je Spur (`HarmonyAtomics`, Acquire/Release):
//   writtenEnd      Ende des zuletzt veröffentlichten Blocks (Schreiber)
//   contiguousSince Beginn des lückenlosen Abschnitts bis writtenEnd (Schreiber)
//   readerFloor     älteste Zeit, die der Leser noch lesen kann (Leser)
// Der Schreiber überschreibt nie Slots ab `readerFloor` (sonst verwirft er
// den Block und beginnt einen neuen Abschnitt) — der Leser liest also nie
// einen Slot, der gerade beschrieben wird.
//
// Weder Schreiber noch Leser allozieren oder sperren; alle Puffer entstehen in
// `init`.

final class SpaceSendBus: @unchecked Sendable {
    // @unchecked Sendable: jede Spur ist SPSC (siehe oben); geteilter Zustand
    // liegt nur in deren atomaren Zellen.

    /// Obergrenze der Blockgröße (gleich dem `maximumFrameCount` des
    /// Offline-Harness, weit über realen IO-Puffern). Größere Blöcke tragen
    /// keinen Send (Stille).
    static let frameCapacity = 4096

    let capacity: Int
    let lanes: [Lane]

    // Nur Leser:
    private var readDelay: Int64 = 0            // D, wächst monoton
    private var readFloor: Int64 = Int64.min    // läuft vorwärts, je Zeitbasis
    private var lastReadTime: Int64?
    private var lastReadEpoch: Int64 = 0

    /// Epoche, die der Leser gerade liest (Leser schreibt, Schreiber lesen).
    private let readerEpochCell: UnsafeMutablePointer<Int64>

    init(laneCount: Int = 1, capacity: Int = SpaceSendBus.frameCapacity) {
        self.capacity = max(1, capacity)
        let cell = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
        cell.initialize(to: 0)
        readerEpochCell = cell
        self.lanes = (0..<max(1, laneCount)).map { _ in Lane(blockCapacity: max(1, capacity), readerEpoch: cell) }
    }

    deinit { readerEpochCell.deallocate() }

    func lane(_ index: Int) -> Lane { lanes[index] }

    /// Leser: summiert für den Block [sampleTime, sampleTime+frameCount) das
    /// Fenster um D früher aus allen Spuren. `sampleTime == nil` (ungültiger
    /// Zeitstempel) → Stille.
    func drain(into destination: UnsafeMutablePointer<Float>, frameCount: Int, sampleTime: Int64?,
               epoch: Int64 = 0) {
        guard frameCount > 0 else { return }
        for frame in 0..<frameCount { destination[frame] = 0 }
        // Epoche bestätigen, BEVOR gelesen wird: ein Schreiber beginnt einen
        // Abschnitt einer neuen Epoche erst, wenn der Leser in ihr liest —
        // dann ist jeder Lesevorgang der alten Epoche abgeschlossen (ein
        // Leser), und keine Slots werden unter einem Kopiervorgang überschrieben.
        he_atomic_store_release(readerEpochCell, epoch)
        guard frameCount <= capacity, let t = sampleTime,
              epoch != AudioClockPublisher.unknownEpoch else { return }
        // Zeit läuft rückwärts (Neustart der Engine, neue Epoche): neue
        // Zeitbasis, die Untergrenze der alten gilt nicht mehr. Altes
        // Material schützt die Spur selbst (Abschnittsbeginn `since`).
        if let last = lastReadTime, t < last { readFloor = Int64.min }
        if epoch != lastReadEpoch { readFloor = Int64.min; lastReadEpoch = epoch }
        lastReadTime = t
        readDelay = max(readDelay, Int64(frameCount))
        let windowStart = t - readDelay
        // Bereits freigegebenes Material kann überschrieben sein → Stille.
        guard windowStart >= readFloor else { return }
        readFloor = windowStart
        for i in 0..<lanes.count {
            lanes[i].readAdding(into: destination, from: windowStart, frameCount: frameCount, epoch: epoch)
        }
    }

    // MARK: – Lane

    final class Lane: @unchecked Sendable {
        let blockCapacity: Int
        private let ringCapacity: Int
        private let staging: UnsafeMutablePointer<Float>
        private let ring: UnsafeMutablePointer<Float>
        private let readScratch: UnsafeMutablePointer<Float>   // nur Leser
        // [0] writtenEnd, [1] contiguousSince, [2] readerFloor, [3] sectionEpoch
        private let cells: UnsafeMutablePointer<Int64>

        // Nur Schreiber:
        private var blockStart: Int64? = nil
        private var stagedFrames = 0
        private var lastEnd: Int64? = nil
        private var blockEpoch: Int64 = 0
        private var lastEpoch: Int64 = 0
        /// Verworfene Blöcke (Leser hinkt mehr als den Ring hinterher).
        private(set) var droppedBlocks = 0

        private let readerEpoch: UnsafeMutablePointer<Int64>

        init(blockCapacity: Int, readerEpoch: UnsafeMutablePointer<Int64>) {
            self.readerEpoch = readerEpoch
            self.blockCapacity = blockCapacity
            self.ringCapacity = blockCapacity * 8
            staging = .allocate(capacity: blockCapacity)
            staging.initialize(repeating: 0, count: blockCapacity)
            ring = .allocate(capacity: ringCapacity)
            ring.initialize(repeating: 0, count: ringCapacity)
            readScratch = .allocate(capacity: blockCapacity)
            readScratch.initialize(repeating: 0, count: blockCapacity)
            cells = .allocate(capacity: 4)
            cells.initialize(repeating: 0, count: 4)
            he_atomic_store_relaxed(cells + 1, Int64.max)   // noch nichts geschrieben
        }

        deinit {
            staging.deinitialize(count: blockCapacity); staging.deallocate()
            ring.deinitialize(count: ringCapacity); ring.deallocate()
            readScratch.deinitialize(count: blockCapacity); readScratch.deallocate()
            cells.deinitialize(count: 4); cells.deallocate()
        }

        private var endCell:   UnsafeMutablePointer<Int64> { cells }
        private var sinceCell: UnsafeMutablePointer<Int64> { cells + 1 }
        private var floorCell: UnsafeMutablePointer<Int64> { cells + 2 }
        private var epochCell: UnsafeMutablePointer<Int64> { cells + 3 }

        private func slot(_ time: Int64) -> Int {
            Int(((time % Int64(ringCapacity)) + Int64(ringCapacity)) % Int64(ringCapacity))
        }

        // MARK: Schreiber (Rendercallback des eigenen SynthNode)

        /// Beginnt den Block an der Render-Sampelzeit. `nil` (ungültiger
        /// Zeitstempel) → dieser Block trägt keinen Send.
        /// `epoch`: Zeitbasis dieses Blocks (R8-2b); ein Wechsel beginnt
        /// einen neuen Abschnitt, den der Leser nur in derselben Epoche liest.
        func beginBlock(sampleTime: Int64?, frameCount: Int, epoch: Int64 = 0) {
            blockEpoch = epoch
            guard let t = sampleTime, frameCount > 0, frameCount <= blockCapacity else {
                blockStart = nil
                stagedFrames = 0
                return
            }
            blockStart = t
            stagedFrames = frameCount
            for f in 0..<frameCount { staging[f] = 0 }
        }

        /// Addiert eine Stimme (Mittelwert L/R, linear gerampter Pegel) ab
        /// `offset` im Block — Teilblöcke zwischen geplanten Ereignissen
        /// (R8-2b) landen an ihrer Sampleposition.
        func accumulate(left: UnsafePointer<Float>,
                        right: UnsafePointer<Float>,
                        gainStart: Float,
                        gainEnd: Float,
                        frameCount: Int,
                        offset: Int = 0) {
            guard blockStart != nil, frameCount > 0, offset >= 0,
                  offset + frameCount <= stagedFrames else { return }
            guard gainStart.isFinite, gainEnd.isFinite else { return }
            let step = (gainEnd - gainStart) / Float(frameCount)
            var gain = gainStart
            let target = staging + offset
            for frame in 0..<frameCount {
                target[frame] += (left[frame] + right[frame]) * 0.5 * gain
                gain += step
            }
        }

        /// Veröffentlicht den Block an seiner Zeitposition.
        func commit() {
            guard let t = blockStart, stagedFrames > 0 else {
                lastEnd = nil          // Lücke: nächster Block beginnt neu
                return
            }
            let n = Int64(stagedFrames)
            blockStart = nil
            stagedFrames = 0

            // Nie Slots überschreiben, die der Leser noch lesen kann.
            let floor = he_atomic_load_acquire(floorCell)
            guard t + n - floor <= Int64(ringCapacity) else {
                droppedBlocks += 1
                lastEnd = nil
                return
            }
            if lastEpoch != blockEpoch && he_atomic_load_acquire(readerEpoch) != blockEpoch {
                // Leser noch in der alten Epoche: nichts überschreiben,
                // nächster Block versucht es erneut.
                droppedBlocks += 1
                lastEnd = nil
                return
            }
            if lastEnd != t || lastEpoch != blockEpoch {
                // Neuer Abschnitt. Reihenfolge: erst ungültig (Ende, Beginn),
                // dann Epoche, dann Beginn — ein Leser, der den neuen Beginn
                // sieht, sieht auch das ungültige Ende (Acquire/Release) und
                // liest nie alte Slots als neu (Codex-Nachprüfung 3).
                he_atomic_store_release(endCell, Int64.min)
                he_atomic_store_release(sinceCell, Int64.max)
                he_atomic_store_release(epochCell, blockEpoch)
                he_atomic_store_release(sinceCell, t)
                lastEpoch = blockEpoch
            }
            for f in 0..<Int(n) { ring[slot(t + Int64(f))] = staging[f] }
            he_atomic_store_release(endCell, t + n)
            lastEnd = t + n
        }

        // MARK: Leser (Rendercallback des DeepSpaceReturnNode)

        /// Liest nur, wenn Abschnitt und Epoche vor und nach dem Kopieren
        /// dieselben sind (sonst Stille für diesen Block). Ladereihenfolge:
        /// Beginn vor Ende (siehe `commit`).
        fileprivate func readAdding(into destination: UnsafeMutablePointer<Float>,
                                    from windowStart: Int64, frameCount: Int, epoch: Int64 = 0) {
            // Erst die Untergrenze melden, dann prüfen: ein Schreiber, der die
            // alte Grenze gelesen hat, ist nur strenger.
            he_atomic_store_release(floorCell, windowStart)
            let since = he_atomic_load_acquire(sinceCell)
            let sectionEpoch = he_atomic_load_acquire(epochCell)
            let end   = he_atomic_load_acquire(endCell)
            let windowEnd = windowStart + Int64(frameCount)
            guard sectionEpoch == epoch, windowStart >= since, windowEnd <= end else { return }   // Lücke → Stille
            guard frameCount <= blockCapacity else { return }
            for f in 0..<frameCount { readScratch[f] = ring[slot(windowStart + Int64(f))] }
            guard he_atomic_load_acquire(sinceCell) == since,
                  he_atomic_load_acquire(epochCell) == sectionEpoch else { return }   // Abschnitt wechselte
            for f in 0..<frameCount { destination[f] += readScratch[f] }
        }
    }
}
