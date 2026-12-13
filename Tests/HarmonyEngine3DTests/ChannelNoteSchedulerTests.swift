import XCTest
@testable import HarmonyEngine3D

// MARK: – R8-3d Zeitkern: exakter Modus (Instrument-AU), Codex 075da8f P2

final class ChannelNoteSchedulerTests: XCTestCase {

    final class RecordingSink: ChannelNoteSink {
        var events: [(kind: NoteEvent.Kind, note: UInt8, offset: Int)] = []
        var offset = 0
        func apply(_ e: NoteEvent) { events.append((e.kind, e.note, offset)) }
        func allNotesOff() { events.append((.allOff, 0, offset)) }
    }

    private func core(exact: Bool) -> (ChannelNoteScheduler, NoteEventQueue) {
        let q = NoteEventQueue()
        let c = ChannelNoteScheduler(queue: q, schedule: EventSchedule(), strikes: StrikeTable(),
                                     clock: nil, publishesClock: false, sampleRate: 48_000,
                                     gapOut: RenderSampleProbe(), epochOut: RenderSampleProbe(),
                                     maxSubBlocks: SynthNode.maxSubBlocksPerCallback,
                                     coarseStep: SynthNode.coarseStepAfterLimit, exact: exact)
        return (c, q)
    }

    /// Ein Block wie im Instrument-Beobachter: Offsets aus `nextStop`.
    private func block(_ c: ChannelNoteScheduler, _ sink: RecordingSink, start: Int64, frames: Int) {
        sink.offset = 0
        c.beginEpoch(sampleTime: start, hostTime: nil, frameCount: frames, sink: sink)
        c.drain(sink: sink)
        var cursor = 0
        while let k = c.nextStop(cursor: cursor) {
            if c.exact { XCTAssertLessThan(k, frames, "Offset im Block (exakt)") }
            cursor = k
            sink.offset = k
            c.applyDue(at: k, sink: sink)
        }
    }

    /// Dichter Block: 70 verschiedene Stellen + On bei 511 (Block 512) —
    /// exakt jede an ihrem Offset; Gegenstück Synth-Modus rastert.
    func test_exact_denseBlock_everyOffsetExact_lastSample() {
        for exact in [true, false] {
            let (c, q) = core(exact: exact)
            let sink = RecordingSink()
            block(c, sink, start: 0, frames: 512)                          // Epoche festlegen
            let e = c.epoch
            var expected: [Int] = []
            for i in 0..<70 {
                let at = 3 + i * 7
                q.push(NoteEvent(kind: .noteOn, note: UInt8(30 + i), velocity: 90, due: 512 + Int64(at), epoch: e, strike: UInt32(i + 1)))
                expected.append(at)
            }
            q.push(NoteEvent(kind: .noteOn, note: 120, velocity: 90, due: 512 + 511, epoch: e, strike: 999))
            expected.append(511)
            sink.events.removeAll()
            block(c, sink, start: 512, frames: 512)
            let offsets = sink.events.filter { $0.kind == .noteOn }.map(\.offset)
            if exact {
                XCTAssertEqual(offsets, expected, "exakt")
            } else {
                XCTAssertNotEqual(offsets, expected, "Synth-Modus rastert nach dem Limit (Gegenstück)")
            }
            XCTAssertEqual(offsets.count, 71, "nichts liegen geblieben")
        }
    }

    /// Gleiche Stelle On/Off und Off nach Mindestdauer: Reihenfolge und Offsets.
    func test_exact_sameSpotOnOff_andHeldOff() {
        let (c, q) = core(exact: true)
        let sink = RecordingSink()
        block(c, sink, start: 0, frames: 512)
        let e = c.epoch
        q.push(NoteEvent(kind: .noteOn, note: 60, velocity: 90, due: 512 + 100, epoch: e, strike: 1))
        q.push(NoteEvent(kind: .noteOff, note: 60, velocity: 0, due: 512 + 100, epoch: e, strike: 1))
        q.push(NoteEvent(kind: .noteOn, note: 62, velocity: 90, due: 512 + 200, epoch: e, strike: 2, hold: 150))
        q.push(NoteEvent(kind: .noteOff, note: 62, velocity: 0, due: 512 + 210, epoch: e, strike: 2))
        sink.events.removeAll()
        block(c, sink, start: 512, frames: 512)
        XCTAssertEqual(sink.events.map { "\($0.kind)\($0.note)@\($0.offset)" },
                       ["noteOn60@100", "noteOff60@100", "noteOn62@200", "noteOff62@350"])
    }
}
