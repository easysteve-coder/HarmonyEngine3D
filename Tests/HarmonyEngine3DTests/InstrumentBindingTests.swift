import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – R8-3d Instrument-Bindung (Impuls-AU als Empfänger)

final class InstrumentBindingTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!

    override func tearDown() {
        InstrumentBinding.testHookBeforeEnter = nil
        InstrumentBinding.testHookAfterEnter = nil
    }

    private func instantiate() throws -> AVAudioUnit {
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let done = expectation(description: "instanz")
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; done.fulfill() }
        wait(for: [done], timeout: 5)
        return try XCTUnwrap(unit)
    }

    private func rig() throws -> (AudioEngine, InstrumentBinding, ImpulseInstrumentAU) {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let unit = try instantiate()
        let b = try XCTUnwrap(InstrumentBinding(unit: unit, clock: ae.audioClock, sampleRate: 48_000))
        b.install()
        ae.attachToMixerForTest(unit)
        return (ae, b, try XCTUnwrap(unit.auAudioUnit as? ImpulseInstrumentAU))
    }

    /// Indizes der Impulse im Gesamtstrom.
    private func render(_ ae: AudioEngine, _ n: AVAudioFrameCount, times: Int, from start: inout Int64) throws -> [Int64] {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var hits: [Int64] = []
        for _ in 0..<times {
            XCTAssertEqual(try ae.renderOfflineForTest(frames: n, into: buffer), .success)
            let p = buffer.floatChannelData![0]
            for i in 0..<Int(buffer.frameLength) where p[i] > 0.5 { hits.append(start + Int64(i)) }
            start += Int64(buffer.frameLength)
        }
        return hits
    }

    /// B1: geplante Noten über Ring und Zeitkern — jedes On an seinem Sample,
    /// auch dicht (70 Stellen + letztes Sample des Blocks).
    func test_scheduledNotes_exactSamples_denseBlock() throws {
        let (ae, b, _) = try rig()
        var pos: Int64 = 0
        _ = try render(ae, 512, times: 4, from: &pos)
        let e = try XCTUnwrap(b.epochProbe.value)
        var expected: [Int64] = []
        for i in 0..<70 {
            let at = pos + 3 + Int64(i * 7)
            b.noteOn(note: UInt8(30 + i), velocity: 100, due: at, epoch: e, strike: UInt32(i + 1), gap: b.currentGap)
            expected.append(at)
        }
        b.noteOn(note: 120, velocity: 100, due: pos + 511, epoch: e, strike: 999, gap: b.currentGap)
        expected.append(pos + 511)
        let hits = try render(ae, 512, times: 2, from: &pos)
        XCTAssertEqual(hits, expected)
    }

    /// B2: Schnitt-Quittung erst nach einem gerenderten Zyklus; Offs je
    /// gesendetem On + CC 123.
    func test_cutAck_onlyAfterRenderedCycle() throws {
        let (ae, b, au) = try rig()
        var pos: Int64 = 0
        _ = try render(ae, 512, times: 2, from: &pos)
        b.noteOn(note: 60, velocity: 100, strike: 1)
        b.noteOn(note: 64, velocity: 100, strike: 2)
        _ = try render(ae, 512, times: 1, from: &pos)
        XCTAssertEqual(b.soundingForTest, 2)
        let id = b.requestCut()
        XCTAssertFalse(b.isAcked(cut: id), "ohne Render keine Quittung")
        let before = au.log.count
        _ = try render(ae, 512, times: 1, from: &pos)
        XCTAssertTrue(b.isAcked(cut: id))
        XCTAssertEqual(b.soundingForTest, 0)
        XCTAssertEqual(au.log.count - before, 3, "zwei Offs + CC 123")
        let off = b.requestSoundOff()
        XCTAssertFalse(b.isAcked(soundOff: off))
        _ = try render(ae, 512, times: 1, from: &pos)
        XCTAssertTrue(b.isAcked(soundOff: off))
    }

    /// B3a: Aufruf vor dem Toreintritt angehalten, Tor geschlossen, Aufruf
    /// fortgesetzt → er sendet nichts; der Abbau wartet nicht auf ihn.
    func test_gate_lateCallAfterClose_touchesNothing() throws {
        let (ae, b, au) = try rig()
        var pos: Int64 = 0
        _ = try render(ae, 512, times: 2, from: &pos)
        b.noteOn(note: 60, velocity: 100, strike: 1)                     // läge im nächsten Block
        let atEntry = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        InstrumentBinding.testHookBeforeEnter = { atEntry.signal(); resume.wait() }
        let rendered = expectation(description: "render")
        DispatchQueue.global().async {
            let buffer = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: 4096)!
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            rendered.fulfill()
        }
        XCTAssertEqual(atEntry.wait(timeout: .now() + 5), .success)
        InstrumentBinding.testHookBeforeEnter = nil
        let closed = expectation(description: "abgebaut")
        b.close(on: DispatchQueue(label: "test.close")) { closed.fulfill() }
        wait(for: [closed], timeout: 5)                                  // kein Aufruf im Bereich
        let sent = b.sentForTest, events = au.log.count
        resume.signal()
        wait(for: [rendered], timeout: 5)
        XCTAssertEqual(b.sentForTest, sent, "verspäteter Aufruf sendet nichts")
        XCTAssertEqual(au.log.count, events)
        b.removeObserver()                                               // nach dem Render
    }

    /// B3b: Aufruf nach dem Eintritt angehalten → Abbau wartet, bis er endet.
    func test_gate_closeWaitsForRunningCall() throws {
        let (ae, b, _) = try rig()
        var pos: Int64 = 0
        _ = try render(ae, 512, times: 2, from: &pos)
        let inside = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        InstrumentBinding.testHookAfterEnter = { inside.signal(); resume.wait() }
        let rendered = expectation(description: "render")
        DispatchQueue.global().async {
            let buffer = AVAudioPCMBuffer(pcmFormat: self.format, frameCapacity: 4096)!
            _ = try? ae.renderOfflineForTest(frames: 512, into: buffer)
            rendered.fulfill()
        }
        XCTAssertEqual(inside.wait(timeout: .now() + 5), .success)
        InstrumentBinding.testHookAfterEnter = nil
        var done = false
        let q = DispatchQueue(label: "test.close")
        b.close(on: q) { done = true }
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertFalse(q.sync { done }, "Abbau wartet auf den laufenden Aufruf")
        resume.signal()
        wait(for: [rendered], timeout: 5)
        let end = Date().addingTimeInterval(2)
        while !q.sync(execute: { done }), Date() < end { Thread.sleep(forTimeInterval: 0.005) }
        XCTAssertTrue(q.sync { done })
    }
}

