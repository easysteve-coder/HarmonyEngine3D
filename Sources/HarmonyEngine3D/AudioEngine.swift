import Foundation
import AVFoundation
import AudioToolbox  // kAudioUnitType_Effect, kAudioUnitSubType_DynamicsProcessor, AudioUnitSetParameter
import QuartzCore   // CACurrentMediaTime() – für Audio-Debug-Timestamps
import HarmonyAudioCore   // AudioCoreMacroValues (Performance-Makros, W-05)

// MARK: – AudioEngine (4 vollständig unabhängige Kanäle)
//
// Signalfluss pro Kanal X (Chord / Bass / Melody / ChordTone):
//
//   synthX → gainX ─┬→ sumX (direkt, Dry-Signal) ─────────────────────────────┐
//                    ├→ delay1SendX → delay1X ─┐                               │
//                    ├→ delay2SendX → delay2X  ├→ sumX → reverbX → mainMixerNode
//                    └→ delay3SendX → delay3X ─┘
//
// Alle vier Kanäle folgen exakt demselben Signalfluss.
// CH3 (ChordTone) ist vollständig unabhängig von CH0 (Chord).
// Kein geteilter Node, keine Cross-Channel-Kopplung.
//
// Send-Modell:
//   delay1/2/3SendX: AVAudioMixerNode VOR dem Delay.
//   outputVolume → Send-Pegel (Signal-Feed in den Delay).
//   delay.wetDryMix = 100 %: Delay gibt ausschließlich Wet-Signal aus.
//   Dry-Signal fließt direkt von gainX → sumX.
//
// Gemeinsame Echo-/Space-Send-Busse (S-07a, Vorbereitung für A3):
//   sharedEchoSendBus / sharedSpaceSendBus sind ab Runde 055 an
//   mainMixerNode angeschlossen. sharedEchoSendBus ist weiterhin ungespeist
//   (EchoField folgt in S-09); sharedSpaceSendBus wird seit W-03c/Runde 072
//   von der gemeinsamen DeepSpace-Kette gespeist:
//
//     vier SynthNodes ──(SpaceSendBus, pro Stimme mit spaceSendLevel)──┐
//                                                                      ↓
//               DeepSpaceReturnNode → sharedSpaceSendBus → mainMixerNode
//
//   Der Send entsteht in Software statt als Knotenabgriff, weil er PRO
//   STIMME gewichtet ist — vollständige Begründung und die Zuordnung zum
//   getesteten Topologie-Deskriptor (AudioGraphTopology.swift, für CH1/Bass
//   vor compressorBass, Option A) stehen in SpaceSendBus.swift.
//
//   Die kanalgetrennte Legacy-FX-Kette oben bleibt unverändert der aktive
//   Trockenpfad; der Raum kommt additiv dazu.
//
// SynthParams-Mapping:
//   applyEffectConfigX() leitet neben FX-Parametern auch SynthParams an synthX weiter.
//   Mapping: attack × 2000 → attackMs, decay × 1000 → decayMs, sustain → sustain,
//            release × 1000 → releaseMs, filterCutoff, filterResonance, waveform.
//   Der Mapping-Pfad liegt vollständig in AudioEngine — SynthNode/AudioCoreVoice werten
//   ChannelFXConfig nicht aus.
//
// Kanalmodell:
//   CH 0 = Akkorde     CH 1 = Bass     CH 2 = Melodie     CH 3 = Chord-Tones
//
// Die Engine ist ausschließlich ein Note-Event-Router.
// Polyphonie, Voice-Stealing und ADSR: Entscheidung von SynthNode/AudioCoreVoice.
// Kein AppSettings-Zugriff. Kein Singleton.
//
// ── Producer-Serialisierung (Runde 016 / F-02) ────────────────────────────────
//
// Jeder SynthNode kapselt eine NoteEventQueue, die als SPSC-Ringpuffer gebaut
// ist (siehe NoteEventQueue.swift) — korrekt nur, wenn tatsächlich genau ein
// Thread push() aufruft. Real rufen mehrere Threads in dieselbe AudioOutput-API:
//   – SceneKit-Render-Thread (SCNSceneRendererDelegate.renderer(_:updateAtTime:)
//     → HarmonyScene-Events → OutputCoordinator → noteOn/noteOff CH0/CH1/CH2)
//   – GameController-Handler-Thread (CH3 Chord-Tones, △ All-Notes-Off)
//   – Main Thread (Combine-Subscription auf AppSettings.audio → applyFXConfig*
//     → SynthNode.updateParams; außerdem ContentView-Button → stopAll())
// Das war vorher ein echter Datenrace auf NoteEventQueue.writeIndex, nicht nur
// ein Dokumentationsfehler.
//
// `commandQueue` ist die alleinige Serialisierungsgrenze: alle vier
// AudioOutput-Methoden sowie der SynthNode.updateParams()-Aufruf in
// applyEffectConfig* laufen ausschließlich auf dieser einen seriellen Queue.
// Damit gibt es pro NoteEventQueue wieder exakt einen Producer-Thread —
// unabhängig davon, von welchem Thread der jeweilige AudioOutput-Aufruf kam.
// Der Audio-Render-Thread (Consumer, in SynthNode.prepare()) ist unverändert:
// kein Lock, kein Dispatch, keine Allokation, kein Swift-Concurrency dort.
//
// Reihenfolgegarantie: Aufrufe vom selben Thread behalten ihre Reihenfolge
// (GCD serialisiert .async-Submits pro Thread in Submit-Reihenfolge). Über
// verschiedene Aufrufer-Threads hinweg (z. B. ein Render-Thread-noteOn versus
// ein zeitgleiches Main-Thread-paramUpdate) gilt Submit-Reihenfolge auf
// commandQueue — keine stärkere Garantie als vorher, aber jetzt racefrei statt
// Undefined Behavior. Bestehendes Verhalten (paramUpdate wirkt "for alle
// nachfolgenden noteOns derselben Batch", siehe SynthNode.VoicePool-Doku)
// bleibt für Aufrufe vom selben Thread unverändert.

final class AudioEngine: AudioOutput {

    private let engine = AVAudioEngine()

    // Einzige Serialisierungsgrenze für alle SynthNode-Queue-Schreibzugriffe —
    // siehe Typ-Kommentar oben. Plain serial DispatchQueue, kein Zielkonflikt
    // mit dem lock-freien Audio-Render-Pfad (der bleibt komplett unberührt).
    private let commandQueue = DispatchQueue(label: "com.harmonyengine3d.audioengine.commands")

    /// Steuerseite des Graphen (R8-3a): Aufbau, Konfigurationswechsel,
    /// Schreibzugriffe auf Gain/Pan/Delay/Reverb-Knoten und (ab 3a-3) der
    /// Insert-Umbau laufen seriell hier — nie auf `commandQueue` (Noten
    /// warten nicht hinter einem Umbau) und ohne gegenseitiges `sync`.
    /// Main übergibt Wertkopien; die Caches (`lastXCfg`) bleiben auf Main.
    private let graphQueue: DispatchQueue = {
        let q = DispatchQueue(label: "com.harmonyengine3d.audioengine.graph")
        q.setSpecific(key: AudioEngine.graphKey, value: true)
        return q
    }()
    private static let graphKey = DispatchSpecificKey<Bool>()

    // MARK: – SynthNodes (alle vier Kanäle)

    private let synthChord     = SynthNode()   // CH 0 – Akkorde
    private let synthBass      = SynthNode()   // CH 1 – Bass
    private let synthMelody    = SynthNode()   // CH 2 – Melodie
    private let synthChordTone = SynthNode()   // CH 3 – Chord-Tones (Gamepad)

    // MARK: – Channel-Gain-Nodes
    //
    // Statischer Lautstärke-Fader pro Kanal. Kein Envelope.

    private let gainChord     = AVAudioMixerNode()
    private let gainBass      = AVAudioMixerNode()
    private let gainMelody    = AVAudioMixerNode()
    private let gainChordTone = AVAudioMixerNode()   // CH 3 – eigener Gain

    // MARK: – Delay-Ketten (3 Taps × 4 Kanäle)
    //
    // delay1/2/3SendX: AVAudioMixerNode vor dem Delay.
    //   outputVolume → Send-Pegel (wie viel Signal fließt in den Delay)
    //   pan          → Stereoposition des Signals vor dem Delay
    //
    // delay1/2/3X: AVAudioUnitDelay. wetDryMix = 100 % (ausschließlich Wet-Ausgang).

    private let delay1SendChord  = AVAudioMixerNode()
    private let delay2SendChord  = AVAudioMixerNode()
    private let delay3SendChord  = AVAudioMixerNode()
    private let delay1Chord      = AVAudioUnitDelay()
    private let delay2Chord      = AVAudioUnitDelay()
    private let delay3Chord      = AVAudioUnitDelay()

    // MARK: – Kompressor CH 1 (Bass)
    //
    // Position im Signalfluss: gainBass → compressorBass → [sumBass + delay-Sends]
    //
    // Nur CH1. Kein Einfluss auf andere Kanäle.
    //
    // AVAudioUnitDynamicsProcessor ist auf macOS via SPM nicht direkt zugänglich.
    // Stattdessen: AVAudioUnitEffect mit kAudioUnitSubType_DynamicsProcessor (AudioToolbox).
    // Parameter werden nach dem Attach via AudioUnitSetParameter gesetzt (setupGraph, Schritt 6).
    //
    // Parameter (Startwerte):
    //   threshold:      −20 dB   — greift bei mittlerer Lautstärke; lässt Transienten durch
    //   headRoom:         5 dB   — Standard-Headroom unter 0 dBFS
    //   expansionRatio:   1.0   — kein Expander/Gate
    //   attackTime:       0.020 s — 20 ms: Transienten bleiben erhalten
    //   releaseTime:      0.150 s — 150 ms: glatter Gain-Recovery
    //   masterGain:      +6 dB   — Make-up-Gain: kompensiert den mittleren Gain-Reduction-Pegel

    private let compressorBass: AVAudioUnitEffect = {
        let desc = AudioComponentDescription(
            componentType:         kAudioUnitType_Effect,
            componentSubType:      kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags:        0,
            componentFlagsMask:    0
        )
        return AVAudioUnitEffect(audioComponentDescription: desc)
    }()

    private let delay1SendBass   = AVAudioMixerNode()
    private let delay2SendBass   = AVAudioMixerNode()
    private let delay3SendBass   = AVAudioMixerNode()
    private let delay1Bass       = AVAudioUnitDelay()
    private let delay2Bass       = AVAudioUnitDelay()
    private let delay3Bass       = AVAudioUnitDelay()

    private let delay1SendMelody = AVAudioMixerNode()
    private let delay2SendMelody = AVAudioMixerNode()
    private let delay3SendMelody = AVAudioMixerNode()
    private let delay1Melody     = AVAudioUnitDelay()
    private let delay2Melody     = AVAudioUnitDelay()
    private let delay3Melody     = AVAudioUnitDelay()

    private let delay1SendChordTone = AVAudioMixerNode()   // CH 3
    private let delay2SendChordTone = AVAudioMixerNode()
    private let delay3SendChordTone = AVAudioMixerNode()
    private let delay1ChordTone     = AVAudioUnitDelay()
    private let delay2ChordTone     = AVAudioUnitDelay()
    private let delay3ChordTone     = AVAudioUnitDelay()

    // MARK: – Summierer (Dry-Signal + Delay-Taps → Reverb)

    private let sumChord     = AVAudioMixerNode()
    private let sumBass      = AVAudioMixerNode()
    private let sumMelody    = AVAudioMixerNode()
    private let sumChordTone = AVAudioMixerNode()   // CH 3

