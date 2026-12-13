import XCTest
@testable import HarmonyEngine3D

// MARK: – NoteEventQueueTests
//
// Ringpuffer-Vertrag (R8-0c): FIFO über die Ringgrenze, atomare Zähler unter
// echter Nebenläufigkeit (TSan), Schnittmarke als zustellbarer Notaus,
// Hochstufen eines Off ohne Platz zum Schnitt. Der Synth selbst ist in
// `NoteEventQueueProductTests` über den echten Renderpfad geprüft.

private extension NoteEventQueue.Step {
    var event: NoteEvent? {
        if case let .event(e) = self { return e }
        return nil
    }
    var isCut: Bool {
        if case .cut = self { return true }
        return false
    }
}

final class NoteEventQueueTests: XCTestCase {

    private func event(_ kind: NoteEvent.Kind, note: UInt8 = 0) -> NoteEvent {
        NoteEvent(kind: kind, note: note, velocity: 64)
    }

    func test_pushPop_preservesFIFOOrder() {
        let queue = NoteEventQueue()
        XCTAssertTrue(queue.push(event(.noteOn, note: 60)))
        XCTAssertTrue(queue.push(event(.noteOn, note: 62)))
        XCTAssertTrue(queue.push(event(.noteOff, note: 60)))

        XCTAssertEqual(queue.pop()?.event?.kind, .noteOn)
        XCTAssertEqual(queue.pop()?.event?.note, 62)
        XCTAssertEqual(queue.pop()?.event?.kind, .noteOff)
        XCTAssertNil(queue.pop())
    }

    func test_pop_onEmptyQueue_returnsNil() {
        XCTAssertNil(NoteEventQueue().pop())
    }

    func test_overflow_dropsNoteOnButCountsIt() {
        let queue = NoteEventQueue()
        var pushed = 0
        while queue.push(event(.noteOn, note: UInt8(pushed % 128))) { pushed += 1 }
        XCTAssertEqual(pushed, NoteEventQueue.capacity, "volle Kapazität nutzbar")
        XCTAssertEqual(queue.droppedEventCount, 1)
        XCTAssertEqual(queue.overflowCutCount, 0, "ein verworfenes On ist kein Schnitt")
    }

    func test_wrapAround_preservesFIFOOrderAcrossRingBoundary() {
        let queue = NoteEventQueue()
        for _ in 0..<(NoteEventQueue.capacity - 1) { queue.push(event(.noteOn)) }
        for _ in 0..<(NoteEventQueue.capacity - 1) { _ = queue.pop() }
        XCTAssertNil(queue.pop())

        XCTAssertTrue(queue.push(event(.noteOn, note: 10)))
        XCTAssertTrue(queue.push(event(.noteOn, note: 20)))
        XCTAssertTrue(queue.push(event(.noteOff, note: 10)))
        XCTAssertEqual(queue.pop()?.event?.note, 10)
        XCTAssertEqual(queue.pop()?.event?.note, 20)
        XCTAssertEqual(queue.pop()?.event?.kind, .noteOff)
        XCTAssertNil(queue.pop())
    }

    func test_paramUpdateEvent_carriesParams() {
        let queue = NoteEventQueue()
        var params = SynthParams.defaults
        params.filterCutoff = 0.42
        XCTAssertTrue(queue.push(NoteEvent(kind: .paramUpdate, note: 0, velocity: 0, params: params)))
        let popped = queue.pop()?.event
        XCTAssertEqual(popped?.kind, .paramUpdate)
        XCTAssertEqual(popped?.params.filterCutoff, 0.42)
    }

    // MARK: – Schnittmarke

