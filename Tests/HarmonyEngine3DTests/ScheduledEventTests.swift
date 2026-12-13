import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – Sampelgenaue Ereignisse im SynthNode (R8-2b)
//
// Nachweis: Ein geplantes Ereignis (Fälligkeit = Sample S) klingt bitgleich
// zum bisherigen Verfahren, bei dem der Prüfstand den Render genau bei S
// teilt — für mehrere Blockgrößen und Lagen (Blockgrenze, mitten, letztes
// Sample), trocken und mit Raum-Send.

final class ScheduledEventTests: XCTestCase {

    private let sr = 48_000.0

    private func atmospheric() -> SynthParams {
        var p = SynthParams.defaults
        p.voiceEngine = .atmospheric
        p.spaceSend = 0.6
        return p
    }

    private func compare(_ events: [OfflineSynthEvent], total: Int, block: AVAudioFrameCount,
                         params: SynthParams = .defaults, send: Bool = false,
                         file: StaticString = #filePath, line: UInt = #line) throws {
        let reference = try OfflineSynthHarness.render(sampleRate: sr, totalFrames: total, params: params,
                                                       events: events, maximumFrameCount: block,
                                                       withSpaceSend: send)
        var late = -1, rejected = -1
        let scheduled = try OfflineSynthHarness.render(sampleRate: sr, totalFrames: total, params: params,
                                                       events: events, maximumFrameCount: block,
                                                       withSpaceSend: send, scheduled: true,
                                                       inspect: { late = $0.schedule.lateEvents; rejected = $0.schedule.rejectedStarts })
        XCTAssertEqual(late, 0, "nichts verspätet", file: file, line: line)
        XCTAssertEqual(rejected, 0, file: file, line: line)
        XCTAssertEqual(scheduled.left.count, reference.left.count, file: file, line: line)
        let firstDiff = zip(scheduled.left, reference.left).enumerated().first { $0.element.0 != $0.element.1 }?.offset
        XCTAssertNil(firstDiff, "erste Abweichung bei Sample \(firstDiff ?? -1) (Block \(block))", file: file, line: line)
        XCTAssertEqual(scheduled.right, reference.right, file: file, line: line)
        XCTAssertGreaterThan(scheduled.left.map(abs).max() ?? 0, 0.001, "es klingt", file: file, line: line)
    }

    func test_scheduledOn_isBitIdenticalToSplitRender_forBlockSizesAndPositions() throws {
        for block: AVAudioFrameCount in [64, 512, 1024] {
            let b = Int(block)
            for at in [b, b + b / 2 + 3, 2 * b - 1, 1] {
                try compare([.noteOn(atFrame: at, note: 60), .noteOff(atFrame: at + 3 * b + 17, note: 60)],
                            total: 8 * b + 4_000, block: block)
            }
        }
    }

    func test_chordWithReStrikeAtSameSample_keepsOffBeforeOn() throws {
        // Off vor Neuanschlag derselben Taste am selben Sample (stabile Reihenfolge).
        try compare([.noteOn(atFrame: 100, note: 60), .noteOn(atFrame: 100, note: 64),
                     .noteOff(atFrame: 700, note: 60), .noteOn(atFrame: 700, note: 60),
                     .noteOff(atFrame: 1_500, note: 60), .noteOff(atFrame: 1_500, note: 64)],
                    total: 6_000, block: 512)
    }

    func test_atmosphericWithSpaceSend_isBitIdenticalIncludingTheRoom() throws {
        try compare([.noteOn(atFrame: 300, note: 57), .noteOn(atFrame: 777, note: 64),
                     .noteOff(atFrame: 2_000, note: 57), .noteOff(atFrame: 2_500, note: 64)],
                    total: 24_000, block: 512, params: atmospheric(), send: true)
    }

    // MARK: Lösematrix (Ereignisse in Ring-Reihenfolge)

    private func scheduledRender(_ events: [OfflineSynthEvent], total: Int, capacity: Int = EventSchedule.defaultCapacity,
                                 inspect: @escaping (SynthNode) -> Void = { _ in }) throws -> [Float] {
        try OfflineSynthHarness.render(sampleRate: sr, totalFrames: total, events: events,
                                       maximumFrameCount: 512, scheduled: true, scheduleCapacity: capacity,
                                       inspect: inspect).left
    }

    private func peak(_ x: [Float], _ r: Range<Int>) -> Float { x[r].map(abs).max() ?? 0 }

    /// Loslassen vor Fälligkeit: der ausstehende Anschlag entfällt.
    func test_immediateOffBeforeDue_cancelsThePendingStart() throws {
        var cancelled = 0
        // Off wird bei Frame 2 000 (nach dem ersten Block) eingeschoben; der
        // Start liegt dann schon in der Warteliste.
        let out = try scheduledRender([.noteOn(atFrame: 5_000, note: 60), .init(atFrame: 2_048, kind: .noteOffNow(note: 60))],
                                      total: 20_000, inspect: { cancelled = $0.schedule.cancelledStarts })
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(peak(out, 0..<20_000), 0, "nie angeschlagen")
    }

