import XCTest
@testable import HarmonyEngine3D

// MARK: – Parameter bei vollem Ring (Codex-Review R8-UI-4, P2)
//
// Projekt öffnen: Panic (Schnittmarke) und gleich danach der neue Klang.
// Ist der Ring noch voll, darf der Parameterstand weder verloren gehen noch
// von einem späteren On überholt werden.

final class PendingParamsTests: XCTestCase {

    private func params(cutoff: Float) -> SynthParams {
        var p = SynthParams(); p.filterCutoff = cutoff; return p
    }

    private func drainAll(_ q: NoteEventQueue) -> [String] {
        var out: [String] = []
        q.drainBatch { step in
            switch step {
            case .cut: out.append("cut")
            case .event(let e):
                switch e.kind {
                case .paramUpdate: out.append("param \(e.params.filterCutoff)")
                case .noteOn: out.append("on \(e.note)")
                default: out.append("\(e.kind)")
                }
            }
        }
        return out
    }

    func test_fullRing_cutThenParams_paramsArriveBeforeNextOn() {
        let q = NoteEventQueue()
        for i in 0..<NoteEventQueue.capacity { q.push(NoteEvent(kind: .noteOn, note: UInt8(i % 128), velocity: 90)) }
        q.requestCut()                                                   // Panic
        XCTAssertFalse(q.push(NoteEvent(kind: .paramUpdate, note: 0, velocity: 0, params: params(cutoff: 0.1))))
        XCTAssertFalse(q.push(NoteEvent(kind: .paramUpdate, note: 0, velocity: 0, params: params(cutoff: 0.7))),
                       "Ring noch voll")
        XCTAssertNotNil(q.pendingParams)
        let first = drainAll(q)                                          // Render leert den Ring
        XCTAssertEqual(first, ["cut"], "alte Ons vor dem Schnitt verworfen")
        XCTAssertTrue(q.push(NoteEvent(kind: .noteOn, note: 64, velocity: 90)))
        XCTAssertEqual(drainAll(q), ["param 0.7", "on 64"], "neuester Stand vor dem neuen On")
        XCTAssertNil(q.pendingParams)
    }

    func test_pendingParams_blockOvertakingOn_whileStillFull() {
        let q = NoteEventQueue()
        for i in 0..<NoteEventQueue.capacity { q.push(NoteEvent(kind: .noteOn, note: UInt8(i % 128), velocity: 90)) }
        q.push(NoteEvent(kind: .paramUpdate, note: 0, velocity: 0, params: params(cutoff: 0.3)))
        // Ein Slot wird frei: der wartende Stand nimmt ihn, das On passt nicht mehr.
        _ = q.pop()
        XCTAssertFalse(q.push(NoteEvent(kind: .noteOn, note: 70, velocity: 90)))
        XCTAssertNil(q.pendingParams, "Parameter haben den freien Slot")
    }

    func test_flushWithoutEvent_delivers() {
        let q = NoteEventQueue()
        for i in 0..<NoteEventQueue.capacity { q.push(NoteEvent(kind: .noteOn, note: UInt8(i % 128), velocity: 90)) }
        q.push(NoteEvent(kind: .paramUpdate, note: 0, velocity: 0, params: params(cutoff: 0.5)))
        XCTAssertFalse(q.flushPendingParams())
        _ = drainAll(q)
        XCTAssertTrue(q.flushPendingParams())
        XCTAssertEqual(drainAll(q), ["param 0.5"])
    }
}