    // MARK: – Gemeinsame Echo-/Space-Send-Busse (S-07a, Vorbereitung fuer A3)
    //
    // Zwei gemeinsame Stereo-Sammelbusse fuer den spaeteren `EchoField`-Send
    // (S-07b/S-09) und `DeepSpace`-Send (S-08), siehe SYNTH_ARCHITECTURE_PLAN.md
    // Abschnitt 7.1. Beide Busse sind ab Runde 055 an `mainMixerNode`
    // angeschlossen, aber von KEINEM Kanal gespeist — ein vorbereiteter,
    // musikalisch inaktiver Graph-Rand ohne hoerbaren Effekt. Die bestehende
    // kanalgetrennte Legacy-FX-Kette (delay1/2/3X + reverbX) bleibt bis
    // S-07b/S-08 der alleinige aktive Klangpfad. Welcher Punkt im
    // Kanal-Signalfluss spaeter tatsaechlich hierher sendet, legt
    // `AudioGraphSendTopology.plan` deklarativ fest (siehe
    // AudioGraphTopology.swift) — fuer CH1/Bass nach Stephans
    // Option-A-Entscheidung (2026-07-30) VOR `compressorBass`.
    private let sharedEchoSendBus  = AVAudioMixerNode()
    private let sharedSpaceSendBus = AVAudioMixerNode()

    // MARK: – Gemeinsame Raumkette (W-03c)
    //
    // Ab Runde 072 wird `sharedSpaceSendBus` erstmals gespeist: die vier
    // SynthNodes sammeln ihren pro Stimme mit `spaceSendLevel` gewichteten
    // Send in `spaceSendBus` (Software), `deepSpaceReturn` zieht ihn durch die
    // W-02-Kette `AudioCoreDeepSpace` und gibt ihn stereo an
    // `sharedSpaceSendBus` zurueck. Warum der Send in Software und nicht als
    // Knotenabgriff entsteht — und wie der getestete Topologie-Deskriptor
    // `AudioGraphSendTopology` dabei eingehalten wird — steht vollstaendig in
    // `SpaceSendBus.swift`.
    //
    // Der Graph aendert sich dadurch minimal: `mainMixerNode` bekommt KEINEN
    // neuen Eingang, nur der seit S-07a eingangslose Sammelbus bekommt einen.
    // Die vier kanalgetrennten Legacy-FX-Ketten bleiben unveraendert aktiv;
    // dieser Slice ergaenzt einen Send, er ersetzt nichts.
    // Eine Spur je SynthNode (R8-0d): 0 Akkord, 1 Bass, 2 Melodie, 3 Akkordton.
    private let spaceSendBus = SpaceSendBus(laneCount: 4)
    private lazy var deepSpaceReturn = DeepSpaceReturnNode(bus: spaceSendBus)

    // MARK: – Vorlaeufiger Produkt-Sendpegel (W-03c)
    //
    // ACHTUNG, ausdruecklich VORLAEUFIG — dieselbe Rolle wie die Zweigpegel
    // der Raumkette (`AudioCoreDeepSpaceChainParameters`, je 0,5, ebenfalls
    // unveraendert vorlaeufig). Stephan hoert den Raum in dieser Runde zum
    // ersten Mal und entscheidet danach.
    //
    // Warum 0,5 — und warum das KEINE Klangentscheidung ist:
    //
    // 1. Der Wert muss groesser als 0 sein, sonst waere der Raum verdrahtet,
    //    aber unhoerbar, und die Runde nicht abnehmbar.
    // 2. 0,5 ist der einzige Wert des Bereichs 0...1, der keine Praeferenz
    //    ausdrueckt — dieselbe Begruendung, mit der W-02 die beiden
    //    Zweigpegel der Kette auf je 0,5 gesetzt hat.
    // 3. Gemessen (Offline-Harness, C4/Velocity 110, 48 kHz, Raumanteil als
    //    Differenzsignal wet − dry) liegt der Raum bei diesem Sendpegel
    //    23,7 dB unter dem Trockensignal (RMS; Peak 21,9 dB darunter). Er ist
    //    damit deutlich hoerbar und zugleich unzweifelhaft untergeordnet: bei
    //    der ersten Abnahme soll die Stimme beurteilbar bleiben und nicht vom
    //    Raum verdeckt werden.
    // 4. Er ist headroom-freundlich. Der Raum ist rein ADDITIV — er nimmt dem
    //    Trockensignal nichts weg, sondern legt sich darauf.
    //
    // Zur Einordnung fuer die spaetere Entscheidung: die Kette ist statisch
    // stark gedaempft (FDN-Ausgangsgain 0,125, Early-Reflection-Tapgains,
    // Zweigpegel je 0,5). Selbst bei Sendpegel 1,0 bleibt der Raum 17,7 dB
    // unter dem Trockensignal. Mehr Raum als das ist ueber diesen Regler
    // allein nicht erreichbar — dafuer muesste an den Zweigpegeln oder am
    // Ausgangsgain der Kette gedreht werden, und beides ist ausdruecklich
    // Stephans Entscheidung nach dem Hoeren.
    //
    // Gilt fuer alle vier Kanaele gleich. Eine Staffelung (z. B. weniger Raum
    // auf dem Bass) waere bereits eine Mischungsaussage und gehoert zu W-05
    // oder zu einer Stephan-Entscheidung.
    static let provisionalSpaceSendLevel: Float = 0.5

    // MARK: – Reverb-Nodes

    private let reverbChord     = AVAudioUnitReverb()
    private let reverbBass      = AVAudioUnitReverb()
    private let reverbMelody    = AVAudioUnitReverb()
    private let reverbChordTone = AVAudioUnitReverb()   // CH 3

    // MARK: – State

    private var isReady = false

    /// Sampleuhr des Renders (R8-2b); Zeitgeber ist der eigene Uhrknoten
    /// (R8-3a, nicht mehr CH0). Gesetzt in `setupGraph`, danach unverändert.
    private(set) var audioClock: AudioClockPublisher?
    /// Stummer Uhrknoten an Bus 0 des Hauptmixers: wird vor allen Kanälen
    /// gezogen und nie umverbunden — ein Umbau eines Kanalzugs hält die Uhr
    /// nicht an (R8-3a, Codex-Planprüfung: Zeitbruch beim CH0-Umbau).
    private var clockNode: AVAudioSourceNode?
    /// Umbau-Rampe je Kanal CH0–CH3 zwischen Synth (später Inserts) und
    /// Kanal-Gain; nil, wenn das eigene AU nicht aufgebaut werden konnte
    /// (dann Synth direkt am Gain, keine Inserts möglich).
    private(set) var channelFades: [AVAudioUnit?] = [nil, nil, nil, nil]
    /// Format der Insert-Ketten (Steuerseite setzt es beim Aufbau; danach
    /// nur gelesen). Für die losgelöste Vorbereitung (R8-3c).
    private var insertFormat: AVAudioFormat?
    /// Engine-Neustarts nach Konfigurationswechsel (nur Steuerseite): ein
    /// Umbau, der auf die Rampe wartet, fordert danach neu an.
    private var restartCount = 0
    /// Insert-Kette je Kanal (nur Steuerseite); nil ohne Rampe.
    private var insertChains: [InsertChain?] = [nil, nil, nil, nil]
    /// Notenroute je Kanal (R8-3d): anfangs die vier Synths (fest im
    /// Initialisierer, nicht `lazy` — Aufrufer lesen von mehreren Threads).
    let routes: RouteTable
    private var configObserver: NSObjectProtocol?

    /// Nur Tests: Graph im Offline-Render statt an der Hardware.
    private let offlineFormat: AVAudioFormat?

    // MARK: – Config-Cache (verhindert redundante AU-Parameter-Updates)

    private var lastChordCfg:     ChannelFXConfig? = nil
    private var lastBassCfg:      ChannelFXConfig? = nil
    private var lastMelodyCfg:    ChannelFXConfig? = nil
    private var lastChordToneCfg: ChannelFXConfig? = nil

    // MARK: – Reverb-Preset-Cache (loadFactoryPreset nur bei Änderung)

    private var cachedReverbPreset = [ObjectIdentifier: Int]()

    // MARK: – Stimmtyp (W-03b1)
    //
    // Gilt für alle vier Kanäle gemeinsam und reist als Feld von SynthParams
    // über die bestehende commandQueue → NoteEventQueue → VoicePool.applyParams.
    // Kein eigener Serialisierungsweg, kein Graph-Eingriff: der Wechsel legt
    // im Rendercallback nur ein Tag zwischen zwei bereits vorgehaltenen Pools
    // um (siehe SynthNode.VoicePool).
    //
    // Nur vom Main Thread geschrieben (App-Layer, wie applyEffectConfig*).
    //
    // Bewusst `.legacy` als Startwert und NICHT der Produkt-Default: dies ist
    // der Zustand vor der ersten Konfiguration durch den App-Layer. Dieser
    // ruft `applyVoiceEngine(AppSettings.audio.voiceEngine)` vor dem ersten
    // `applyEffectConfig*` auf (siehe `HarmonyEngine3DApp.makeAudioOutput`),
    // also bevor ein einziger Ton gespielt werden kann. Der Produkt-Default
    // steht in `AppSettings.AudioConfig` — an genau einer Stelle.

    private var voiceEngine: SynthVoiceEngine = .legacy

    // MARK: – Performance-Makros (W-05)
    //
    // Wie `voiceEngine`: gilt für alle vier Kanäle gemeinsam und reist als
    // Feld von SynthParams über commandQueue → NoteEventQueue →
    // VoicePool.applyParams. Kein eigener Serialisierungsweg.
    //
    // Nur vom Main Thread geschrieben. Der CoreMIDI-Thread schreibt hier
    // NICHT — er füllt den `MIDIMacroCoalescer`, und erst dessen Flush ruft
    // auf dem Main Thread `applyMacroValues(_:)`. Siehe MIDIMacroMapping.swift.
    //
    // Startwert ist der neutrale Wert (alle vier auf 0): ohne CC-Eingang ist
    // der Klang damit unverändert gegenüber dem Stand vor W-05.

    private var currentMacros: AudioCoreMacroValues = .defaults

    /// Sorgt dafür, dass die Ankunfts-Meldung genau einmal pro Sitzung kommt.
    private var hasLoggedFirstMacroUpdate = false

    // MARK: – Debug

    var debugLogging = true

    private func dbg(_ msg: String) {
        guard debugLogging else { return }
        print(String(format: "[AE %9.4f] %@", CACurrentMediaTime(), msg))
    }

    // MARK: – Init

    init() {
        offlineFormat = nil
        routes = RouteTable([synthChord, synthBass, synthMelody, synthChordTone])
        graphQueue.sync { setupGraph() }
    }

    deinit { if let configObserver { NotificationCenter.default.removeObserver(configObserver) } }

    /// Produktgraph im Offline-Render (Tests, R8-2b): identischer Aufbau,
    /// `engine.enableManualRenderingMode` direkt vor dem Start.
    init(offlineRenderingFormat format: AVAudioFormat) {
        offlineFormat = format
        routes = RouteTable([synthChord, synthBass, synthMelody, synthChordTone])
        graphQueue.sync { setupGraph() }
    }

    /// Nur Tests (Offline-Modus): einen Block rendern.
    func renderOfflineForTest(frames: AVAudioFrameCount, into buffer: AVAudioPCMBuffer) throws -> AVAudioEngineManualRenderingStatus {
        try graphQueue.sync { try engine.renderOffline(frames, to: buffer) }
    }

    /// Nur Tests: Sampelzeit-Sonden CH0…CH3.
    var renderProbesForTest: [RenderSampleProbe] {
        [synthChord, synthBass, synthMelody, synthChordTone].map(\.renderProbe)
    }