// MARK: – Schnitt-Wort mit Marke (Codex a85a7f3)

final class CutTagTests: XCTestCase {

    /// Position und Marke reisen gemeinsam; der Consumer liest sie beim
    /// Übernehmen des Ausschnitts — spätere Schnitte ändern den übernommenen
    /// Stand nicht.
    func test_cutCarriesTag_takenWithBatch() {
        let q = NoteEventQueue()
        for i in 0..<5 { _ = q.push(NoteEvent(kind: .noteOn, note: UInt8(60 + i), velocity: 100)) }
        q.cutTag = 7
        q.requestCut()
        var seen: [(Int64, Int64)] = []
        var once = false
        NoteEventQueue.testHookAfterBeginBatch = {                     // Producer zwischen Übernahme und `.cut`
            guard !once else { return }
            once = true
            q.cutTag = 9
            for _ in 0..<8 { q.requestCut() }
        }
        defer { NoteEventQueue.testHookAfterBeginBatch = nil }
        q.drainBatch { step in
            if case .cut = step { seen.append((q.currentCutPosition, q.currentCutTag)) }
        }
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.0, 5)
        XCTAssertEqual(seen.first?.1, 7)
        var next: [Int64] = []
        q.drainBatch { step in if case .cut = step { next.append(q.currentCutTag) } }
        XCTAssertEqual(next, [9], "neuer Schnitt (Version) mit neuester Marke")
    }

    func test_largePosition_packing() {
        let q = NoteEventQueue()
        q.cutTag = (1 << 23) - 1
        q.requestCut()
        var tag: Int64 = -1
        q.drainBatch { step in if case .cut = step { tag = q.currentCutTag } }
        XCTAssertEqual(tag, (1 << 23) - 1)
    }
}