    /// Notaus mit geplanten Starts: danach klingt nichts.
    func test_panic_dropsScheduledStarts() throws {
        // Notaus bei Frame 4 096: die Starts bei 9 000 und 12 000 liegen schon in der
        // Warteliste (die Note bei 100 klingt bereits und wird gelöst).
        var remaining = -1
        let out = try scheduledRender([.noteOn(atFrame: 100, note: 60), .noteOn(atFrame: 9_000, note: 67),
                                       .noteOn(atFrame: 12_000, note: 71), .allNotesOff(atFrame: 4_096)],
                                      total: 60_000, inspect: { remaining = $0.schedule.count })
        XCTAssertGreaterThan(peak(out, 100..<4_096), 0, "erste Note klang")
        XCTAssertEqual(remaining, 0)
        XCTAssertLessThan(peak(out, 40_000..<60_000), 1e-6, "nach Release still — kein geplanter Start nach dem Notaus")
    }

    /// Volle Warteliste: ein weiterer Start wird abgelehnt; ein Off, das nicht
    /// mehr hineinpasst, wirkt sofort und storniert den ausstehenden Start
    /// seines Anschlags — es läuft nie vor seinem On, und dieses bleibt nicht offen.
    func test_fullSchedule_rejectsStart_andForcedOffCancelsItsPendingStarts() throws {
        let cap = 16   // kleiner als der Ring (256), damit die Liste im ersten Block voll wird
        var events: [OfflineSynthEvent] = []
        for i in 0..<cap { events.append(.noteOn(atFrame: 20_000 + i, note: UInt8(40 + i % 5))) }
        events.append(.noteOn(atFrame: 30_000, note: 90))     // voll → abgelehnt
        events.append(.noteOff(atFrame: 31_000, note: 40))    // voll → sofort + Storno der 40er
        var rejected = 0, forced = 0, cancelled = 0, remaining = 0
        _ = try scheduledRender(events, total: 60_000, capacity: cap, inspect: {
            rejected = $0.schedule.rejectedStarts; forced = $0.schedule.forcedOffs
            cancelled = $0.schedule.cancelledStarts; remaining = $0.schedule.count
        })
        XCTAssertEqual(rejected, 1)
        XCTAssertEqual(forced, 1)
        // Seit der Codex-Nachprüfung: nur der Start des eigenen Anschlags
        // (Prüfstand: Off trägt die ID des letzten Ons von Note 40, Index 15) —
        // ältere Off-IDs dürfen jüngere Anschläge nicht treffen.
        XCTAssertEqual(cancelled, 1, "nur der Start desselben Anschlags")
        XCTAssertEqual(remaining, 0, "Rest wurde fällig und angewandt")
    }

    /// Arbeitslimit: mehr fällige Zeitpunkte in einem Block als Teilblöcke
    /// erlaubt — der Rest wirkt im nächsten Block (verspätet gezählt, nie
    /// früher), keiner geht verloren, Liste danach leer.
    func test_moreEventsThanSubBlockLimit_inOneBlock_areAllApplied() throws {
        let n = SynthNode.maxSubBlocksPerCallback + 20
        var events: [OfflineSynthEvent] = []
        for i in 0..<n { events.append(.noteOn(atFrame: 1_024 + i * 4, note: UInt8(30 + i % 60))) }
        for i in 0..<n { events.append(.noteOff(atFrame: 1_024 + n * 4 + i, note: UInt8(30 + i % 60))) }
        var late = 0, remaining = -1
        let out = try OfflineSynthHarness.render(sampleRate: sr, totalFrames: 100_000, events: events,
                                                 maximumFrameCount: 1_024, scheduled: true,
                                                 inspect: { late = $0.schedule.lateEvents; remaining = $0.schedule.count })
        XCTAssertGreaterThan(late, 0, "Limit griff")
        XCTAssertEqual(remaining, 0)
        XCTAssertLessThan(out.left[80_000..<100_000].map(abs).max() ?? 0, 1e-6, "alle gelöst")
    }

    /// Fällig genau am Blockanfang: pünktlich, nicht verspätet.
    func test_dueAtBlockStart_isOnTime() throws {
        var late = -1
        let out = try OfflineSynthHarness.render(sampleRate: sr, totalFrames: 4_000,
                                                 events: [.noteOn(atFrame: 0, note: 60)],
                                                 maximumFrameCount: 512, scheduled: true,
                                                 inspect: { late = $0.schedule.lateEvents })
        XCTAssertEqual(late, 0)
        XCTAssertGreaterThan(peak(out.left, 0..<4_000), 0)
    }
}
