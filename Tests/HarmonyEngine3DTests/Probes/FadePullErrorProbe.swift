import XCTest
import AVFoundation
@testable import HarmonyEngine3D

// MARK: – Rampe bei gestörter Quelle (Codex db504ea P1)
//
// Messung im Produktgraph (22.11.2026, roher Pull-Status in der Rampe
// gezählt, vor der Abwehr): AVAudioEngine reicht einen AU-Renderfehler an
// den Pull der Rampe weiter. Eine erste Messung über die Post-Render-Flags
// der Rampe hatte das Gegenteil gezeigt — sie lief bereits mit der Abwehr,
// die den Fehler in Stille/noErr übersetzt (Codex a4a5241). Ohne Abwehr
// bliebe die Rampe stehen und ein Wechsel weg wartete ewig auf Stille. Die
// Rampe läuft dennoch auch bei einem gescheiterten Pull weiter — direkt am
// Renderblock geprüft.

final class FadePullErrorTests: XCTestCase {

    func test_productGraph_auErrorReachesFadePull_fadeStillReachesSilence() throws {
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let ae = AudioEngine(offlineRenderingFormat: fmt)
        let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4096)!
        _ = try ae.renderOfflineForTest(frames: 256, into: buffer)
        _ = ImpulseInstrumentAU.registered
        var unit: AVAudioUnit?
        let made = expectation(description: "i")
        AVAudioUnit.instantiate(with: ImpulseInstrumentAU.desc, options: []) { u, _ in unit = u; made.fulfill() }
        wait(for: [made], timeout: 5)
        let b = try XCTUnwrap(InstrumentBinding(unit: try XCTUnwrap(unit), clock: ae.audioClock, sampleRate: 48_000))
        var done = false
        ae.switchSource(channel: 0, to: .instrument(b)) { _ in done = true }
        while !done { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        let au = try XCTUnwrap(unit?.auAudioUnit as? ImpulseInstrumentAU)
        let fade = try XCTUnwrap(ae.fadeForTest(channel: 0))
        let before = fade.pullErrorCount.value
        au.failures.remaining = 3
        for _ in 0..<5 { XCTAssertEqual(try ae.renderOfflineForTest(frames: 256, into: buffer), .success) }
        XCTAssertTrue(b.isFaulted, "Bindung sieht den Fehler")
        // Roher Pull-Status in der Rampe (vor der Abwehr gezählt).
        XCTAssertEqual(fade.pullErrorCount.value - before, 3, "Fehler erreicht den Pull der Rampe (je Fehlerzyklus)")
        // Rampe läuft trotz dauerndem Fehler bis zur Stille (Abwehr).
        au.failures.remaining = 1_000_000
        let token = fade.request(silent: true)
        for _ in 0..<100 where !fade.reached(token) { _ = try ae.renderOfflineForTest(frames: 256, into: buffer) }
        XCTAssertTrue(fade.reached(token), "Stille quittiert trotz dauerndem Pull-Fehler")
    }

    /// Direkt am Renderblock: Pull scheitert → Stille, kein Fehler, Rampe
    /// erreicht ihr Ziel (Quittung) trotzdem.
    func test_failedPull_fadeStillAdvancesAndAcks() throws {
        let node = try ChannelFade.makeNode(sampleRate: 48_000)
        let fade = try XCTUnwrap(node.auAudioUnit as? ChannelFade)
        fade.reset(sampleRate: 48_000, silent: false)
        let token = fade.request(silent: true)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 512)!
        buf.frameLength = 512
        for c in 0..<2 { for i in 0..<512 { buf.floatChannelData![c][i] = 0.7 } }
        let render = fade.internalRenderBlock
        var flags = AudioUnitRenderActionFlags()
        var ts = AudioTimeStamp(); ts.mSampleTime = 0; ts.mFlags = .sampleTimeValid
        let failingPull: AURenderPullInputBlock = { _, _, _, _, _ in kAudioUnitErr_CannotDoInCurrentContext }
        var status: OSStatus = noErr
        for k in 0..<200 where !fade.reached(token) {
            ts.mSampleTime = Double(k * 512)
            status = render(&flags, &ts, 512, 0, buf.mutableAudioBufferList, nil, failingPull)
        }
        XCTAssertEqual(status, noErr, "Stille statt Fehler")
        XCTAssertTrue(fade.reached(token), "Rampe läuft weiter und quittiert")
        XCTAssertEqual(buf.floatChannelData![0][0], 0, "Puffer genullt")
        XCTAssertGreaterThan(fade.pullErrorCount.value, 0, "Zähler sieht den rohen Fehler")
    }

}