    /// Nur Tests: Epochen-Sonden CH0…CH3.
    var epochProbesForTest: [RenderSampleProbe] {
        [synthChord, synthBass, synthMelody, synthChordTone].map(\.epochProbe)
    }

    /// Nur Tests: geplante Note auf einem Kanal (bis 2c es produktiv gibt).
    func scheduleForTest(channel: Int, on: Bool, note: UInt8, due: Int64, epoch: Int64, strike: UInt32) {
        guard let synth = synthNode(forChannel: channel) else { return }
        let gap = synth.currentGap
        commandQueue.async {
            if on { synth.noteOn(note: note, velocity: 100, due: due, epoch: epoch, strike: strike, gap: gap) }
            else  { synth.noteOff(note: note, due: due, epoch: epoch, strike: strike, gap: gap) }
        }
    }

    /// Nur Tests: Warteliste eines Kanals (nach dem Render lesen).
    func scheduleForTest(channel: Int) -> EventSchedule? { synthNode(forChannel: channel)?.schedule }

    /// Nur Tests: Befehlsseite anhalten, bis `release` signalisiert wird.
    func holdCommandsForTest(until release: DispatchSemaphore) {
        commandQueue.async { release.wait() }
    }

    /// Nur Tests: Ereignis roh in den Ring eines Kanals (über die Steuerseite).
    func pushForTest(channel: Int, _ event: NoteEvent) {
        guard let synth = synthNode(forChannel: channel) else { return }
        commandQueue.async { synth.pushForTest(event) }
    }

    /// Nur Tests: war der letzte Renderblock des Kanal-Synths still?
    func synthSilentForTest(channel: Int) -> Bool? { synthNode(forChannel: channel)?.silenceProbe.value.map { $0 == 1 } }

    /// Nur Tests: veröffentlichte Lücken-Generation eines Kanals.
    func gapGenerationForTest(channel: Int) -> Int64? { synthNode(forChannel: channel)?.gapGeneration.value }

    /// Nur Tests: Konfigurationswechsel nachstellen (Engine angehalten, Meldung).
    func simulateConfigurationChangeForTest() {
        graphQueue.sync { engine.stop() }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
    }

    /// Wartet die Steuerseite ab (ein eingereihter Neustart ist dann durch).
    var isEngineRunningForTest: Bool { graphQueue.sync { engine.isRunning } }

    /// Nur Tests: Steuerseite abwarten.
    func flushGraphForTest() { graphQueue.sync {} }

    /// Nur Tests (Probe R8-3d-0): Knoten im Kettenformat parallel an den
    /// Hauptmischer hängen.
    func attachToMixerForTest(_ unit: AVAudioUnit) {
        graphQueue.sync {
            engine.attach(unit)
            engine.connect(unit, to: engine.mainMixerNode, format: insertFormat)
        }
    }

    /// Nur Tests: Pegel des Kanal-Gains (wartet die Steuerseite ab).
    func channelGainForTest(_ channel: Int) -> Float {
        graphQueue.sync { [gainChord, gainBass, gainMelody, gainChordTone][channel].outputVolume }
    }

    /// Nur Tests: Umbau-Rampe eines Kanals.
    func fadeForTest(channel: Int) -> ChannelFade? { channelFades[channel]?.auAudioUnit as? ChannelFade }

    /// Nur Tests: Synth-Ausgang eines Kanals abtrennen (Umbau nachstellen).
    func disconnectSynthForTest(channel: Int) {
        guard let synth = synthNode(forChannel: channel) else { return }
        graphQueue.sync { engine.disconnectNodeOutput(synth.sourceNode) }
    }

    // MARK: – Schranke für den Projekt-Commit (Codex 69b9137 P4)

    /// Wartet, bis alle bisher eingereichten Knotenwerte im Graphen stehen.
    /// Nur von Main, nur einseitig (die Steuerseite ruft nie `sync` auf Main);
    /// kurz, weil Jobs der Steuerseite nie selbst warten (Rampe pollt, Laden
    /// läuft auf der eigenen Lade-Queue). Der Projekt-Commit ruft sie vor dem
    /// Aktivieren der neuen Welt: deren erste Noten hören die neuen Werte.
    func awaitGraph() {
        precondition(Thread.isMainThread)
        graphQueue.sync {}
    }

    /// Nur Tests: Kanal-Gain ohne Warten auf die Steuerseite lesen.
    func channelGainUnsyncedForTest(_ channel: Int) -> Float {
        [gainChord, gainBass, gainMelody, gainChordTone][channel].outputVolume
    }

    /// Nur Tests: Steuerseite für `seconds` belegen (verzögerte Queue nachstellen).
    func holdGraphForTest(seconds: Double) {
        graphQueue.async { Thread.sleep(forTimeInterval: seconds) }
    }

    // MARK: – Inserts (R8-3a)

    /// Main: eine Insert-Instanz wurde entladen (Lebenszyklus, unabhängig
    /// vom neuesten Wunsch im Fenster, R8-3b).
    var onInsertRetired: ((UInt64) -> Void)?

    /// Belegung eines Kanalzugs setzen (bis 4 Effekte, nil = leer). Läuft auf
    /// der Steuerseite; `completion` auf Main. Ohne Rampe (oder MIDI-Ausgang)
    /// meldet der Kanal alle gewünschten Slots als nicht verfügbar.
    func setInserts(channel: Int, _ descs: [AudioComponentDescription?],
                    completion: @escaping (InsertChain.Result) -> Void) {
        setInserts(channel: channel, specs: descs.map { $0.map { InsertChain.InsertSpec(desc: $0) } },
                   completion: completion)
    }

    // MARK: – Quellwechsel (R8-3d)

    /// Quelle eines Kanals.
    enum SourceChoice {
        case synth
        case instrument(InstrumentBinding)
    }

    /// Quelle wechseln — eine Transaktion (Vertrag `latest_codex.md`):
    /// Befehlsseite: Route ohne Quelle (neue Generation), Schnitt mit
    /// Quittung an die alte Quelle; Steuerseite (seriell mit allen
    /// Kettenaufträgen): bestätigte Stille → alte Quelle quittiert den
    /// Schnitt (AU zusätzlich CC 120 hinter der Stille) → umverbinden;
    /// danach Route auf die neue Quelle; eine alte Instrument-Bindung wird
    /// erst nach geschlossenem Tor abgebaut. `completion` auf Main mit dem
    /// verbundenen Stand. Sperre und Lösen im Notenbuch macht der Aufrufer
    /// davor, Freigabe danach (`SourceSwitchFlow`).
    func switchSource(channel c: Int, to choice: SourceChoice,
                      completion: @escaping (InsertChain.Result?) -> Void) {
        let done = Handoff(completion)
        let synth = synthNode(forChannel: c)
        let pushParams: () -> Void = { [weak self] in                   // Main: Synth-Rückkehr
            guard let self, let synth, let cfg = self.lastConfig(channel: c) else { return }
            self.pushSynthParams(from: cfg, to: synth)
        }
        let finishMain = Handoff { (result: InsertChain.Result?) in
            if case .synth = choice { pushParams() }                    // vor der ersten Note
            done.value(result)
        }
        let job = GraphJob { [self] in
            // Ohne Synth-Knoten (Engine-Start gescheitert, Codex 2ca1dce P1):
            // kein Graph, nichts herstellbar — Fehlerergebnis statt Zugriff.
            guard let synth, let synthSource = synth.sourceNode as AVAudioSourceNode?,
                  synthSource.engine === engine else {
                return DispatchQueue.main.async { finishMain.value(nil) }
            }
            guard let chain = insertChains[c] else {
                // Ohne Kanalrampe (Codex db504ea/a4a5241 P2): kein Umbau. Der
                // Synth ist der einzige mögliche Stand — gewünscht und mit
                // geprüfter Direktkante wird er (wieder) geroutet, auch nach
                // einer Stummschaltung, die die Route entfernt hat; die
                // Klangparameter gehen auf Main vor der Freigabe hinein.
                guard case .synth = choice,
                      !engine.outputConnectionPoints(for: synthSource, outputBus: 0).isEmpty else {
                    return DispatchQueue.main.async { finishMain.value(nil) }
                }
                let table = routes
                commandQueue.sync {
                    if table.route(c)?.target !== synth { table.finish(c, synth) }
                }
                let r = InsertChain.Result(slots: Array(repeating: .empty, count: InsertChain.maxSlots),
                                           error: nil, latency: 0)
                return DispatchQueue.main.async { finishMain.value(r) }
            }
            let table = routes
            let (old, cutID): (NoteTarget?, Int64) = commandQueue.sync {
                let old = table.beginSwitch(c)
                return (old, old?.requestCutAcked() ?? 0)
            }
            let node: AVAudioNode
            let target: NoteTarget
            switch choice {
            case .synth:
                node = synthSource; target = synth
            case .instrument(let b):
                if b.unit.engine !== engine { engine.attach(b.unit) }
                b.install()
                node = b.unit; target = b
            }
            let quiesce: InsertChain.Quiesce = { [self] pulled, then in
                // Unverbundene Altquelle (kein Signalweg, Codex 0173821 P1):
                // nicht hörbar und quittiert nie. Synth: Stille vormerken (wirkt
                // vor dem nächsten Ausschnitt, falls er je wieder gezogen wird);
                // eine Bindung wird ohnehin abgebaut.
                guard pulled else {
                    if let os = old as? SynthNode { _ = commandQueue.sync { os.requestSilence() } }
                    return then()
                }
                let faulted = { (old as? InstrumentBinding)?.isFaulted ?? false }
                waitUntil({ (old?.isCutAcked(cutID) ?? true) || faulted() }) { [self] in
                    if let os = old as? SynthNode {                        // Ausklang hinter der Stille beenden
                        let id = commandQueue.sync { os.requestSilence() }
                        return waitUntil({ os.isSilenceAcked(id) }, then: then)
                    }
                    // Gestörte Bindung: Rampe ist zu, sie wird abgebaut —
                    // ihre Quittung käme nie (Codex 0173821 P1).
                    guard let ob = old as? InstrumentBinding, !ob.isFaulted else { return then() }
                    let off = commandQueue.sync { ob.requestSoundOff() }   // hinter der Stille
                    waitUntil({ ob.isAcked(soundOff: off) || ob.isFaulted }, then: then)
                }
            }
            chain.replaceSource(node, keeper: target as? InstrumentBinding, quiesce: quiesce) { [self] result in
                if result.slots == nil {                                 // überholt: alte Quelle gilt
                    if let old { commandQueue.sync { table.finish(c, old) } }
                    if case .instrument(let b) = choice, b !== old as AnyObject { retireBinding(b) }
                    return DispatchQueue.main.async { finishMain.value(nil) }
                }
                commandQueue.sync { table.finish(c, target) }
                if let nb = target as? InstrumentBinding { watchFault(nb, channel: c) }
                if let ob = old as? InstrumentBinding, ob !== target as AnyObject { retireBinding(ob) }
                DispatchQueue.main.async { finishMain.value(result) }
            }
        }
        graphQueue.async { job.run() }
    }

    func muteChannel(_ c: Int, done: @escaping () -> Void) {
        let handoff = Handoff(done)
        let job = GraphJob { [self] in
            if let chain = insertChains[c] {
                chain.mute()
            } else {
                // Ohne Rampe nichts stumm zu schalten: Kanal aus dem
                // Notenrouting nehmen (keine Quelle, neue Generation) und
                // schneiden — es kommt keine Note mehr an (Codex db504ea P2).
                let table = routes
                commandQueue.sync { table.beginSwitch(c)?.allNotesOff() }
            }
            DispatchQueue.main.async { handoff.value() }
        }
        graphQueue.async { job.run() }
    }

