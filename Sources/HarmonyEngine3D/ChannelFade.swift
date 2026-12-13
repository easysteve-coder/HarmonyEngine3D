import AudioToolbox
import AVFoundation
import Foundation
import HarmonyFadeDSP

// MARK: – Umbau-Rampe eines Kanalzugs (R8-3a)
//
// Eigenes In-Process-AU zwischen Insert-Kette und Kanal-Gain. Getrennt vom
// Benutzerfader (`gainX.outputVolume`): ein Fader-Update hebt die
// Stummschaltung eines Umbaus nicht auf. Die Steuerseite fordert „stumm“
// oder „offen“ an und erhält ein Token; erst der Renderpfad quittiert,
// dass die Rampe (10 ms) ihr Ziel erreicht hat. Vorlage: PlanariumFade.
//
// Speicher: die C-Zustände gehören `FadeStorage`; der Render-Block fängt nur
// den Zeiger. Engine-Stopp/`detach` geht der Freigabe des AU voraus.

final class ChannelFade: AUAudioUnit {
    private var ins: AUAudioUnitBusArray!
    private var outs: AUAudioUnitBusArray!
    private let state: OpaquePointer
    private let storage: FadeStorage

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        guard let state = he_fade_create() else { throw Failure(description: "Fade: kein Speicher") }
        self.state = state
        storage = FadeStorage(state)           // gibt den Speicher auch frei, wenn super.init wirft
        try super.init(componentDescription: componentDescription, options: options)
        guard he_fade_lock_free(state) != 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw Failure(description: "Fade: keine lock-freie Stereo-Rampe")
        }
        ins = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
        outs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
    }

    override var inputBusses: AUAudioUnitBusArray { ins }
    override var outputBusses: AUAudioUnitBusArray { outs }

    override var internalRenderBlock: AUInternalRenderBlock {
        let state = state
        let pullErrors = pullErrorCount
        return { _, timestamp, frames, _, outputData, _, pullInput in
            guard let pullInput else { return kAudioUnitErr_NoConnection }
            var pullFlags = AudioUnitRenderActionFlags()
            let status = pullInput(&pullFlags, timestamp, frames, 0, outputData)
            guard status == noErr else {
                pullErrors.store(pullErrors.value + 1)              // nur dieser Renderfaden schreibt
                // Quelle gestört (Codex db504ea P1): Rampe läuft trotzdem
                // weiter (Ziel und Quittung), sonst wartete ein Wechsel weg
                // von der gestörten Quelle ewig auf Stille. Mit Puffern: Stille
                // statt Fehler; ohne Puffer bleibt der Fehler.
                let abl = UnsafeMutableAudioBufferListPointer(outputData)
                var allData = true
                for b in abl {
                    if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } else { allData = false }
                }
                he_fade_render(state, outputData, frames)
                return allData ? noErr : status
            }
            he_fade_render(state, outputData, frames)
            return noErr
        }
    }

    /// Gescheiterte Pulls (roher Status, vor der Abwehr) — Diagnose/Tests.
    let pullErrorCount = AtomicCell()

    /// Nur ohne laufendes Rendern (vor dem Start / nach dem Stopp).
    func reset(sampleRate: Double, silent: Bool) { he_fade_reset(state, sampleRate, silent ? 1 : 0) }
    /// Steuerseite: Ziel anfordern; das Token gilt bis zur nächsten Anforderung.
    func request(silent: Bool) -> UInt32 { he_fade_request(state, silent ? 1 : 0) }
    /// Neue Marke auch bei gleichem Ziel (nach Neustart: alte Quittung gilt nicht).
    func requestFresh(silent: Bool) -> UInt32 { he_fade_request_fresh(state, silent ? 1 : 0) }
    func reached(_ token: UInt32) -> Bool { he_fade_reached(state, token) != 0 }
    /// Zuletzt angeforderter Zustand (Token; Bit 0 = stumm), ohne Anforderung.
    var requested: UInt32 { he_fade_command(state) }

    private static let description = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x4865_4664,          // 'HeFd'
        componentManufacturer: 0x4865_3344,     // 'He3D'
        componentFlags: 0, componentFlagsMask: 0)

    private static let registered: Void = {
        AUAudioUnit.registerSubclass(ChannelFade.self, as: description, name: "HarmonyEngine3D: Fade", version: 1)
    }()

    /// In-Process-Aufbau, synchron (`AVAudioUnitEffect(audioComponentDescription:)`
    /// für die registrierte Unterklasse): kein Rückruf, kein Warten — der
    /// Aufbau kann nicht an einem Thread hängen, den der Aufrufer blockiert
    /// (Codex 69b9137, Vermutung Start auf Main).
    static func makeNode(sampleRate: Double) throws -> AVAudioUnit {
        _ = registered
        let unit = AVAudioUnitEffect(audioComponentDescription: description)
        guard let fade = unit.auAudioUnit as? ChannelFade else { throw Failure(description: "Fade: falscher Typ") }
        fade.reset(sampleRate: sampleRate, silent: false)
        return unit
    }
}

private final class FadeStorage: @unchecked Sendable {
    // @unchecked Sendable: nur der atomare C-Zustand wird geteilt.
    private let state: OpaquePointer
    init(_ state: OpaquePointer) { self.state = state }
    deinit { he_fade_destroy(state) }
}
