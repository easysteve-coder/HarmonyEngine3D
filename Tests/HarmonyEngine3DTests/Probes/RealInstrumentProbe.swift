import AVFoundation
import XCTest
@testable import HarmonyEngine3D

/// Prüflauf mit echten installierten Instrumenten (R8-3d,
/// `.agent_handoff/protokoll-r8-3d-fremd-instrumente.md`). Nur mit
/// `HE3D_REAL_AU=1`; Auswahl über `HE3D_REAL_AU_NAMES` (Namen durch `;`),
/// Bericht nach `HE3D_REAL_AU_REPORT`. Offline-Render, kein Gerät, kein Ton.
/// Fremd-Plugins sind nur sichtbar, wenn der Prozess über LaunchServices
/// (`open`) gestartet wurde.
final class RealInstrumentProbeTests: XCTestCase {

    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private var report = ""

    private func log(_ s: String) {
        report += s + "\n"
        print(s)
        if let p = ProcessInfo.processInfo.environment["HE3D_REAL_AU_REPORT"] {
            try? report.write(toFile: p, atomically: true, encoding: .utf8)
        }
    }

    func test_realInstruments() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["HE3D_REAL_AU"] == "1", "nur im Prüflauf mit echten Plugins")
        let wanted = (env["HE3D_REAL_AU_NAMES"] ?? "DLSMusicDevice").split(separator: ";").map(String.init)
        var query = AudioComponentDescription()
        query.componentType = kAudioUnitType_MusicDevice
        let all = AVAudioUnitComponentManager.shared().components(matching: query)
        log("Sichtbare Instrumente: \(all.count)")
        for name in wanted {
            guard let c = all.first(where: { $0.name == name }) else { log("\(name): NICHT GEFUNDEN"); continue }
            log("── \(c.manufacturerName) \(c.name) \(c.versionString)")
            probe(c.audioComponentDescription)
        }
        log("ENDE")
    }

    private func probe(_ desc: AudioComponentDescription) {
        let ae = AudioEngine(offlineRenderingFormat: format)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var renderErrors = 0
        func render(_ blocks: Int) -> Float {
            var peak: Float = 0
            for _ in 0..<blocks {
                if (try? ae.renderOfflineForTest(frames: 256, into: buffer)) != .success { renderErrors += 1; continue }
                for ch in 0..<2 {
                    let p = buffer.floatChannelData![ch]
                    for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(p[i])) }
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            }
            return peak
        }
        func db(_ x: Float) -> String { x <= 0 ? "−∞" : String(format: "%.1f dB", 20 * log10(x)) }
        _ = render(2)
        var muted: [Int] = []
        ae.onChannelMuted = { muted.append($0) }

        // Laden (Produktweg); Main-Blockade = größte Lücke eines 5-ms-Takts auf Main
        let t0 = Date()
        var lastBeat = Date(), maxGap: TimeInterval = 0
        let beat = Timer(timeInterval: 0.005, repeats: true) { _ in
            let now = Date(); maxGap = max(maxGap, now.timeIntervalSince(lastBeat)); lastBeat = now
        }
        RunLoop.main.add(beat, forMode: .common)
        var made: Result<InstrumentBinding, InstrumentLoadError>?
        ae.makeInstrument(desc, state: nil, deadline: 60) { made = $0 }
        while made == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        beat.invalidate()
        let loadTime = Date().timeIntervalSince(t0)
        let blockText = String(format: "Main blockiert max. %.2f s", maxGap)
        guard case .success(let binding)? = made else {
            if case .failure(let e)? = made { log("  Laden: FEHLER \(e.reason) (\(String(format: "%.1f", loadTime)) s, \(blockText))") }
            return
        }
        log("  Laden: ok (gesamt \(String(format: "%.2f", loadTime)) s, \(blockText))")

        // Wechsel auf das Instrument
        var switched: InsertChain.Result??
        ae.switchSource(channel: 0, to: .instrument(binding)) { switched = .some($0) }
        let swEnd = Date().addingTimeInterval(10)
        while switched == nil, Date() < swEnd { _ = render(1) }
        let onInstrument = ae.sourceForTest(channel: 0) === binding.unit
        log("  Wechsel: \(switched == nil ? "HÄNGT" : (onInstrument ? "bestätigt" : "nicht verbunden (\(String(describing: switched!)))"))")
        guard switched != nil, onInstrument else { return }

        // Note, Pegel
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
        let notePeak = render(94)                                            // ~0,5 s
        log("  Note 60: Spitze \(db(notePeak))\(notePeak < 1e-4 ? " (STUMM — Werkszustand ohne Klang?)" : "")")

        // Abklingen je ~21 ms nach einem Auslöser (Spitze je Abschnitt)
        func decay(_ label: String) {
            var tail: [Float] = []
            for _ in 0..<48 { tail.append(render(4)) }                      // 48 × ~21 ms ≈ 1 s
            let ms = { (i: Int) in String(format: "%.0f ms", Double(i + 1) * 4 * 256 / 48) }
            let under60 = tail.firstIndex { $0 < 1e-3 }.map(ms) ?? "nicht in 1 s"
            let pts = [0, 4, 9, 23, 47].map { "\(ms($0)) \(db(tail[$0]))" }.joined(separator: ", ")
            log("  \(label): unter −60 dB nach \(under60) · \(pts)")
        }
        // Vergleich: gewöhnliches Note-Off (Release des Plugins) …
        ae.noteOff(channel: 0, note: 60, strike: 1)
        decay("Note-Off (Vergleich)")
        // … und Notaus bei gehaltener Note
        ae.noteOn(channel: 0, note: 62, velocity: 100, strike: 5)
        _ = render(94)
        ae.allNotesOff(channel: 0)
        decay("Notaus")
        var panicID: Int64 = 0
        ae.runOnCommandQueueForTest { panicID = binding.latestPanicForTest }
        log("  Notaus-Quittung: Panic \(panicID) \(binding.isAcked(panic: panicID) ? "quittiert" : "NICHT quittiert")\(muted.isEmpty ? "" : " · Kanal stummgeschaltet")")

        // Zweite Note nach Notaus
        if muted.isEmpty {
            ae.noteOn(channel: 0, note: 64, velocity: 100, strike: 2)
            let second = render(60)
            ae.noteOff(channel: 0, note: 64, strike: 2)
            _ = render(60)
            log("  Note 64 nach Notaus: Spitze \(db(second))")
        }

        // Rückwechsel auf den Synth, gehaltene Note
        ae.noteOn(channel: 0, note: 67, velocity: 100, strike: 3)
        _ = render(20)
        var back: InsertChain.Result??
        ae.switchSource(channel: 0, to: .synth) { back = .some($0) }
        let bEnd = Date().addingTimeInterval(10)
        while back == nil, Date() < bEnd { _ = render(1) }
        ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 4)
        let synthPeak = render(60)
        let now = ae.sourceForTest(channel: 0)
        let backOK: String
        if back == nil { backOK = "HÄNGT" }
        else if case .some(.none) = back { backOK = "Ergebnis nil (nicht bestätigt)" }
        else if now == nil || now === binding.unit { backOK = "nicht auf Synth verbunden" }
        else { backOK = "bestätigt (\(type(of: now!)))" }
        log("  Rückwechsel Synth: \(backOK) · Synth \(db(synthPeak)) · Renderfehler \(renderErrors)")
    }

    /// Freigabe wie in der App: der Test hält keine eigene Referenz auf die
    /// Bindung; nach dem Rückwechsel halten nur noch Engine-Queues das alte
    /// Instrument. Plugins mit Oberfläche (Cardinal) verlangen, dass auch die
    /// Freigabe auf Main geschieht.
    func test_realInstrumentRelease() throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["HE3D_REAL_AU"] == "1", "nur im Prüflauf mit echten Plugins")
        let wanted = (env["HE3D_REAL_AU_NAMES"] ?? "DLSMusicDevice").split(separator: ";").map(String.init)
        var query = AudioComponentDescription()
        query.componentType = kAudioUnitType_MusicDevice
        let all = AVAudioUnitComponentManager.shared().components(matching: query)
        let ae = AudioEngine(offlineRenderingFormat: format)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        func spin(_ s: TimeInterval) {
            let end = Date().addingTimeInterval(s)
            while Date() < end { _ = try? ae.renderOfflineForTest(frames: 256, into: buffer); RunLoop.main.run(until: Date().addingTimeInterval(0.002)) }
        }
        spin(0.05)
        let base = PluginRegistry.countForTest
        for name in wanted {
            guard let c = all.first(where: { $0.name == name }) else { log("\(name): NICHT GEFUNDEN"); continue }
            var phase = "laden"
            ae.makeInstrument(c.audioComponentDescription, state: nil, deadline: 30) { result in
                guard case .success(let b) = result else { phase = "Ladefehler"; return }
                phase = "verbinden"
                ae.switchSource(channel: 0, to: .instrument(b)) { _ in phase = "verbunden" }   // keine eigene Referenz
            }
            let end = Date().addingTimeInterval(30)
            while phase != "verbunden", phase != "Ladefehler", Date() < end { spin(0.01) }
            ae.noteOn(channel: 0, note: 60, velocity: 100, strike: 1)
            spin(0.2)
            var back = false
            ae.switchSource(channel: 0, to: .synth) { _ in back = true }
            while !back, Date() < end { spin(0.01) }
            spin(1.0)                                                         // Abbau und Freigabe abwarten
            let onSynth = ae.sourceForTest(channel: 0) is AVAudioSourceNode
            log("\(name): \(phase) · Rückwechsel \(back && onSynth ? "auf Synth" : "FEHLT") · Register \(PluginRegistry.countForTest - base) übrig · Freigaben im Abhängen \(PluginRegistry.removedWhileAttachedForTest)")
        }
        log("ENDE Freigabe")
    }
}