    /// Steuerseite: warten, bis `cond` gilt — solange die Engine läuft (ohne
    /// Render quittiert nichts, dann ist auch nichts hörbar).
    private func waitUntil(_ cond: @escaping () -> Bool, then: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(graphQueue))
        if cond() || !engine.isRunning { return then() }
        let job = GraphJob { [self] in waitUntil(cond, then: then) }
        graphQueue.asyncAfter(deadline: .now() + .milliseconds(2)) { job.run() }
    }

    /// Alte Bindung abbauen: Tor zu, laufende Aufrufe abwarten, Beobachter
    /// entfernen, abhängen, freigeben (Steuerseite).
    private func retireBinding(_ b: InstrumentBinding) {
        b.close(on: graphQueue) { [self] in
            engine.disconnectNodeOutput(b.unit)
            b.removeObserver()
            if b.unit.engine === engine { engine.detach(b.unit) }
            onBindingRetired?(b)
        }
    }

    /// Format der Kanalquellen (Steuerseite; gesetzt beim Aufbau).
    private var sourceFormat: AVAudioFormat?

    /// Instrument laden (R8-3d): instanziieren (auf Main, Frist),
    /// Zustand, Stereo-Ausgang im Kanalformat, Bindung an die Uhr. Nichts
    /// wird angehängt — das macht erst `switchSource`. `completion` auf Main.
    func makeInstrument(_ desc: AudioComponentDescription, state: Data?, deadline: TimeInterval = 10,
                        completion: @escaping (Result<InstrumentBinding, InstrumentLoadError>) -> Void) {
        let done = Handoff(completion)
        guard desc.componentType == kAudioUnitType_MusicDevice else {
            return DispatchQueue.main.async { done.value(.failure(.init("kein Instrument"))) }
        }
        let fmt: AVAudioFormat? = graphQueue.sync { sourceFormat }
        guard let fmt, let clock = audioClock else {
            return DispatchQueue.main.async { done.value(.failure(.init("Audio nicht bereit"))) }
        }
        // Absolute, monotone Frist ab Auftrag (Codex 05dbfd4): geprüft vor
        // dem Start, vor Zustand/Format und bei der Annahme — unabhängig
        // davon, wann der Timer auf Main zum Zug kommt. Der Timer bleibt auf
        // Main: sein Abschluss kann ein Plugin halten, und Plugins mit
        // Oberfläche verlangen die Freigabe auf Main (Prüflauf: Cardinal).
        let ticket = LoadTicket(deadline: deadline)
        // Auf Main instanziieren (Prüflauf R8-3d: Cardinal legt beim Laden
        // ein Fenster an; abseits von Main bricht AppKit ab). Ein synchrones
        // AUv2 hält Main bis zur Rückkehr an; die Frist begrenzt nur die
        // Annahme des Ergebnisses.
        DispatchQueue.main.async {
            guard !ticket.expired else { return }
            AVAudioUnit.instantiate(with: desc, options: []) { unit, error in
              deliverPluginOnMain(unit, error) { unit, error in
                // Ab hier gehört die Instanz dem Main-Register (auch verworfene).
                let plugin = unit.map(PluginHandle.init)
                if ticket.expired { return }                           // später Rückruf: nicht vorbereiten
                var outcome: Result<InstrumentBinding, InstrumentLoadError>
                if let plugin {
                    let au = plugin.node.auAudioUnit
                    if let state, let reason = InsertChain.restore(state, into: au) {
                        outcome = .failure(.init(reason))
                    } else if au.outputBusses.count == 0 {
                        outcome = .failure(.init("kein Ausgang"))
                    } else {
                        do {
                            if au.renderResourcesAllocated { au.deallocateRenderResources() }
                            try au.outputBusses[0].setFormat(fmt)
                            outcome = InstrumentBinding(plugin: plugin, clock: clock, sampleRate: fmt.sampleRate)
                                .map { .success($0) } ?? .failure(.init("nimmt keine MIDI-Ereignisse an"))
                        } catch {
                            outcome = .failure(.init("Format nicht unterstützt (Stereo \(Int(fmt.sampleRate)) Hz)"))
                        }
                    }
                } else {
                    outcome = .failure(.init(error.map { "Laden: \($0.localizedDescription)" } ?? "Laden fehlgeschlagen"))
                }
                guard ticket.claimInTime() else { return }             // Frist verstrichen: verwerfen
                let box = Handoff { outcome }
                DispatchQueue.main.async { done.value(box.value()) }
              }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) {
            guard ticket.claim() else { return }
            done.value(.failure(.init("Laden dauert zu lange")))
        }
    }

    #if DEBUG
    /// Nur Tests: Rampen dieser Kanäle scheitern beim Aufbau (vor `init`).
    nonisolated(unsafe) static var failFadesForTest: Set<Int> = []
    /// Nur Tests: `engine.start()` scheitert beim Aufbau (vor `init`).
    nonisolated(unsafe) static var failStartForTest = false
    #endif

    /// Frist für die Panic-Quittung einer Instrument-Quelle.
    var panicAckTimeout: TimeInterval = 0.3
    /// Haltezeit nach ausdrücklichem Notaus, ab quittierter Stille (Startwert
    /// für die Hörprobe, Codex-Planprüfung).
    var panicSilenceHold: TimeInterval = 0.3
    /// Kanal stumm gehalten, weil die Quelle Panic nicht quittierte (Main).
    var onChannelMuted: ((Int) -> Void)?
    /// Stummschaltung durch einen vollzogenen Quellwechsel aufgehoben (Main).
    var onChannelUnmuted: ((Int) -> Void)?
    /// Tests: Kanal stumm gehalten?
    func isMutedForTest(channel c: Int) -> Bool { graphQueue.sync { insertChains[c]?.isMuted ?? false } }

    /// Nur Tests/Diagnose: nach dem Abbau einer Bindung (Steuerseite).
    var onBindingRetired: ((InstrumentBinding) -> Void)?

    private func lastConfig(channel c: Int) -> ChannelFXConfig? {
        switch c {
        case 0: return lastChordCfg
        case 1: return lastBassCfg
        case 2: return lastMelodyCfg
        case 3: return lastChordToneCfg
        default: return nil
        }
    }

    /// Aktuelle Quelle eines Kanals (Tests).
    func sourceForTest(channel c: Int) -> AVAudioNode? {
        graphQueue.sync { insertChains[c]?.currentSourceForTest }
    }

    // MARK: – Projekt-Racks (R8-3c)

    /// Vorbereitete Racks (vier Kanäle); Knoten losgelöst, nicht angehängt.
    /// Besitzwechsel genau einmal und gesperrt (Codex 0804646 P2): `discard`
    /// (Main) und `take` (Steuerseite) leeren die Nutzlast — die Hülle hält
    /// danach keinen Handle mehr, egal wie lange sie lebt.
    final class PreparedRacks: @unchecked Sendable {   // Nutzlast und Stand nur unter `lock`
        private let lock = NSLock()
        private var channels: [[InsertChain.PreparedSlot]]
        private var consumed = false
        init(_ c: [[InsertChain.PreparedSlot]]) { channels = c }
        /// Überholte Vorbereitung freigeben (höchstens einmal). Die Handles
        /// enden mit diesem Aufruf (Instanzen auf Main, `PluginRegistry`).
        func discard() {
            let dropped = takeOnce()
            withExtendedLifetime(dropped) {}                            // außerhalb der Sperre loslassen
        }
        fileprivate func take() -> [[InsertChain.PreparedSlot]]? { takeOnce() }
        private func takeOnce() -> [[InsertChain.PreparedSlot]]? {
            lock.lock(); defer { lock.unlock() }
            guard !consumed else { return nil }
            consumed = true
            let out = channels
            channels = []
            return out
        }
        /// Nur Tests: noch gehaltene Slots.
        var heldSlotCountForTest: Int { lock.lock(); defer { lock.unlock() }; return channels.joined().count }
    }

    /// Projekt-Racks losgelöst vorbereiten (frisch laden, Zustand, Format);
    /// alte Welt und Ketten laufen weiter. `completion` auf Main.
    func prepareRacks(_ specs: [[InsertChain.InsertSpec?]], deadline: TimeInterval = 5,
                      completion: @escaping (PreparedRacks) -> Void) {
        let done = Handoff(completion)
        let job = GraphJob { [self] in
            guard let format = insertFormat else {
                return DispatchQueue.main.async { done.value(PreparedRacks(Array(repeating: [], count: 4))) }
            }
            let collected = RackCollector(count: 4)
            let group = DispatchGroup()
            for ch in 0..<4 {
                group.enter()
                InsertChain.prepareDetached(ch < specs.count ? specs[ch] : [], format: format, deadline: deadline,
                                            queue: graphQueue) { slots in
                    collected.set(ch, slots); group.leave()
                }
            }
            group.notify(queue: .main) { done.value(PreparedRacks(collected.all)) }
        }
        graphQueue.async { job.run() }
    }

    /// Vorbereitete Racks übernehmen: auf der Steuerseite nach allen zuvor
    /// eingereichten Knotenwerten; je Kanal Umbau mit Rampe, Prüfung und
    /// Rückfall. Überholt laufende interaktive Aufträge. `completion` auf
    /// Main mit dem tatsächlich verbundenen Stand je Kanal (nil = kein
    /// Kanalzug, z. B. ohne Rampe).
    func commitRacks(_ racks: PreparedRacks, completion: @escaping ([InsertChain.Result?]) -> Void) {
        let done = Handoff(completion)
        let job = GraphJob { [self] in
            guard var channels = racks.take() else {
                return DispatchQueue.main.async { done.value(Array(repeating: nil, count: 4)) }
            }
            let collected = ResultCollector(count: 4)
            let group = DispatchGroup()
            for ch in 0..<4 {
                let slots = ch < channels.count ? channels[ch] : []
                if ch < channels.count { channels[ch] = [] }                 // Besitz an Kette bzw. hier enden lassen
                guard let chain = insertChains[ch] else { continue }      // ohne Kette: Handles enden hier
                group.enter()
                chain.applyPrepared(slots) { result in
                    collected.set(ch, result); group.leave()
                }
            }
            group.notify(queue: .main) { done.value(collected.all) }
        }
        graphQueue.async { job.run() }
    }

    /// Wie oben, mit Zustand/`fresh` je Slot (R8-3c).
    func setInserts(channel: Int, specs: [InsertChain.InsertSpec?],
                    completion: @escaping (InsertChain.Result) -> Void) {
        let done = Handoff(completion)                 // läuft nur auf Main
        let job = GraphJob { [self] in
            guard let chain = insertChains[channel] else {
                let slots = specs.prefix(InsertChain.maxSlots).map {
                    $0 == nil ? InsertChain.SlotState.empty : .unavailable(reason: "Kanalzug ohne Umbau-Rampe")
                }
                return DispatchQueue.main.async {
                    done.value(.init(slots: Array(slots), error: "Kanalzug ohne Umbau-Rampe", latency: 0))
                }
            }
            chain.apply(specs: specs) { result in DispatchQueue.main.async { done.value(result) } }
        }
        graphQueue.async { job.run() }
    }

    /// Nur Tests: Insert-Kette eines Kanals auf der Steuerseite bearbeiten.
    func withInsertChainForTest<T>(_ channel: Int, _ body: (InsertChain) -> T) -> T? {
        graphQueue.sync { insertChains[channel].map(body) }
    }

    /// Nur Tests: Befehlsschlange abwarten.
    func flushCommandsForTest() { commandQueue.sync {} }
    /// Nur Tests: Block auf der Befehlsseite ausführen (synchron).
    func runOnCommandQueueForTest(_ body: () -> Void) { commandQueue.sync(execute: body) }
    /// Nur Tests: Block auf der Befehlsseite einreihen (asynchron).
    func runOnCommandQueueForTestAsync(_ body: @escaping () -> Void) {
        let job = GraphJob(body)
        commandQueue.async { job.run() }
    }

    // MARK: – Graph-Aufbau

    /// Stereo mit der Rate der Ausgabe; ohne gültige Rate 44,1 kHz (wie bisher).
    static func chainFormat(offline: AVAudioFormat?, outputRate: Double) -> AVAudioFormat {
        let rate = offline?.sampleRate ?? (outputRate > 0 ? outputRate : 44_100)
        return AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    }

    /// Nur Tests: Abtastraten aller Knoten des Kanalzugs (Ein- und Ausgang),
    /// aller verbundenen Eingänge des Hauptmixers und der Ausgabe.
    var graphSampleRatesForTest: Set<Double> { graphQueue.sync { graphSampleRates() } }

    private func graphSampleRates() -> Set<Double> {
        var nodes: [AVAudioNode] = [synthChord.sourceNode, synthBass.sourceNode, synthMelody.sourceNode,
                                    synthChordTone.sourceNode, deepSpaceReturn.sourceNode]
        if let clockNode { nodes.append(clockNode) }
        nodes += channelFades.compactMap { $0 } as [AVAudioNode]
        nodes += [
                                    gainChord, gainBass, gainMelody, gainChordTone, compressorBass,
                                    delay1Chord, delay1Bass, delay1Melody, delay1ChordTone,
                                    sumChord, sumBass, sumMelody, sumChordTone,
                                    reverbChord, reverbBass, reverbMelody, reverbChordTone,
                                    sharedEchoSendBus, sharedSpaceSendBus]
        var rates = Set<Double>()
        for n in nodes {
            rates.insert(n.outputFormat(forBus: 0).sampleRate)
            // Nur verbundene Eingänge (der Echo-Bus ist noch ungespeist).
            if n.numberOfInputs > 0, engine.inputConnectionPoint(for: n, inputBus: 0) != nil {
                rates.insert(n.inputFormat(forBus: 0).sampleRate)
            }
        }
        let main = engine.mainMixerNode
        for bus in 0..<main.numberOfInputs where engine.inputConnectionPoint(for: main, inputBus: bus) != nil {
            rates.insert(main.inputFormat(forBus: bus).sampleRate)
        }
        rates.insert(main.outputFormat(forBus: 0).sampleRate)
        rates.insert(engine.outputNode.inputFormat(forBus: 0).sampleRate)
        rates.insert(engine.outputNode.outputFormat(forBus: 0).sampleRate)
        return rates
    }

    private func setupGraph() {

        // ── 0. Ein Format für den ganzen Kanalzug (R8-2b) ────────────────────
        //
        // Synths, Kanalzüge und Raum laufen mit der Rate der Engine-Ausgabe.
        // Mit `format: nil` übernahmen die Mixer ihr Standardformat (44,1 kHz):
        // jede Quelle wurde dann einzeln 48 → 44,1 kHz gewandelt und im
        // Hauptmixer zurück — doppelte Wandlung, und jeder Synth bekam über
        // seinen eigenen Wandler eine eigene Sampelzeit (live gemessen: bis
        // zu 42 Samples Versatz). So sehen alle vier Synths dieselbe Domäne.
        let chainFormat = Self.chainFormat(offline: offlineFormat,
                                           outputRate: engine.outputNode.outputFormat(forBus: 0).sampleRate)
        sourceFormat = chainFormat

        // ── 0b. Uhr und Uhrknoten (R8-3a) ────────────────────────────────────
        //
        // Der Uhrknoten hängt als ERSTER Eingang am Hauptmixer (Bus 0): er
        // wird je Zyklus vor den Kanälen gezogen, die Folger-Synths sehen den
        // Schnappschuss desselben Zyklus (wie zuvor CH0 an Bus 0). Er gibt
        // nur Stille aus und wird nie umverbunden.
        insertFormat = chainFormat
        let clock = AudioClockPublisher(sampleRate: chainFormat.sampleRate)
        audioClock = clock
        let clockSource = AVAudioSourceNode(format: chainFormat) { isSilence, timestamp, frameCount, outputData in
            let ts = timestamp.pointee
            let sampleTime: Int64? = ts.mFlags.contains(.sampleTimeValid) ? Int64(ts.mSampleTime) : nil
            let hostTime: UInt64? = ts.mFlags.contains(.hostTimeValid) ? ts.mHostTime : nil
            _ = clock.publish(sampleTime: sampleTime, hostTime: hostTime, frameCount: Int(frameCount))
            for buffer in UnsafeMutableAudioBufferListPointer(outputData) {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            isSilence.pointee = true
            return noErr
        }
        clockNode = clockSource
        engine.attach(clockSource)
        engine.connect(clockSource, to: engine.mainMixerNode, format: chainFormat)

        // ── 0c. Umbau-Rampen je Kanal (R8-3a) ────────────────────────────────
        for ch in 0..<4 {
            do {
                #if DEBUG
                if Self.failFadesForTest.contains(ch) { throw NSError(domain: "Test", code: 1) }
                #endif
                let fade = try ChannelFade.makeNode(sampleRate: chainFormat.sampleRate)
                try fade.auAudioUnit.inputBusses[0].setFormat(chainFormat)
                try fade.auAudioUnit.outputBusses[0].setFormat(chainFormat)
                engine.attach(fade)
                channelFades[ch] = fade
            } catch {
                print("[AudioEngine] ⚠️ Umbau-Rampe CH\(ch) nicht verfügbar: \(error)")
            }
        }

        // ── 1. Alle statischen Nodes registrieren ────────────────────────────
        let allNodes: [AVAudioNode] = [
            gainChord,  gainBass,  gainMelody,  gainChordTone,
            compressorBass,   // CH 1 – zwischen gainBass und Delay-Sends
            delay1SendChord,      delay2SendChord,      delay3SendChord,
            delay1Chord,          delay2Chord,          delay3Chord,
            delay1SendBass,       delay2SendBass,       delay3SendBass,
            delay1Bass,           delay2Bass,           delay3Bass,
            delay1SendMelody,     delay2SendMelody,     delay3SendMelody,
            delay1Melody,         delay2Melody,         delay3Melody,
            delay1SendChordTone,  delay2SendChordTone,  delay3SendChordTone,
            delay1ChordTone,      delay2ChordTone,      delay3ChordTone,
            sumChord,  sumBass,  sumMelody,  sumChordTone,
            reverbChord, reverbBass, reverbMelody, reverbChordTone,
            sharedEchoSendBus, sharedSpaceSendBus
        ]
        for node in allNodes { engine.attach(node) }

        // Rampe → Kanal-Gain (Schritt 0c), jetzt da die Gains angehängt sind.
        let gains = [gainChord, gainBass, gainMelody, gainChordTone]
        for ch in 0..<4 {
            if let fade = channelFades[ch] { engine.connect(fade, to: gains[ch], format: chainFormat) }
        }

        // ── 2. Chord-Pfad (CH 0) ─────────────────────────────────────────────
        engine.connect(gainChord, to: [
            AVAudioConnectionPoint(node: sumChord,        bus: 0),
            AVAudioConnectionPoint(node: delay1SendChord, bus: 0),
            AVAudioConnectionPoint(node: delay2SendChord, bus: 0),
            AVAudioConnectionPoint(node: delay3SendChord, bus: 0)
        ], fromBus: 0, format: chainFormat)
        engine.connect(delay1SendChord, to: delay1Chord,  format: chainFormat)
        engine.connect(delay2SendChord, to: delay2Chord,  format: chainFormat)
        engine.connect(delay3SendChord, to: delay3Chord,  format: chainFormat)
        engine.connect(delay1Chord,     to: sumChord,     format: chainFormat)
        engine.connect(delay2Chord,     to: sumChord,     format: chainFormat)
        engine.connect(delay3Chord,     to: sumChord,     format: chainFormat)
        engine.connect(sumChord,        to: reverbChord,           format: chainFormat)
        engine.connect(reverbChord,     to: engine.mainMixerNode,  format: chainFormat)

        // ── 3. Bass-Pfad (CH 1) ───────────────────────────────────────────────
        //
        // Signalfluss:
        //   gainBass → compressorBass → [sumBass (Dry) + delay1/2/3SendBass]
        //                                     ↓                  ↓
        //                                  sumBass ←── delays ───┘
        //                                     ↓
        //                                 reverbBass → mainMixerNode
        engine.connect(gainBass, to: compressorBass, format: chainFormat)
        engine.connect(compressorBass, to: [
            AVAudioConnectionPoint(node: sumBass,        bus: 0),
            AVAudioConnectionPoint(node: delay1SendBass, bus: 0),
            AVAudioConnectionPoint(node: delay2SendBass, bus: 0),
            AVAudioConnectionPoint(node: delay3SendBass, bus: 0)
        ], fromBus: 0, format: chainFormat)
        engine.connect(delay1SendBass, to: delay1Bass,  format: chainFormat)
        engine.connect(delay2SendBass, to: delay2Bass,  format: chainFormat)
        engine.connect(delay3SendBass, to: delay3Bass,  format: chainFormat)
        engine.connect(delay1Bass,     to: sumBass,     format: chainFormat)
        engine.connect(delay2Bass,     to: sumBass,     format: chainFormat)
        engine.connect(delay3Bass,     to: sumBass,     format: chainFormat)
        engine.connect(sumBass,        to: reverbBass,           format: chainFormat)
        engine.connect(reverbBass,     to: engine.mainMixerNode, format: chainFormat)

        // ── 4. Melody-Pfad (CH 2) ─────────────────────────────────────────────
        engine.connect(gainMelody, to: [
            AVAudioConnectionPoint(node: sumMelody,        bus: 0),
            AVAudioConnectionPoint(node: delay1SendMelody, bus: 0),
            AVAudioConnectionPoint(node: delay2SendMelody, bus: 0),
            AVAudioConnectionPoint(node: delay3SendMelody, bus: 0)
        ], fromBus: 0, format: chainFormat)
        engine.connect(delay1SendMelody, to: delay1Melody,  format: chainFormat)
        engine.connect(delay2SendMelody, to: delay2Melody,  format: chainFormat)
        engine.connect(delay3SendMelody, to: delay3Melody,  format: chainFormat)
        engine.connect(delay1Melody,     to: sumMelody,     format: chainFormat)
        engine.connect(delay2Melody,     to: sumMelody,     format: chainFormat)
        engine.connect(delay3Melody,     to: sumMelody,     format: chainFormat)
        engine.connect(sumMelody,        to: reverbMelody,         format: chainFormat)
        engine.connect(reverbMelody,     to: engine.mainMixerNode, format: chainFormat)

        // ── 5. ChordTone-Pfad (CH 3) ──────────────────────────────────────────
        //
        // Vollständig unabhängiger Kanalzug — keine Kopplung zu CH 0 (Chord).
        engine.connect(gainChordTone, to: [
            AVAudioConnectionPoint(node: sumChordTone,        bus: 0),
            AVAudioConnectionPoint(node: delay1SendChordTone, bus: 0),
            AVAudioConnectionPoint(node: delay2SendChordTone, bus: 0),
            AVAudioConnectionPoint(node: delay3SendChordTone, bus: 0)
        ], fromBus: 0, format: chainFormat)
        engine.connect(delay1SendChordTone, to: delay1ChordTone,  format: chainFormat)
        engine.connect(delay2SendChordTone, to: delay2ChordTone,  format: chainFormat)
        engine.connect(delay3SendChordTone, to: delay3ChordTone,  format: chainFormat)
        engine.connect(delay1ChordTone,     to: sumChordTone,     format: chainFormat)
        engine.connect(delay2ChordTone,     to: sumChordTone,     format: chainFormat)
        engine.connect(delay3ChordTone,     to: sumChordTone,     format: chainFormat)
        engine.connect(sumChordTone,        to: reverbChordTone,        format: chainFormat)
        engine.connect(reverbChordTone,     to: engine.mainMixerNode,   format: chainFormat)

        // ── 5b. Gemeinsame Echo-/Space-Send-Busse (S-07a) ────────────────────
        //
        // Beide Busse sind an mainMixerNode angeschlossen, aber in dieser
        // Runde von keinem Kanal gespeist — kein Kanal verbindet sich hier
        // hinein. Stiller, vorbereiteter Graph-Rand fuer S-07b/S-08.
        engine.connect(sharedEchoSendBus,  to: engine.mainMixerNode, format: chainFormat)
        engine.connect(sharedSpaceSendBus, to: engine.mainMixerNode, format: chainFormat)

        // ── 6. Kompressor CH1 — Startwerte ───────────────────────────────────
        //
        // Parameter via AudioUnitSetParameter mit Raw-IDs (SDK-versionsunabhängig).
        // Benannte Konstanten (kDynamicsProcessorParam_*) wurden in neueren SDKs umbenannt;
        // Raw-Integer-IDs aus AudioToolbox/AudioUnitParameters.h sind stabil:
        //   ID 0 – Threshold      → −20 dB   (Range: −40…+20)
        //   ID 1 – HeadRoom       →   5 dB   (Range: 0.1…40)
        //   ID 2 – ExpansionRatio →   1.0    (Range: 1…50; 1.0 = kein Gate)
        //   ID 4 – AttackTime     →   0.020 s (Range: 0.0001…0.2)
        //   ID 5 – ReleaseTime    →   0.150 s (Range: 0.01…3.0)
        //   ID 6 – MasterGain     →  +6.0 dB (Range: −40…+40)
        let au = compressorBass.audioUnit
        AudioUnitSetParameter(au, 0, kAudioUnitScope_Global, 0, -20.0,  0)  // Threshold
        AudioUnitSetParameter(au, 1, kAudioUnitScope_Global, 0,   5.0,  0)  // HeadRoom
        AudioUnitSetParameter(au, 2, kAudioUnitScope_Global, 0,   1.0,  0)  // ExpansionRatio
        AudioUnitSetParameter(au, 4, kAudioUnitScope_Global, 0, 0.020,  0)  // AttackTime
        AudioUnitSetParameter(au, 5, kAudioUnitScope_Global, 0, 0.150,  0)  // ReleaseTime
        AudioUnitSetParameter(au, 6, kAudioUnitScope_Global, 0,   6.0,  0)  // MasterGain

        // ── 8. Delay wetDryMix = 100 % (alle vier Kanäle) ────────────────────
        for delay in [delay1Chord,      delay2Chord,      delay3Chord,
                      delay1Bass,       delay2Bass,       delay3Bass,
                      delay1Melody,     delay2Melody,     delay3Melody,
                      delay1ChordTone,  delay2ChordTone,  delay3ChordTone] as [AVAudioUnitDelay] {
            delay.wetDryMix = 100.0
        }

        // ── 7. Defaults anwenden ─────────────────────────────────────────────
        applyEffectConfigChord(.chordDefaults)
        applyEffectConfigBass(.bassDefaults)
        applyEffectConfigMelody(.melodyDefaults)
        applyEffectConfigChordTone(.chordToneDefaults)

        // ── 8. Engine starten ────────────────────────────────────────────────
        do {
            if let offlineFormat {
                try engine.enableManualRenderingMode(.offline, format: offlineFormat, maximumFrameCount: 4096)
            }
            #if DEBUG
            if Self.failStartForTest { throw NSError(domain: "Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "Teststart"]) }
            #endif
            try engine.start()
            print("[AudioEngine] gestartet. isRunning=\(engine.isRunning)")
        } catch {
            print("[AudioEngine] start() fehlgeschlagen: \(error.localizedDescription)")
            return
        }

        // ── 9. SynthNodes einhängen (nach engine.start(), echte sampleRate) ──
        // Synths rendern mit der Rate des Kanalzugs (Schritt 0) — Render- und
        // Verbindungsformat sind damit identisch, keine Wandlung an der Quelle.
        let sampleRate = chainFormat.sampleRate

        // Zeitgeber der Sampleuhr: der Uhrknoten (Schritt 0b) schreibt.
        clock.setOutputLatency(seconds: engine.outputNode.presentationLatency)

        // Gerätewechsel / Neukonfiguration: AVAudioEngine hält dabei an.
        // Alte Zeitbrücke verwerfen (neue Epoche, Anker sofort ungültig) und
        // die Engine neu starten. Der Kanalzug behält seine Rate; hat das neue
        // Gerät eine andere, wandelt der Hauptmixer einmal zentral (alle
        // Synths bleiben in einer Domäne). Ein vollständiger Neuaufbau mit
        // neuer Rate steht aus.
        // Meldung auf dem Thread des Posters; Epoche sofort (atomar), der
        // Neustart auf der Steuerseite — nie mitten in einem Umbau (R8-3a).
        let graphQueue = self.graphQueue
        let engineRef = GraphJob.WeakEngine(engine)
        let owner = GraphJob.WeakOwner(self)
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak clock] _ in
            clock?.requestNewEpoch()
            graphQueue.async {
                owner.engine?.restartCount += 1
                guard let engine = engineRef.engine, !engine.isRunning else { return }
                do {
                    try engine.start()
                    print("[AudioEngine] Konfigurationswechsel → neu gestartet, neue Epoche")
                } catch {
                    print("[AudioEngine] Neustart nach Konfigurationswechsel fehlgeschlagen: \(error.localizedDescription)")
                }
            }
        }

        // Alle vier Synths folgen der Uhr; Kanalzug: Synth → Rampe → Gain
        // (ohne Rampe direkt an den Gain).
        let synths = [synthChord, synthBass, synthMelody, synthChordTone]
        for ch in 0..<4 {
            synths[ch].prepare(sampleRate: sampleRate, spaceSendBus: spaceSendBus.lane(ch), clock: clock)
            engine.attach(synths[ch].sourceNode)
            let target: AVAudioNode = channelFades[ch] ?? gains[ch]
            engine.connect(synths[ch].sourceNode, to: target, format: chainFormat)
        }
        for ch in 0..<4 {
            guard let fadeNode = channelFades[ch], let fade = fadeNode.auAudioUnit as? ChannelFade else { continue }
            insertChains[ch] = InsertChain(engine: engine, source: synths[ch].sourceNode, fadeNode: fadeNode,
                                           fade: fade, format: chainFormat, queue: graphQueue,
                                           restarts: { [unowned self] in restartCount })
            let owner = GraphJob.WeakOwner(self)
            insertChains[ch]?.onRetire = { id in                         // Steuerseite → Main
                DispatchQueue.main.async { owner.engine?.onInsertRetired?(id) }
            }
            insertChains[ch]?.onUnmuted = {                              // Steuerseite → Main
                DispatchQueue.main.async { owner.engine?.onChannelUnmuted?(ch) }
            }
        }

        // ── 10. Gemeinsame Raumkette einhängen (W-03c) ───────────────────────
        //
        // Ebenfalls erst nach engine.start(), aus demselben Grund wie die
        // SynthNodes: die Kette wird für die echte Sample Rate bemessen.
        // Attach/Connect laufen hier auf dem Aufrufer-Thread des Graph-Aufbaus,
        // nie aus einem Rendercallback.
        deepSpaceReturn.prepare(sampleRate: sampleRate, clock: clock)
        engine.attach(deepSpaceReturn.sourceNode)
        engine.connect(deepSpaceReturn.sourceNode, to: sharedSpaceSendBus, format: chainFormat)

        isReady = true
        print("[AudioEngine] Bereit. sampleRate=\(sampleRate)  4 unabhängige Kanäle: CH0=synthChord  CH1=synthBass  CH2=synthMelody  CH3=synthChordTone")
    }

    // MARK: – SynthParams-Mapping
    //
    // Leitet Klangparameter aus ChannelFXConfig an SynthNode weiter.
    // Die Mapping-Logik liegt ausschließlich hier — SynthNode/AudioCoreVoice werten
    // ChannelFXConfig nicht aus.
    //
    // Attack: quadratische Kurve (Slider 0…1 → 1…2001 ms).
    //   Musikalische Begründung: kurze Attacks (1–50 ms) sind klanglich entscheidend;
    //   eine lineare Skala gibt ihnen nur 2.5 % des Slider-Weges.
    //   Quadratisch: erste 22 % des Sliders decken 0–100 ms ab (statt 0–440 ms).
    //   Formel: attackMs = attack² × 2000 + 1
    //
    // Decay / Release: lineare Umrechnung (Slider in physikalischen Sekunden).
    //   Slider-Range ist bereits in echten Zeiteinheiten (s), keine Kurve nötig —
    //   Anzeige und Verhalten bleiben konsistent: "0.500s" = 500ms.
    //
    // Sustain: linear (0…1), perceptuell korrekt.
    //
    // filterCutoff / filterResonance / waveform / unisonVoices / unisonDetune / unisonSpread:
    //   direkt übergeben (keine Transformation nötig).
    //
    // pan (Block A): wirkt nicht via SynthParams, sondern direkt auf gainX.pan (Mixer-Layer).

    private func synthParams(from cfg: ChannelFXConfig) -> SynthParams {
        // Attack: quadratische Kurve — feine Auflösung im musikalisch wichtigen Kurzbereich.
        let attackMs = max(1.0, pow(cfg.attack, 2.0) * 2000.0 + 1.0)

        return SynthParams(
            waveform:        cfg.waveform,
            attackMs:        attackMs,
            decayMs:         max(1.0,  cfg.decay   * 1000.0),
            sustain:         max(0.0,  min(cfg.sustain, 1.0)),
            releaseMs:       max(50.0, cfg.release * 1000.0),
            maxVoices:       16,
            filterCutoff:    max(0.0,  min(cfg.filterCutoff,    1.0)),
            filterResonance: max(0.0,  min(cfg.filterResonance, 1.0)),
            unisonVoices:    max(1,    cfg.unisonVoices),
            unisonDetune:    max(0.0,  cfg.unisonDetune),
            unisonSpread:    max(0.0,  min(cfg.unisonSpread, 1.0)),
            voiceEngine:     voiceEngine,
            // Space-Send (W-03c): Basispegel und Kanalfader getrennt — siehe
            // SynthParams. `spaceSendChannelGain` ist derselbe lineare
            // Faderwert, der unten auf `gainX.outputVolume` geht; damit ist
            // der Send post-fader wie ein Abgriff hinter dem Kanal-Gain
            // (`AudioGraphSendTopology`: `postGain`).
            spaceSend:            AudioEngine.provisionalSpaceSendLevel,
            spaceSendChannelGain: linearVolume(cfg.channelVolume),
            // Performance-Makros (W-05): global, nicht Teil der ChannelFXConfig.
            macros:               currentMacros
        )
    }

    /// Übergibt einen SynthParams-Snapshot an einen Kanal — serialisiert über
    /// commandQueue, wie alle SynthNode-Queue-Schreibzugriffe (F-02).
    /// Passt der Stand nicht in den vollen Ring, wird er nachgereicht (der
    /// `lastXCfg`-Cache hat ihn schon übernommen, ein zweiter Aufruf mit
    /// denselben Werten sendet nichts mehr — Codex-Review R8-UI-4, P2).
    private func pushSynthParams(from cfg: ChannelFXConfig, to synth: SynthNode) {
        // Ruhender Synth (Kanal spielt ein Instrument oder wechselt gerade):
        // nichts in seinen ungezogenen Ring — der `lastXCfg`-Stand geht bei
        // der Rückkehr genau einmal hinein (Codex 0173821 P2).
        guard routes.isRouted(synth) else { return }
        let params = synthParams(from: cfg)
        let owner = GraphJob.WeakOwner(self)                       // nur auf der Befehlsseite ausgepackt
        commandQueue.async {
            if !synth.updateParams(params) { owner.engine?.scheduleParamRetry(synth) }
        }
    }

    /// Synths mit laufender Wiedervorlage — nur auf `commandQueue` berührt.
    /// Der Ring hält je Kanal nur den neuesten wartenden Stand, also genügt
    /// eine Kette je Synth (Codex-Nachprüfung 916474e, P3).
    private var paramRetryPending = Set<ObjectIdentifier>()

    /// Auf `commandQueue`: alle 10 ms, bis der wartende Stand im Ring ist —
    /// höchstens 5 s (steht der Render-Thread, kein endloser Timer). Danach
    /// geht der Stand weiterhin vor dem nächsten Ereignis in den Ring.
    private func scheduleParamRetry(_ synth: SynthNode) {
        guard paramRetryPending.insert(ObjectIdentifier(synth)).inserted else { return }
        retryPendingParams(synth, attempt: 0)
    }

    private func retryPendingParams(_ synth: SynthNode, attempt: Int) {
        let owner = GraphJob.WeakOwner(self)                       // nur auf der Befehlsseite ausgepackt
        commandQueue.asyncAfter(deadline: .now() + .milliseconds(10)) {
            guard let self = owner.engine else { return }
            if synth.flushPendingParams() || attempt >= 499 {
                self.paramRetryPending.remove(ObjectIdentifier(synth))
            } else {
                self.retryPendingParams(synth, attempt: attempt + 1)
            }
        }
    }

    // MARK: – Stimmtyp umschalten (W-03b1)
    //
    // Der Wechsel reist als Feld im SynthParams-Snapshot. Weil der
    // `guard cfg != lastXCfg`-Cache unten sonst genau dieses Update schluckt
    // (die ChannelFXConfig hat sich ja nicht geändert), werden die vier
    // Snapshots hier direkt neu gebildet und gesendet — an der Cache-Logik
    // vorbei, aber über denselben commandQueue-Weg.
    //
    // Vor dem ersten applyEffectConfig* ist noch kein Kanal konfiguriert;
    // dann genügt das gesetzte Feld, weil der nächste applyEffectConfig* den
    // neuen Wert ohnehin mitträgt.

    func applyVoiceEngine(_ engine: SynthVoiceEngine) {
        guard engine != voiceEngine else { return }
        voiceEngine = engine
        dbg("voiceEngine → \(engine)")

        if let cfg = lastChordCfg     { pushSynthParams(from: cfg, to: synthChord) }
        if let cfg = lastBassCfg      { pushSynthParams(from: cfg, to: synthBass) }
        if let cfg = lastMelodyCfg    { pushSynthParams(from: cfg, to: synthMelody) }
        if let cfg = lastChordToneCfg { pushSynthParams(from: cfg, to: synthChordTone) }
    }

    // MARK: – Performance-Makros anwenden (W-05)
    //
    // Derselbe Bau wie `applyVoiceEngine` und aus demselben Grund: die vier
    // Snapshots werden direkt neu gebildet, weil der `guard cfg != lastXCfg`-
    // Cache in applyEffectConfig* genau dieses Update schlucken würde — die
    // ChannelFXConfig hat sich ja nicht geändert. Der Weg über commandQueue
    // bleibt derselbe, der SPSC-Vertrag damit unberührt.
    //
    // ── Warum GENAU VIER paramUpdate-Ereignisse je Aufruf ────────────────
    //
    // Eines pro SynthNode, weil jeder Kanal seine eigene NoteEventQueue hat.
    // Das ist zugleich der Multiplikator, der die CC-Flut aus Teil 3 des
    // Handoffs gefährlich macht: ein ungebremster CC-Strom von 127 Werten pro
    // Sekunde und Regler erzeugt hier 508 paramUpdates pro Sekunde, bei vier
    // gleichzeitig bewegten Reglern 2.032. Jedes davon lässt
    // `VoicePool.applyParams` im Audio-Callback über bis zu 16 Stimmen
    // laufen. Die Drosselung sitzt deshalb VOR dieser Methode, im
    // `MIDIMacroCoalescer` — hier wird bewusst nicht noch einmal gefiltert,
    // damit es genau eine Stelle mit dieser Verantwortung gibt.
    //
    // Nur vom Main Thread aufrufen.

    func applyMacroValues(_ macros: AudioCoreMacroValues) {
        guard macros != currentMacros else { return }
        currentMacros = macros

        // GENAU EINMAL pro Sitzung. Ausdrücklich kein Log pro Update: bei bis
        // zu 50 Ausgaben pro Sekunde wäre das eine zweite Flut, diesmal auf
        // stdout. Die eine Zeile beantwortet die Frage, die man am Instrument
        // wirklich hat — „kommt mein Regler überhaupt an?" — und schweigt
        // danach.
        if !hasLoggedFirstMacroUpdate {
            hasLoggedFirstMacroUpdate = true
            dbg("Makro-Eingang aktiv (erste CC-Zuweisung angekommen)")
        }

        if let cfg = lastChordCfg     { pushSynthParams(from: cfg, to: synthChord) }
        if let cfg = lastBassCfg      { pushSynthParams(from: cfg, to: synthBass) }
        if let cfg = lastMelodyCfg    { pushSynthParams(from: cfg, to: synthMelody) }
        if let cfg = lastChordToneCfg { pushSynthParams(from: cfg, to: synthChordTone) }
    }

    // MARK: – Volume-Mapping (logarithmisch)
    //
    // AVAudioMixerNode.outputVolume ist eine lineare Amplitude-Skala.
    // Lineares Mapping von UI-Wert (0…1) auf Amplitude ist psychoakustisch falsch:
    // Das Ohr arbeitet logarithmisch; 50 % linear klingt wie ca. −20 dB, nicht wie −6 dB.
    //
    // dB-basiertes Mapping: UI-Wert 0…1 → −60 dB … 0 dB → lineare Amplitude.
    //   volume = 0.0 → −60 dB → Amplitude ≈ 0 (praktisch stumm)
    //   volume = 0.5 → −30 dB → Amplitude ≈ 0.032 (halber Weg klingt wie −30 dB)
    //   volume = 1.0 →   0 dB → Amplitude = 1.0
    //
    // Kein Mapping-Bruch für bestehende Presets: Default-Werte (0.80, 0.85, 0.90)
    // liegen im Bereich −12 dB … −6 dB → praxisgerechte Arbeitspegel.
    //
    // Die UI zeigt weiterhin 0…100 % (keine Änderung an AppSettings oder PanelSlider).
    // Das Mapping liegt ausschließlich hier.

    /// Nur Tests: Pegelabbildung des Faders.
    func linearVolumeForTest(_ v: Float) -> Float { linearVolume(v) }

    private func linearVolume(_ v: Float) -> Float {
        let clamped: Float = max(0.0, min(v, 1.0))
        guard clamped > 0.0 else { return 0.0 }   // volume=0 → exakt stumm
        let minDb: Float = -60.0
        let db = minDb + (-minDb) * clamped        // −60 … 0 dB
        return pow(10.0, db / 20.0)
    }

    // MARK: – Effektkonfiguration
    //
    // Aufruf auf Main (Caches dort); die Knotenwerte gehen als Kopie an die
    // Steuerseite (R8-3a) — ein Umbau sieht damit nie einen halb gesetzten
    // Kanalzug, und der Fader berührt die Umbau-Rampe nicht.

    /// Auf der Steuerseite ausführen; im Aufbau (schon dort) sofort.
    private func onGraph(_ body: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: Self.graphKey) != nil { body(); return }
        let job = GraphJob(body)
        graphQueue.async { job.run() }
    }

    func applyEffectConfigChord(_ cfg: ChannelFXConfig) {
        guard cfg != lastChordCfg else { return }
        lastChordCfg = cfg
        let volume = linearVolume(cfg.channelVolume)
        onGraph { [self] in
            gainChord.outputVolume = volume
            gainChord.pan          = max(-1, min(cfg.pan, 1))
            applyFX(cfg,
                    send1: delay1SendChord, delay1: delay1Chord,
                    send2: delay2SendChord, delay2: delay2Chord,
                    send3: delay3SendChord, delay3: delay3Chord,
                    reverb: reverbChord)
        }
        pushSynthParams(from: cfg, to: synthChord)
    }

    func applyEffectConfigBass(_ cfg: ChannelFXConfig) {
        guard cfg != lastBassCfg else { return }
        lastBassCfg = cfg
        let volume = linearVolume(cfg.channelVolume)
        onGraph { [self] in
            gainBass.outputVolume = volume
            gainBass.pan          = max(-1, min(cfg.pan, 1))   // Bass sollte typischerweise zentriert bleiben
            applyFX(cfg,
                    send1: delay1SendBass, delay1: delay1Bass,
                    send2: delay2SendBass, delay2: delay2Bass,
                    send3: delay3SendBass, delay3: delay3Bass,
                    reverb: reverbBass)
        }
        pushSynthParams(from: cfg, to: synthBass)
    }

    func applyEffectConfigMelody(_ cfg: ChannelFXConfig) {
        guard cfg != lastMelodyCfg else { return }
        lastMelodyCfg = cfg
        let volume = linearVolume(cfg.channelVolume)
        onGraph { [self] in
            gainMelody.outputVolume = volume
            gainMelody.pan          = max(-1, min(cfg.pan, 1))
            applyFX(cfg,
                    send1: delay1SendMelody, delay1: delay1Melody,
                    send2: delay2SendMelody, delay2: delay2Melody,
                    send3: delay3SendMelody, delay3: delay3Melody,
                    reverb: reverbMelody)
        }
        pushSynthParams(from: cfg, to: synthMelody)
    }

    func applyEffectConfigChordTone(_ cfg: ChannelFXConfig) {
        guard cfg != lastChordToneCfg else { return }
        lastChordToneCfg = cfg
        let volume = linearVolume(cfg.channelVolume)
        onGraph { [self] in
            gainChordTone.outputVolume = volume
            gainChordTone.pan          = max(-1, min(cfg.pan, 1))
            applyFX(cfg,
                    send1: delay1SendChordTone, delay1: delay1ChordTone,
                    send2: delay2SendChordTone, delay2: delay2ChordTone,
                    send3: delay3SendChordTone, delay3: delay3ChordTone,
                    reverb: reverbChordTone)
        }
        pushSynthParams(from: cfg, to: synthChordTone)
    }

    private func applyFX(_ cfg: ChannelFXConfig,
                          send1: AVAudioMixerNode, delay1: AVAudioUnitDelay,
                          send2: AVAudioMixerNode, delay2: AVAudioUnitDelay,
                          send3: AVAudioMixerNode, delay3: AVAudioUnitDelay,
                          reverb: AVAudioUnitReverb) {
        dispatchPrecondition(condition: .onQueue(graphQueue))   // Vertrag R8-3a: nur Steuerseite
        send1.outputVolume = max(0, min(cfg.delay1Mix, 1))
        send1.pan          = max(-1, min(cfg.delay1Pan, 1))
        delay1.delayTime   = Double(max(0.001, min(cfg.delay1Time, 2.0)))
        delay1.feedback    = max(0, min(cfg.delay1Feedback, 1)) * 100.0

        send2.outputVolume = max(0, min(cfg.delay2Mix, 1))
        send2.pan          = max(-1, min(cfg.delay2Pan, 1))
        delay2.delayTime   = Double(max(0.001, min(cfg.delay2Time, 2.0)))
        delay2.feedback    = max(0, min(cfg.delay2Feedback, 1)) * 100.0

        send3.outputVolume = max(0, min(cfg.delay3Mix, 1))
        send3.pan          = max(-1, min(cfg.delay3Pan, 1))
        delay3.delayTime   = Double(max(0.001, min(cfg.delay3Time, 2.0)))
        delay3.feedback    = max(0, min(cfg.delay3Feedback, 1)) * 100.0

        let key = ObjectIdentifier(reverb)
        if cachedReverbPreset[key] != cfg.reverbPreset {
            let preset = AVAudioUnitReverbPreset(rawValue: cfg.reverbPreset) ?? .largeHall
            reverb.loadFactoryPreset(preset)
            cachedReverbPreset[key] = cfg.reverbPreset
        }
        reverb.wetDryMix = max(0, min(cfg.reverbMix * 100.0, 100.0))
    }
}