    /// Ereignisse vor dem Schnitt: Noten übersprungen, Parameter angewandt;
    /// danach `.cut`; Ereignisse nach dem Schnitt normal.
    func test_cut_skipsNotesBeforeItKeepsParamsAndAfterEvents() {
        let queue = NoteEventQueue()
        var params = SynthParams.defaults
        params.sustain = 0.33
        queue.push(event(.noteOn, note: 60))
        queue.push(NoteEvent(kind: .paramUpdate, note: 0, velocity: 0, params: params))
        queue.push(event(.noteOff, note: 60))
        queue.push(event(.noteOn, note: 64))
        queue.requestCut()
        queue.push(event(.noteOn, note: 67))

        XCTAssertEqual(queue.pop()?.event?.params.sustain, 0.33)
        XCTAssertEqual(queue.pop()?.isCut, true)
        XCTAssertEqual(queue.pop()?.event?.note, 67)
        XCTAssertNil(queue.pop())
    }

    func test_allOff_neverOccupiesTheRingAndSurvivesAFullRing() {
        let queue = NoteEventQueue()
        while queue.push(event(.noteOn, note: 60)) {}
        XCTAssertTrue(queue.push(event(.allOff)), "All-Off wird immer angenommen")

        var steps = 0
        var sawCut = false
        while let step = queue.pop() {
            steps += 1
            if step.isCut { sawCut = true }
            XCTAssertNil(step.event, "keine Note vor dem Schnitt darf durchkommen")
        }
        XCTAssertTrue(sawCut)
        XCTAssertEqual(steps, 1)
    }

    func test_noteOffWithoutRoom_isDeliveredAsCut() {
        let queue = NoteEventQueue()
        while queue.push(event(.noteOn, note: 60)) {}
        XCTAssertFalse(queue.push(event(.noteOff, note: 60)))
        XCTAssertEqual(queue.overflowCutCount, 1)

        var sawCut = false
        while let step = queue.pop() { if step.isCut { sawCut = true } }
        XCTAssertTrue(sawCut, "das Off kommt als Kanal-Schnitt an — keine hängende Note")
    }

    func test_severalCutsBeforeTheConsumerRuns_collapseIntoOne() {
        let queue = NoteEventQueue()
        queue.push(event(.noteOn, note: 60))
        queue.requestCut()
        queue.push(event(.noteOn, note: 62))
        queue.requestCut()

        XCTAssertEqual(queue.pop()?.isCut, true)
        XCTAssertNil(queue.pop())
    }

    /// Codex-Review R8-0: Panic und ein danach eingereihtes On fallen genau
    /// zwischen die beiden Ladevorgänge des Consumers. Das On gehört hinter
    /// den Schnitt — es darf nicht vor `.cut` durchlaufen (sonst schnitte der
    /// Notaus eine Note ab, die das Notenbuch weiter als gehalten führt).
    func test_cutAndLaterNoteOnBetweenConsumerLoads_keepOrder() {
        let queue = NoteEventQueue()
        queue.push(event(.noteOn, note: 60))
        XCTAssertEqual(queue.pop()?.event?.note, 60)

        NoteEventQueue.testHookBetweenLoads = {
            NoteEventQueue.testHookBetweenLoads = nil
            queue.requestCut()
            queue.push(NoteEvent(kind: .noteOn, note: 67, velocity: 64))
        }
        defer { NoteEventQueue.testHookBetweenLoads = nil }

        var steps: [String] = []
        while let step = queue.pop() {
            steps.append(step.isCut ? "cut" : "on \(step.event!.note)")
        }
        XCTAssertEqual(steps, ["cut", "on 67"])
    }

    /// Arbeit je Render-Block ist begrenzt, auch wenn der Producer während
    /// des Abarbeitens nachfüllt.
    func test_drainBatch_boundsWorkWhileTheProducerRefills() {
        let queue = NoteEventQueue()
        for _ in 0..<10 { queue.push(event(.noteOn, note: 1)) }
        var handled = 0
        queue.drainBatch { _ in
            handled += 1
            queue.push(NoteEvent(kind: .noteOn, note: 2, velocity: 1))   // laufendes Nachfüllen
        }
        XCTAssertEqual(handled, 10, "nur der beim Blockanfang sichtbare Ausschnitt")
        XCTAssertEqual(queue.pendingCount, 10)
    }

    // MARK: – Nebenläufigkeit (unter TSan aussagekräftig)