// MARK: – AudioOutput-Konformanz

extension AudioEngine {

    /// Löst den Kanal-Index auf die zuständige SynthNode-Instanz auf.
    /// Reiner Lookup, kein Zugriff auf Queue-Zustand — sicher vom Aufrufer-Thread.
    private func synthNode(forChannel channel: Int) -> SynthNode? {
        switch channel {
        case 0: return synthChord
        case 1: return synthBass
        case 2: return synthMelody
        case 3: return synthChordTone
        default: return nil
        }
    }

    // Alle vier commandQueue.async-Aufrufe unten fangen bewusst nur die konkrete
    // SynthNode-Referenz ein, nicht `self` — vermeidet Sendable-Warnungen für
    // `AudioEngine` (nicht Sendable, viele weitere gecachte Properties, nicht
    // Teil dieses Slices) ohne die eigentliche Serialisierungsgrenze zu ändern.
    // dbg() läuft bewusst synchron auf dem Aufrufer-Thread (Log-Zeitpunkt =
    // Request-Zeitpunkt, nicht Ausführungszeitpunkt auf commandQueue).

    // Gebucht wird gegen die Route des Kanals (R8-3d): Ziel und Generation
    // zum Buchungszeitpunkt, als Erstes gelesen; zugestellt nur, wenn die
    // Generation auf der Befehlsseite noch gilt.

    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {
        guard isReady, let r = routes.route(channel), let t = r.target else { return }
        let table = routes
        dbg("noteOn   ch=\(channel)  note=\(note)  vel=\(velocity)")
        commandQueue.async { if table.isCurrent(channel, r.generation) { t.noteOn(note: note, velocity: velocity) } }
    }