    /// Producer- und Consumer-Thread gleichzeitig, mit Schnitten. Modell der
    /// Stimmen beim Consumer: nach dem letzten Schnitt klingt nur, was danach
    /// angeschlagen und nicht gelöst wurde; FIFO bleibt erhalten.
    func test_concurrentProducerConsumer_keepsOrderAndCuts() {
        let queue = NoteEventQueue()
        let total = 200_000
        let producerDone = DispatchSemaphore(value: 0)

        Thread {
            var seq: UInt8 = 0
            for i in 0..<total {
                if i % 5000 == 4999 {
                    queue.requestCut()
                } else {
                    while !queue.push(NoteEvent(kind: .noteOn, note: seq & 0x7F, velocity: 1)) {}
                    seq &+= 1
                }
            }
            queue.requestCut()
            producerDone.signal()
        }.start()

        var last: Int? = nil
        var orderBroken = 0
        var cuts = 0
        var finished = false
        while !finished {
            if producerDone.wait(timeout: .now()) == .success { finished = true }
            while let step = queue.pop() {
                switch step {
                case .cut:
                    cuts += 1
                    last = nil
                case .event(let e):
                    let n = Int(e.note)
                    if let l = last, n != (l + 1) & 0x7F { orderBroken += 1 }
                    last = n
                }
            }
        }
        XCTAssertEqual(orderBroken, 0, "Lücken nur durch Schnitte, nie durch Umordnung")
        XCTAssertGreaterThan(cuts, 0)
        XCTAssertNil(queue.pop(), "letzter Schnitt verarbeitet, nichts übrig")
    }
}

// MARK: – Produktpfad: echter SynthNode-Rendercallback

/// Überlauf im echten Renderpfad (`OfflineSynthHarness`, echter
/// `SynthNode`/`AVAudioSourceNode`): alle Ereignisse an Frame 0, ohne dass
/// dazwischen gerendert wird — der Ring läuft voll wie bei einem hängenden
/// Audio-Thread. Vorher (64 Slots, Off/All-Off verworfen) klang die Note
/// danach weiter.
final class NoteEventQueueProductTests: XCTestCase {

    private func tailPeak(_ r: OfflineRenderResult, lastFrames: Int) -> Float {
        r.left.suffix(lastFrames).map(abs).max() ?? 0
    }

    func test_noteOffAfterFullRing_stillSilencesTheSynth() throws {
        var events: [OfflineSynthEvent] = []
        for _ in 0..<(NoteEventQueue.capacity + 20) { events.append(.noteOn(atFrame: 0, note: 60)) }
        events.append(.noteOff(atFrame: 0, note: 60))
        let r = try OfflineSynthHarness.render(sampleRate: 48_000, totalFrames: 48_000, events: events)
        XCTAssertLessThan(tailPeak(r, lastFrames: 4_800), 1e-4, "Note hängt nach Off bei vollem Ring")
    }

    func test_allNotesOffAfterFullRing_stillSilencesTheSynth() throws {
        var events: [OfflineSynthEvent] = []
        for i in 0..<(NoteEventQueue.capacity + 20) {
            events.append(.noteOn(atFrame: 0, note: UInt8(48 + i % 24)))
        }
        events.append(.allNotesOff(atFrame: 0))
        let r = try OfflineSynthHarness.render(sampleRate: 48_000, totalFrames: 48_000, events: events)
        XCTAssertLessThan(tailPeak(r, lastFrames: 4_800), 1e-4, "Panic verloren bei vollem Ring")
    }

    func test_notesAfterTheCutStillSound() throws {
        let events: [OfflineSynthEvent] = [
            .noteOn(atFrame: 0, note: 60),
            .allNotesOff(atFrame: 0),
            .noteOn(atFrame: 0, note: 67)
        ]
        let r = try OfflineSynthHarness.render(sampleRate: 48_000, totalFrames: 24_000, events: events)
        XCTAssertGreaterThan(tailPeak(r, lastFrames: 2_400), 1e-3, "Note nach dem Schnitt muss klingen")
    }
}