    func noteOff(channel: Int, note: UInt8) {
        guard isReady, let r = routes.route(channel), let t = r.target else { return }
        let table = routes
        dbg("noteOff  ch=\(channel)  note=\(note)")
        commandQueue.async { if table.isCurrent(channel, r.generation) { t.noteOff(note: note) } }
    }

    func noteOn(channel: Int, note: UInt8, velocity: UInt8, strike: UInt32) {
        guard isReady, let r = routes.route(channel), let t = r.target else { return }
        let table = routes
        dbg("noteOn   ch=\(channel)  note=\(note)  vel=\(velocity)  id=\(strike)")
        commandQueue.async {
            if table.isCurrent(channel, r.generation) { t.noteOn(note: note, velocity: velocity, strike: strike) }
        }
    }

    func noteOff(channel: Int, note: UInt8, strike: UInt32) {
        guard isReady, let r = routes.route(channel), let t = r.target else { return }
        let table = routes
        dbg("noteOff  ch=\(channel)  note=\(note)  id=\(strike)")
        commandQueue.async { if table.isCurrent(channel, r.generation) { t.noteOff(note: note, strike: strike) } }
    }

    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant,
                        strike: UInt32, holdSeconds: Double, replacing: UInt32) {
        guard isReady, let r = routes.route(channel), let t = r.target else { return }
        let gap = t.currentGap                   // Buchungszeitpunkt: als Erstes, vor Log und Versand
        let table = routes
        let hold = UInt32(max(0, min(holdSeconds * (audioClock?.sampleRate ?? 48_000), Double(UInt32.max))))
        dbg("noteOn@  ch=\(channel)  note=\(note)  s=\(at.sample)  id=\(strike)")
        commandQueue.async {
            guard table.isCurrent(channel, r.generation) else { return }
            t.noteOn(note: note, velocity: velocity, due: at.sample, epoch: at.epoch, strike: strike,
                     hold: hold, replaces: replacing, gap: gap)
        }
    }

    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) {
        guard isReady, let r = routes.route(channel), let t = r.target else { return }
        let gap = t.currentGap                   // Buchungszeitpunkt: als Erstes, vor Log und Versand
        let table = routes
        dbg("noteOff@ ch=\(channel)  note=\(note)  s=\(at.sample)  id=\(strike)")
        commandQueue.async {
            guard table.isCurrent(channel, r.generation) else { return }
            t.noteOff(note: note, due: at.sample, epoch: at.epoch, strike: strike, gap: gap)
        }
    }

    func allNotesOff(channel: Int) {
        guard isReady else { return }
        let table = routes
        let owner = GraphJob.WeakOwner(self)                           // nur auf der Befehlsseite ausgepackt
        dbg("allNotesOff  ch=\(channel)")
        commandQueue.async {
            guard let t = table.route(channel)?.target else { return }
            owner.engine?.panicTarget(t, channel: channel)
        }
    }

    func allNotesOff() {
        guard isReady else { return }
        let table = routes
        let owner = GraphJob.WeakOwner(self)                           // nur auf der Befehlsseite ausgepackt
        dbg("allNotesOff  alle Kanäle")
        commandQueue.async {
            for c in 0..<4 {
                guard let t = table.route(c)?.target else { continue }
                owner.engine?.panicTarget(t, channel: c)
            }
        }
    }

    /// Ausdrücklicher Notaus: alle Kanäle mit Rampe still halten — auch mit
    /// vorübergehend leerer Notenroute. Läuft auf der Befehlsseite nach den
    /// Panics des Notenbuchs (gleiche Queue) und reicht asynchron an die
    /// Steuerseite weiter (der Quellwechsel greift in Gegenrichtung synchron
    /// zu). Je Instrument-Quelle die dabei jüngste Panic-ID für die Wache.
    func holdSilenceAfterPanic() {
        guard isReady else { return }
        let table = routes
        let owner = GraphJob.WeakOwner(self)
        commandQueue.async {
            var collected: [Int: (InstrumentBinding, Int64)] = [:]
            for c in 0..<4 {
                if let b = table.route(c)?.target as? InstrumentBinding { collected[c] = (b, b.latestPanic) }
            }
            let acks = collected
            let job = GraphJob {
                guard let self = owner.engine else { return }
                for c in 0..<4 {
                    guard let chain = self.insertChains[c] else { continue }
                    chain.holdSilenceAfterPanic(hold: self.panicSilenceHold,
                                                ack: acks[c].map { b, id in .init(source: b, isAcked: { b.isAcked(panic: id) }) })
                }
            }
            owner.engine?.graphQueue.async { job.run() }
        }
    }

    /// Befehlsseite: Schnitt; an einer Instrument-Quelle zusätzlich CC 120
    /// und Quittungswache — ohne Quittung (Engine läuft) wird der Kanal
    /// stumm gehalten und gemeldet (Vertrag: kein Pfad verlässt sich auf
    /// Prognose).
    private func panicTarget(_ t: NoteTarget, channel c: Int) {
        guard let b = t as? InstrumentBinding else { return t.allNotesOff() }
        let p = b.requestPanic()                                // Offs, CC 123, CC 120 vor jüngeren Ereignissen
        let owner = GraphJob.WeakOwner(self)
        let job = GraphJob {
            guard let self = owner.engine, self.engine.isRunning,
                  self.routes.route(c)?.target === b,                   // inzwischen gewechselt: erledigt
                  !b.isAcked(panic: p) else { return }
            self.muteFaulty(c, reason: "Panic nicht quittiert")
        }
        graphQueue.asyncAfter(deadline: .now() + panicAckTimeout) { job.run() }
    }

    /// Steuerseite: Kanal stumm halten und melden (Quelle unzuverlässig).
    private func muteFaulty(_ c: Int, reason: String) {
        dispatchPrecondition(condition: .onQueue(graphQueue))
        guard let chain = insertChains[c], !chain.isMuted else { return }
        chain.mute()
        print("[Audio] Instrument CH\(c): \(reason) – Kanal stumm")
        let owner = GraphJob.WeakOwner(self)
        DispatchQueue.main.async { owner.engine?.onChannelMuted?(c) }
    }

    /// Fehlerwache einer Instrument-Quelle (Codex db504ea P1): solange sie
    /// die Route hält, beim ersten fehlerhaften Zyklus selbständig stumm —
    /// Offs dieses Zyklus sind nicht sicher zugestellt, die Tabelle aber
    /// schon leer. Neue Noten erreicht die gestörte Bindung nicht mehr
    /// (`deliver`). Ersatz: Quellwechsel (wartet nicht auf ihre Quittung).
    private func watchFault(_ b: InstrumentBinding, channel c: Int) {
        let owner = GraphJob.WeakOwner(self)
        let job = GraphJob {
            guard let self = owner.engine, self.routes.isRouted(b) else { return }   // Route weg: Wache endet
            if b.isFaulted { return self.muteFaulty(c, reason: "Renderfehler") }
            self.watchFault(b, channel: c)
        }
        graphQueue.asyncAfter(deadline: .now() + .milliseconds(20)) { job.run() }
    }

    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {
        switch channel {
        case 0: applyEffectConfigChord(cfg)
        case 1: applyEffectConfigBass(cfg)
        case 2: applyEffectConfigMelody(cfg)
        case 3: applyEffectConfigChordTone(cfg)
        default: break
        }
    }
}

// MARK: – Übergabe an die Steuerseite (R8-3a)
//
// `@unchecked Sendable`: Der Block bzw. die Engine wird ausschließlich auf
// `graphQueue` ausgeführt bzw. berührt (seriell; `applyFX` prüft das mit
// `dispatchPrecondition`). Die Hülle macht diese Übergabe ausdrücklich,
// statt die Strikt-Warnung stehen zu lassen.
private final class GraphJob: @unchecked Sendable {
    private let body: () -> Void
    init(_ body: @escaping () -> Void) { self.body = body }
    func run() { body() }

    final class WeakOwner: @unchecked Sendable {
        weak var engine: AudioEngine?
        init(_ engine: AudioEngine?) { self.engine = engine }
    }

    final class WeakEngine: @unchecked Sendable {
        weak var engine: AVAudioEngine?
        init(_ engine: AVAudioEngine) { self.engine = engine }
    }
}

/// Sammelt Teilergebnisse (Steuerseite schreibt, Main liest nach `notify`).
private final class RackCollector: @unchecked Sendable {
    private var values: [[InsertChain.PreparedSlot]]
    private let lock = NSLock()
    init(count: Int) { values = Array(repeating: [], count: count) }
    func set(_ i: Int, _ v: [InsertChain.PreparedSlot]) { lock.lock(); values[i] = v; lock.unlock() }
    var all: [[InsertChain.PreparedSlot]] { lock.lock(); defer { lock.unlock() }; return values }
}

private final class ResultCollector: @unchecked Sendable {
    private var values: [InsertChain.Result?]
    private let lock = NSLock()
    init(count: Int) { values = Array(repeating: nil, count: count) }
    func set(_ i: Int, _ v: InsertChain.Result) { lock.lock(); values[i] = v; lock.unlock() }
    var all: [InsertChain.Result?] { lock.lock(); defer { lock.unlock() }; return values }
}
