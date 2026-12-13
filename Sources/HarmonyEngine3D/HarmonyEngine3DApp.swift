import SwiftUI
import AppKit
import Combine
import HarmonyShared

// MARK: – AppDelegate

class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        WindowDefaultSize.apply(width: 1280, height: 800)
        print("✅ App aktiviert – Tastatur bereit")
    }
}

// MARK: – Startgröße des Fensters (R8-0e)
//
// Ersatz für den Szenen-Modifier `.defaultSize` (erst ab macOS 13; eine
// Verfügbarkeitsweiche lässt `SceneBuilder` nicht zu). Wirkt nur, solange
// macOS für das Fenster noch keinen gespeicherten Rahmen hat — danach gilt
// wie bisher die vom Nutzer gewählte Größe.
enum WindowDefaultSize {
    static func apply(width: CGFloat, height: CGFloat) {
        DispatchQueue.main.async {
            guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return }
            let name = window.frameAutosaveName
            if !name.isEmpty,
               UserDefaults.standard.string(forKey: "NSWindow Frame \(name)") != nil {
                return
            }
            window.setContentSize(NSSize(width: width, height: height))
            window.center()
        }
    }
}

// MARK: – RuntimeWorldInfo
//
// Beschreibt, welche Welt gerade tatsächlich aktiv ist (Phase 3.9.2 – Modus-Wahrheit).
// Explore ist der Standard-Spielmodus (ChordNetwork aus NetworkParser).
// mapPreview ist HarmonyWeb — seit Runde 023 / E-03 ein normal über AppSettings
// wählbarer Produktpfad, nicht mehr nur der Entwickler-/Prüfmodus über
// --map-preview/HE3D_MAP_PREVIEW (der Flag-Pfad bleibt als vorrangiger
// Developer-/Kompatibilitäts-Override erhalten). Der Enum-Fallname `mapPreview`
// bleibt unverändert, um OutputCoordinator.swift (außerhalb des E-03-Scopes)
// nicht anfassen zu müssen — nur die Bedeutung/Sichtbarkeit ändert sich.
// Seit R8-UI-3 je Welt (`WorldRuntime`): ein Weltwechsel tauscht die ganze Beschreibung.

struct RuntimeWorldInfo {
    enum Kind: Equatable {
        case explore
        case mapPreview
    }

    let kind:        Kind
    let displayName: String
    let detail:      String
    let emoji:       String
    /// Aktiver Layer bei HarmonyWeb (Runde 023 / E-03) — nil bei Explore.
    let layer:       String?
    /// Ebenen der geladenen Karte (Auswahl live, R8-UI-3) — leer bei Explore.
    let availableLayers: [String]

    init(kind: Kind, displayName: String, detail: String, emoji: String, layer: String? = nil,
         availableLayers: [String] = []) {
        self.kind        = kind
        self.displayName = displayName
        self.detail      = detail
        self.emoji       = emoji
        self.layer       = layer
        self.availableLayers = availableLayers
    }
}

// MARK: – AppModel
//
// Zentraler Besitzer aller langlebigen Objekte.
// Erstellt Scene, FlightController, TargetingModel und OutputCoordinator.
// OutputCoordinator ist private – ContentView hat keinen Zugriff darauf.
// ContentView erhält ausschließlich scene, flightController und targetingModel.

final class AppModel: ObservableObject {

    /// Die aktive Welt (R8-UI-3): Szene, Beschreibung, Session, Coordinator.
    /// Ein Weltwechsel tauscht sie als Ganzes (`switchWorld`). ContentView
    /// sieht weder OutputCoordinator noch AudioOutput.
    @Published private(set) var world: WorldRuntime
    var scene:     HarmonyScene     { world.scene }
    var worldInfo: RuntimeWorldInfo { world.info }  // 3.9.2: welche Welt ist tatsächlich aktiv
    let flightController:   FlightController
    let targetingModel:     TargetingOverlayModel
    private var worldCancellable: AnyCancellable? = nil
    /// Aktive Welt und Hinweis für Menü und Einstellungsfenster (beobachtbar).
    let worldStatus = WorldStatus()
    /// Übernommene Anforderung: dieselbe Auswahl baut nicht neu (kein Panic).
    private var worldGate: WorldSwitchGate
    /// Karte des geöffneten Projekts (R8-UI-4), nil = keins/Explore.
    private(set) var projectMap: WorldRuntime.ProjectMap?
    /// Geöffnetes/zuletzt gesichertes Projekt (nur für ⌘S und „Zuletzt geöffnet“).
    @Published private(set) var projectURL: URL?
    /// Stand des Projekts an `projectURL`, den ⌘S ersetzen darf (beim
    /// Öffnen/Sichern erfasst). Anderer Stand am Ziel → kein Überschreiben.
    private(set) var projectFingerprint: ProjectDocument.PackageFingerprint?
    /// Epoche der Weltauswahl: ein Projekt-Commit entwertet noch entprellte
    /// (eingereihte) Auswahlaufträge — sie tragen die alte Epoche.
    private var selectionEpoch = 0
    /// Interner Synth (nil bei MIDI-Ausgang): Projektklang direkt übergeben.
    private weak var audioEngine: AudioEngine?
    /// Kanalzüge mit Insert-Slots (R8-3a).
    private(set) var channelStrips: ChannelStripModel?
    /// Bedienfenster der Plugins (R8-3b); hält sie, das Modell nur schwach.
    private var pluginWindows: PluginWindows?

    // Das eine Notenbuch vor dem Ausgang (R8-0b), siehe NoteLedger.swift.
    private let noteLedger: NoteLedger
    private let scenePlanner: ScenePlanner
    private var plannerCancellable: AnyCancellable? = nil
    private var clockOutCancellable: AnyCancellable? = nil
    private var followClockCancellable: AnyCancellable? = nil
    /// Hält den Clock-Folger (der Planer hält ihn nur schwach).
    private var externalTempo: ExternalClockTempo?

    // Beenden löst alle Noten (sonst hängt ein externer MIDI-Empfänger).
    private var terminateObserver: NSObjectProtocol? = nil

    // MIDI-Eingang (Runde 073 / W-04). Oeffentlich, weil die Quellenauswahl in
    // den Einstellungen die Geraeteliste und den Verbindungszustand anzeigt —
    // ContentView bekommt damit den Eingang, aber weiterhin keinen AudioOutput.
    let midiInput: MIDIInputManager

    // Combine-Subscription: AppSettings.midiInput → MIDIInputManager.
    private var midiInputCancellable: AnyCancellable? = nil

    // Drossel zwischen CC-Eingang und Klangparametern (Runde 074 / W-05).
    // nil, wenn kein interner Synth aktiv ist — bei outputMode == .midi gibt
    // es keine Makros zu bewegen. Siehe MIDIMacroMapping.swift.
    private var macroCoalescer: MIDIMacroCoalescer? = nil

    // v1-Netzwerkmodell (GraphEngine, RuntimeHarmonik) gehört seit R8-UI-3
    // zur Welt: `world.session`.

    // Combine-Subscription: AppSettings.audio → AudioEngine (live, 30 ms debounce).
    // nil wenn outputMode == .midi (kein AudioEngine aktiv).
    private var audioConfigCancellable: AnyCancellable? = nil

    // MARK: – Audio-Output-Auswahl
    //
    // Einzige Stelle im gesamten Projekt, an der die konkrete AudioOutput-Implementierung
    // gewählt wird. Entscheidung basiert auf AppSettings.shared.audio.outputMode.
    // Wirkt beim App-Start; kein Runtime-Switching.
    //
    //   .midi          → MIDIManager.shared   (CoreMIDI Virtual Output, Standard)
    //   .internalAudio → AudioEngine()        (AVAudioUnitSampler, macOS-System-DLS)
    //
    private static func makeAudioOutput() -> any AudioOutput {
        switch AppSettings.shared.audio.outputMode {
        case .midi:
            return MIDIManager.shared

        case .internalAudio:
            // AudioEngine darf nicht auf AppSettings zugreifen.
            // App Layer wendet persistierte Konfiguration pro Kanal an.
            // setupGraph() initialisiert intern bereits mit ChannelFXConfig-Defaults;
            // diese Aufrufe überschreiben mit den persistierten (oder identischen) Werten.
            let ae  = AudioEngine()
            let cfg = AppSettings.shared.audio
            // Stimmtyp vor den Kanalkonfigurationen setzen: er reist als Feld
            // im SynthParams-Snapshot mit, den die vier Aufrufe unten senden
            // (W-03b1).
            ae.applyVoiceEngine(cfg.voiceEngine)
            ae.applyEffectConfigChord(cfg.chord)
            ae.applyEffectConfigBass(cfg.bass)
            ae.applyEffectConfigMelody(cfg.melody)
            ae.applyEffectConfigChordTone(cfg.chordTone)
            return ae
        }
    }

    /// Ermittelt aus Launch Arguments / Environment, ob der Developer-/
    /// Kompatibilitäts-Override für HarmonyWeb gesetzt ist (3.9.2 – Modus-
    /// Wahrheit; seit Runde 023 / E-03 nicht mehr der einzige Weg zu
    /// HarmonyWeb, siehe `effectiveHarmonyWebRequest()`).
    static func mapPreviewRequest() -> (requested: Bool, mapName: String) {
        let args = CommandLine.arguments
        let env  = ProcessInfo.processInfo.environment
        let requested = args.contains("--map-preview") || env["HE3D_MAP_PREVIEW"] == "1"
        let mapName   = env["HE3D_MAP_NAME"] ?? "harmony-web-c-diatonic"
        return (requested, mapName)
    }

    /// Effektive HarmonyWeb-Anforderung für diesen Start (Runde 023 / E-03,
    /// um externe importierte Maps erweitert in Runde 040 / V-01). Vorrang:
    /// `--map-preview`/`HE3D_MAP_PREVIEW` (Developer-Override, Layer bleibt
    /// dabei bewusst hart `"functional"` wie bisher — unverändertes
    /// Verhalten für den bestehenden Flag-Pfad, lädt immer aus dem Bundle).
    /// Sonst: persistierte `AppSettings.worldSelection`, nur wenn
    /// `mode == .harmonyWeb` — Default bleibt Explore (Stephan-Entscheidung
    /// Option A). Innerhalb von HarmonyWeb hat `externalMapFileName`
    /// (gesetzt) Vorrang vor `harmonyWebMap` (Bundle-Katalog) — `isExternal`
    /// sagt dem Aufrufer, über welche Quelle `mapName` aufzulösen ist
    /// (`RuntimeMapImportStore.load(fileName:)` statt
    /// `HarmonyMapLoader.load(named:)`).
    ///
    /// `envOverride`/`selection` sind bewusst injizierbare Parameter mit
    /// Default aus den echten globalen Quellen (`mapPreviewRequest()`/
    /// `AppSettings.shared.worldSelection`) — reine, ohne globalen Zustand
    /// testbare Entscheidungslogik, ohne `AppSettings.shared` in Tests
    /// mutieren zu müssen (Debounce-Save würde sonst reale UserDefaults
    /// verändern). Internal statt private, damit `@testable import` zugreifen
    /// kann.
    static func effectiveHarmonyWebRequest(
        envOverride: (requested: Bool, mapName: String) = AppModel.mapPreviewRequest(),
        selection:   RuntimeWorldSelection = AppSettings.shared.worldSelection
    ) -> (requested: Bool, mapName: String, layer: String, isExternal: Bool) {
        if envOverride.requested {
            return (true, envOverride.mapName, "functional", false)
        }
        guard selection.mode == .harmonyWeb else {
            return (false, "", "", false)
        }
        if let externalFileName = selection.externalMapFileName {
            return (true, externalFileName, selection.harmonyWebLayer, true)
        }
        return (true, selection.harmonyWebMap.rawValue, selection.harmonyWebLayer, false)
    }

    init() {
        let fc  = FlightController()
        let tm  = TargetingOverlayModel()
        self.flightController   = fc
        self.targetingModel     = tm

        // InputProvider-Verdrahtung: GamepadController als konkrete Eingabequelle.
        // FlightController kennt von hier an nur das Protokoll, nicht die Klasse.
        fc.inputProvider = GamepadController.shared

        // AudioOutput einmalig erzeugen und Referenz halten (für Combine-Subscription).
        let audioOut = AppModel.makeAudioOutput()

        // Das eine Notenbuch vor dem Ausgang (R8-0b): Szene, Gamepad und beide
        // MIDI-Eingangswege buchen hier mit ihrer Quelle; Panic ist ein Schnitt.
        let ledger = NoteLedger(output: audioOut)
        self.noteLedger = ledger

        // Rasterplaner für CH0/CH1 (R8-2c). Planungsuhr je Ausgang: interner
        // Synth = Sampleuhr des Renders; MIDI = Hostuhr (fester Anker).
        let planClock: PlanClock = (audioOut as? AudioEngine)?.audioClock
            .map { InternalPlanClock(publisher: $0) } ?? HostPlanClock()
        ledger.setPlanClock(planClock)
        let planner = ScenePlanner(ledger: ledger, clock: planClock)
        self.scenePlanner = planner
        let m0 = AppSettings.shared.midi
        planner.setConfig(.init(grid: m0.quantizeGrid, bpm: m0.transportBPM))

        // Die erste Welt (R8-UI-3: gleicher Aufbau wie jeder spätere Wechsel).
        let startRequest = AppModel.worldRequest(for: AppSettings.shared.worldSelection)
        self.worldGate = WorldSwitchGate(applied: startRequest)
        self.world = WorldRuntime(
            request:          startRequest,
            networkIndex:     AppSettings.shared.harmony.networkIndex,
            flightController: fc,
            ledger:           ledger,
            planner:          planner,
            config:           AppModel.outputConfig
        )

        // MIDI-Eingang (Runde 073 / W-04): derselbe AudioOutput wie fuer die
        // Szene — der Eingang ist bewusst nur ein weiterer AudioOutput-Aufrufer
        // und laeuft damit ueber dieselbe Serialisierungsgrenze
        // (AudioEngine.commandQueue). Der SPSC-Vertrag der NoteEventQueue
        // bleibt dadurch unveraendert; siehe MIDIInputRouting.swift.
        let input = MIDIInputManager(ledger: ledger)
        self.midiInput = input
        // MIDI-Clock folgen (R8-2): Echtzeit-Bytes → Tempo-Schätzer; vor
        // `start` gesetzt, danach unverändert (CoreMIDI-Thread liest).
        let externalTempo = ExternalClockTempo()
        self.externalTempo = externalTempo
        input.onRealtime = { status, ticks, source in
            externalTempo.receive(status, atHostSeconds: HostTime.seconds(fromTicks: ticks), source: source)
        }
        followClockCancellable = AppSettings.shared.$midi
            .map(\.followMIDIClock)
            .removeDuplicates()
            .sink { [weak planner] on in
                planner?.setExternalTempo(on ? externalTempo : nil)
            }
        input.start(config: AppSettings.shared.midiInput)

        // CC → Makro (Runde 074 / W-05). Der Beobachter-Haken der Registry
        // stammt aus W-04 und wird hier zum ersten Mal benutzt.
        //
        // Nur bei internem Synth: bei outputMode == .midi gibt es keine
        // Atmospheric Voice, deren Makros sich bewegen liessen. Die CCs werden
        // dann weiterhin in der Registry mitgeschrieben, bewegen aber nichts —
        // und sie werden ausdruecklich NICHT als MIDI-Thru weitergereicht, wie
        // schon in W-04.
        var coalescer: MIDIMacroCoalescer? = nil
        if let ae = audioOut as? AudioEngine {
            let made = MIDIMacroCoalescer(
                mapping: AppSettings.shared.midiInput.macroCCMapping
            ) { [weak ae] values in
                // Flush laeuft auf dem Main Thread (mainQueueScheduler) —
                // dieselbe Seite, von der auch applyEffectConfig* kommt.
                ae?.applyMacroValues(values)
            }
            coalescer = made
            self.macroCoalescer = made
            // Der Beobachter wird SYNCHRON auf dem CoreMIDI-Thread gerufen.
            // `handle` fasst dort nur `pending` an und plant ggf. einen Flush
            // ein; es beruehrt weder AudioEngine noch die NoteEventQueue.
            input.router.controlChanges.setObserver { [weak made] change in
                made?.handle(change)
            }
        }

        // Quellenauswahl und CC-Zuordnung live nachziehen. Ohne Debounce:
        // beides aendert sich per Klick, nicht per Schieberegler.
        midiInputCancellable = AppSettings.shared.$midiInput
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak input, weak coalescer] cfg in
                input?.apply(config: cfg)
                coalescer?.setMapping(cfg.macroCCMapping)
            }

        // Combine: Raster/Tempo → Planer (Main; der Planer schützt sich selbst).
        plannerCancellable = AppSettings.shared.$midi
            .map { ScenePlanner.Config(grid: $0.quantizeGrid, bpm: $0.transportBPM) }
            .removeDuplicates()
            .sink { [weak planner] cfg in planner?.setConfig(cfg) }
        clockOutCancellable = AppSettings.shared.$midi
            .map(\.sendMIDIClock)
            .removeDuplicates()
            .sink { [weak planner] on in planner?.setClockOut(on ? MIDIManager.shared : nil) }

        // Combine: AppSettings.audio → AudioEngine live anwenden.
        // Nur aktiv wenn outputMode == .internalAudio; andernfalls bleibt nil.
        // 30 ms debounce: Slider-Bewegungen werden gebündelt (kein AU-Parameterflut).
        if let ae = audioOut as? AudioEngine {
            audioEngine = ae
            audioConfigCancellable = AppSettings.shared.$audio
                .dropFirst()
                .debounce(for: .milliseconds(30), scheduler: DispatchQueue.main)
                .sink { [weak ae] cfg in
                    ae?.applyVoiceEngine(cfg.voiceEngine)
                    ae?.applyEffectConfigChord(cfg.chord)
                    ae?.applyEffectConfigBass(cfg.bass)
                    ae?.applyEffectConfigMelody(cfg.melody)
                    ae?.applyEffectConfigChordTone(cfg.chordTone)
                }
        }

        // Erste Welt aktivieren (Callbacks setzen), dann live umschalten:
        // ganzer Auswahlwert, kein Doppelaufbau beim Start (dropFirst),
        // entprellt; der Developer-Override behält Vorrang (kein Live-Wechsel).
        world.coordinator.activate()
        worldStatus.update(world)
        // Fallback/Ersatz-Layer schon beim Start sichtbar melden (sobald die UI läuft).
        if let notice = world.notice {
            DispatchQueue.main.async { AppModel.showWorldNotice(notice) }
        }
        worldCancellable = AppModel.epochGatedSelection(
            AppSettings.shared.$worldSelection.eraseToAnyPublisher(),
            epoch: { [weak self] in self?.selectionEpoch ?? -1 }
        ) { [weak self] selection in
            guard !AppModel.mapPreviewRequest().requested else {
                print("[Mode] Developer-Override aktiv – Weltwechsel ignoriert")
                return
            }
            self?.switchWorld(to: selection)
        }

        // Beenden: Panic-Schnitt und danach dauerhaft keine neuen Noten (ein
        // später Frame oder MIDI-Callback darf nichts mehr anschlagen). Der
        // MIDI-Ausgang sendet synchron, die Offs verlassen die App noch; beim
        // internen Synth ist das All-Off nur übergeben. Sudden Termination
        // meldet AppKit hier nicht.
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak ledger, weak planner, weak input] _ in
            planner?.shutdownTransport()          // Clock-Empfänger halten an
            input?.shutdown()                     // Eingang abbauen, seine Noten lösen
            ledger?.shutdown()
        }

        // Werkzeugfenster (R8-UI-2): dieselben Ansichten wie die Overlays.
        let midiIn = midiInput
        let status = worldStatus
        ToolWindows.shared.content[.mixer] = { close in AnyView(AudioMixerPanel(onClose: close)) }
        // Kanalzüge (R8-3a): nur mit internem Synth bedienbar (Backend beim Start).
        let strips = ChannelStripModel(host: audioEngine)
        channelStrips = strips
        let windows = PluginWindows()
        strips.editors = windows
        pluginWindows = windows
        let flow = ProjectCommitFlow(ledger: ledger, planner: planner, host: audioEngine, strips: strips)
        projectFlow = flow
        // Quellwechsel (R8-3d): gegenseitig ausgeschlossen mit der Projekt-Übernahme.
        let sources = SourceSwitchFlow(ledger: ledger, planner: planner, host: audioEngine)
        sources.projectBusy = { [weak flow] in flow?.isBusy ?? false }
        sources.restartChordTone = { GamepadController.shared.restartChordTone() }
        flow.sourceBusy = { [weak sources] in sources?.anyInFlight ?? false }
        sourceFlow = sources
        // Stummmeldung an den Kanalzustand gebunden (Codex 0173821 P3): sie
        // verschwindet, wenn der letzte stumme Kanal per Wechsel repariert ist
        // — nur, wenn sie noch die angezeigte Meldung ist.
        audioEngine?.onChannelMuted = { [weak self] c in
            guard let self else { return }
            self.mutedChannels.insert(c)
            self.showMutedNotice()
        }
        audioEngine?.onChannelUnmuted = { [weak self] c in
            guard let self, self.mutedChannels.remove(c) != nil else { return }
            self.showMutedNotice()
        }
        flow.onCommitted = { [weak self] in self?.projectCommitted() }
        // Wartezustand auch bei geschlossenem Kanalzug-Fenster sichtbar; die
        // Aktivierung ersetzt den Hinweis durch den der neuen Welt.
        flow.onStalled = { [weak self] in
            self?.worldStatus.updateNotice(AppLanguage.text("project.stalled"))
        }
        let sourceModel = ChannelSourceModel(host: audioEngine, flow: audioEngine == nil ? nil : sources, strips: strips,
                                             switcher: audioEngine)
        flow.applySources = { [weak sourceModel] doc, done in
            guard let sourceModel else { return done() }
            sourceModel.applyProject(doc, done: done)
        }
        sourceModel.editors = windows
        windows.isConnected = { [weak strips, weak sourceModel] id in
            (strips?.isConnected(instance: id) ?? false) || (sourceModel?.isConnected(instance: id) ?? false)
        }
        channelSources = sourceModel
        ToolWindows.shared.content[.channelStrips] = { _ in AnyView(ChannelStripPanel(model: strips, sources: sourceModel)) }
        ToolWindows.shared.content[.settings] = { close in
            AnyView(SettingsPanel(midiInput: midiIn, world: status, onClose: close))
        }
    }

    /// Panic – wird als Closure an ContentView übergeben, damit ContentView
    /// keinen direkten Zugriff auf den Ausgang benötigt. Ein Schnitt im
    /// Notenbuch über alle Quellen, MIDI-Eingang eingeschlossen (R8-0b).
    var stopAllAction: () -> Void {
        { [weak self] in self?.noteLedger.panicHoldingSilence() }
    }

    /// Thread-sicher aus der veröffentlichten Kopie (R8-0a); genutzt vom
    /// CH3-Stickpfad auf Main.
    static let outputConfig: () -> OutputConfig = { OutputConfig(AppSettings.shared.currentSnapshot().midi) }

    // MARK: – Weltwechsel ohne Neustart (R8-UI-3)

    /// Baut die Welt zur Auswahl und schaltet um. Nur Main. Der Kandidat
    /// entsteht vollständig, bevor die alte Welt angefasst wird; der Commit
    /// läuft dann in einer festen Folge (Vertrag `latest_codex.md`):
    /// alte Welt entwerten → Frame auslaufen lassen → Panic (alle Quellen,
    /// auch gebuchte Noten an beiden Ausgängen) → Flug/HUD neu → neue Welt
    /// aktiv → CH3 neu → veröffentlichen.
    /// Effektive Anforderung einer Auswahl (Developer-Override hat Vorrang).
    /// Weltauswahl entprellt zustellen: ganzer Wert, kein Startwert
    /// (`dropFirst`), Epoche **vor** dem Einreihen erfasst und beim Zustellen
    /// geprüft — ein Projekt-Commit entwertet so jede noch wartende Auswahl.
    static func epochGatedSelection(_ selections: AnyPublisher<RuntimeWorldSelection, Never>,
                                    epoch: @escaping () -> Int,
                                    debounce: DispatchQueue.SchedulerTimeType.Stride = .milliseconds(150),
                                    deliver: @escaping (RuntimeWorldSelection) -> Void) -> AnyCancellable {
        selections
            .removeDuplicates()
            .dropFirst()
            .map { ($0, epoch()) }
            .debounce(for: debounce, scheduler: DispatchQueue.main)
            .sink { selection, stamped in
                guard stamped == epoch() else {
                    print("[Mode] Weltauswahl vor Projektwechsel – verworfen")
                    return
                }
                deliver(selection)
            }
    }

    /// `projectMap`: Karte des geöffneten Projekts, wenn die Auswahl sie meint.
    static func worldRequest(for selection: RuntimeWorldSelection,
                             projectMap: WorldRuntime.ProjectMap? = nil) -> WorldRuntime.Request {
        let r = effectiveHarmonyWebRequest(selection: selection)
        if !mapPreviewRequest().requested, selection.mode == .harmonyWeb, selection.usesProjectMap,
           let project = projectMap {
            return .init(requested: true, mapName: project.map.id, layer: selection.harmonyWebLayer,
                         isExternal: false, projectMap: project)
        }
        return .init(requested: r.requested, mapName: r.mapName, layer: r.layer, isExternal: r.isExternal)
    }

    /// `force`: bewusst neu laden (z. B. reparierte Importdatei), auch wenn
    /// die Auswahl gleich ist. Sonst baut dieselbe Anforderung nicht neu.
    func switchWorld(to selection: RuntimeWorldSelection, seed: UInt64? = nil, force: Bool = false) {
        precondition(Thread.isMainThread, "Weltwechsel nur auf Main")
        // Während eines Projekt-Commits nachholen (danach gegen den neuen Stand).
        guard !projectCommitInFlight else {
            deferredWorldSwitch = (selection, seed, force)
            return
        }
        guard let request = worldGate.accept(AppModel.worldRequest(for: selection, projectMap: projectMap),
                                             force: force) else {
            print("[Mode] Auswahl entspricht der aktiven Welt – kein Neuaufbau")
            return
        }
        let candidate = WorldRuntime(
            request:          request,
            networkIndex:     AppSettings.shared.harmony.networkIndex,
            seed:             seed,
            flightController: flightController,
            ledger:           noteLedger,
            planner:          scenePlanner,
            config:           AppModel.outputConfig
        )
        // Ohne `force`: löst die Anforderung zur schon aktiven Welt auf (leere
        // oder fehlende Ebene → Ersatz = aktive), Kandidat verwerfen — kein Panic.
        if !force, candidate.resolved == world.resolved {
            // Szene bleibt (kein Panic, kein Flug-Reset) — die Meldung der
            // letzten Anforderung gilt trotzdem (Fallback oder erledigt).
            print("[Mode] Aufgelöste Welt entspricht der aktiven – kein Wechsel")
            worldStatus.updateNotice(candidate.notice)
            if let notice = candidate.notice { AppModel.showWorldNotice(notice) }
            return
        }
        commitWorld(candidate)
    }

    private func commitWorld(_ candidate: WorldRuntime) {
        WorldRuntime.handOver(from: world, to: candidate, ledger: noteLedger,
                              flightController: flightController, targetingModel: targetingModel)
        world = candidate
        worldGeneration += 1
        worldStatus.update(candidate)
        if let notice = candidate.notice { AppModel.showWorldNotice(notice) }
        print("[Mode] Welt gewechselt → \(candidate.info.displayName) (Generation \(worldGeneration))")
    }

    /// Meldung bei Fallback/Ersatz-Layer statt stillem Ausweichen.
    static func showWorldNotice(_ text: String) {
        let a = NSAlert()
        a.messageText = AppLanguage.text("menu.world.notice.title")
        a.informativeText = text
        a.runModal()
    }

    /// Zählt Weltwechsel (Tests, Anzeige).
    private(set) var worldGeneration = 0
    /// Aktuelle Auswahl bewusst neu laden (Menü „Welt neu laden“).
    var reloadWorldAction: () -> Void {
        { [weak self] in self?.switchWorld(to: AppSettings.shared.worldSelection, force: true) }
    }

    // MARK: – Projekt (R8-UI-4)

    enum ProjectFailure: Error, CustomStringConvertible {
        case overrideActive
        case document(ProjectDocument.ProjectError)
        case prepare(String)
        case unsavableWorld
        /// Ein Projekt wird gerade übernommen (kurzes, exklusives Fenster).
        case busy
        var description: String {
            switch self {
            case .overrideActive: return "Developer-Vorschau aktiv (--map-preview): Projekte sind gesperrt"
            case .prepare(let m): return "Welt des Projekts nicht ladbar: \(m)"
            case .unsavableWorld: return "Die Szene zeigt ein Ersatznetz (Netz nicht ladbar) – nicht speicherbar"
            case .busy: return "Ein Projekt wird gerade übernommen – bitte gleich noch einmal"
            case .document(let e): return e.description
            }
        }
    }

    /// Öffnen: streng lesen (nichts geändert bei Fehler), dann ein Commit.
    func openProject(at url: URL) -> Result<Void, ProjectFailure> {
        guard !AppModel.mapPreviewRequest().requested else { return .failure(.overrideActive) }
        let doc: ProjectDocument, fingerprint: ProjectDocument.PackageFingerprint
        do { (doc, fingerprint) = try ProjectDocument.readWithFingerprint(from: url) }
        catch { return .failure(.document(error as? ProjectDocument.ProjectError ?? .unreadable("\(error)"))) }
        // Veröffentlicht wird erst mit der bestätigten Übernahme (R8-3c).
        return commitProject(doc) { [weak self] in
            self?.projectURL = url
            self?.projectFingerprint = fingerprint
            RecentProjects.add(url)
        }
    }

    /// Neu: Standardwerte der Projektgruppen + Explore (erstes Netz), ohne Datei.
    func newProject() -> Result<Void, ProjectFailure> {
        guard !AppModel.mapPreviewRequest().requested else { return .failure(.overrideActive) }
        return commitProject(ProjectDocument(world: .explore(networkID: ProjectDocument.networkID(forIndex: 0)))) { [weak self] in
            self?.projectURL = nil
            self?.projectFingerprint = nil
        }
    }

    /// Sichern: konsistenter Stand der aktiven Welt + Projektgruppen.
    /// URL erst nach Erfolg übernehmen.
    /// `mode`: was der Nutzer genehmigt hat (neu anlegen / genau dieses
    /// Projekt ersetzen); siehe `ProjectDocument.WriteMode`.
    /// Erfolg mit Hinweisen (z. B. Effekt ohne Zustand gesichert), die der
    /// Nutzer sehen soll.
    func saveProject(to url: URL, mode: ProjectDocument.WriteMode) -> Result<[String], ProjectFailure> {
        // Während der Übernahme kein konsistenter Schnitt (R8-3c); während
        // der Vorbereitung gilt der bestätigte, laufende Stand.
        guard !projectCommitInFlight, !(sourceFlow?.anyInFlight ?? false) else { return .failure(.busy) }
        let doc: ProjectDocument, notes: [String]
        do {
            (doc, notes) = try currentProjectDocumentWithNotes()
            projectFingerprint = try doc.write(to: url, mode: mode)
        } catch let failure as ProjectFailure {
            return .failure(failure)
        } catch {
            return .failure(.document(error as? ProjectDocument.ProjectError ?? .writeFailed("\(error)")))
        }
        channelStrips?.adoptSaved(doc.inserts)                           // erst nach Erfolg
        channelSources?.adoptSaved(doc.sources)
        projectURL = url
        RecentProjects.add(url)
        return .success(notes)
    }

    /// Projektzustand aus der **aktiven** Welt (nicht aus einer noch
    /// entprellten Auswahl) und den Einstellungen.
    /// Wirft `unsavableWorld`, wenn die Szene ein Ersatznetz (Demo) zeigt.
    func currentProjectDocument() throws -> ProjectDocument { try currentProjectDocumentWithNotes().doc }

    func currentProjectDocumentWithNotes() throws -> (doc: ProjectDocument, notes: [String]) {
        let settings = AppSettings.shared
        let worldValue: ProjectDocument.World
        if world.info.kind == .mapPreview, let session = world.session {
            worldValue = .harmonyWeb(map: session.map, layer: session.activeLayer)
        } else {
            // Explore: das Netz, das die Szene im Frame bestätigt hat — die
            // Einstellung läuft dem Render-Wechsel voraus (Codex-Review P5).
            guard let shown = world.scene.shownNetworkIndex.get() else {
                throw ProjectFailure.unsavableWorld
            }
            worldValue = .explore(networkID: ProjectDocument.networkID(forIndex: shown))
        }
        var doc = ProjectDocument(world: worldValue)
        let m = settings.midi
        doc.performance = .init(chordVelocity: m.chordVelocity, bassVelocity: m.bassVelocity,
                                melodyVelMax: m.melodyVelMax, melodyTempo: m.melodyTempo,
                                chordOctaveShift: m.chordOctaveShift, bassOctaveShift: m.bassOctaveShift,
                                bassHoldMode: m.bassHoldMode, grid: m.quantizeGrid, bpm: m.transportBPM)
        let a = settings.audio
        doc.voiceEngine = a.voiceEngine
        doc.channels = [a.chord, a.bass, a.melody, a.chordTone]
        doc.harmony = settings.harmony
        doc.magnet = settings.harmonicMagnet
        let racks = channelStrips?.rackDocument() ?? (racks: ProjectDocument.emptyRacks, notes: [])
        doc.inserts = racks.racks
        let srcs = channelSources?.sourceDocument() ?? (sources: ProjectDocument.emptySources, notes: [])
        doc.sources = srcs.sources
        return (doc, racks.notes + srcs.notes)
    }

    /// Übernahme-Ablauf (R8-3c, `ProjectCommitFlow`): Generation,
    /// Vorbereitung, Startsperre bis zur Graph-Bestätigung.
    private(set) var projectFlow: ProjectCommitFlow!
    /// Quellwechsel je Kanal (R8-3d).
    private(set) var sourceFlow: SourceSwitchFlow!
    /// Quellwahl im Kanalzug-Fenster (R8-3d).
    private(set) var channelSources: ChannelSourceModel?
    /// Kanäle, die Panic nicht quittiert haben und stumm gehalten werden.
    private(set) var mutedChannels = Set<Int>()
    private var shownMutedNotice: String?

    private func showMutedNotice() {
        let text = mutedChannels.min().map { String(format: AppLanguage.text("source.muted"), $0 + 1) }
        if text == nil, worldStatus.notice != shownMutedNotice { shownMutedNotice = nil; return }   // fremde Meldung bleibt
        worldStatus.updateNotice(text)
        shownMutedNotice = text
    }
    var projectCommitInFlight: Bool { projectFlow?.inFlight ?? false }
    private var deferredWorldSwitch: (RuntimeWorldSelection, UInt64?, Bool)?

    /// Öffnen/Neu: synchron streng die Welt vorbereiten (Fehler → nichts
    /// geändert), dann `ProjectCommitFlow`. `.success` heißt „angenommen“;
    /// Rack-Fehler stehen im Kanalzug-Fenster.
    private func commitProject(_ doc: ProjectDocument,
                               publish: @escaping () -> Void) -> Result<Void, ProjectFailure> {
        guard !projectCommitInFlight else { return .failure(.busy) }
        let settings = AppSettings.shared
        var selection = settings.worldSelection
        var networkIndex = settings.harmony.networkIndex
        var newProjectMap: WorldRuntime.ProjectMap? = nil
        switch doc.world {
        case .explore(let id):
            selection.mode = .explore
            selection.usesProjectMap = false
            networkIndex = ProjectDocument.networkIndex(forID: id) ?? 0
        case let .harmonyWeb(map, layer):
            newProjectMap = .init(id: UUID(), map: map)
            selection.mode = .harmonyWeb
            selection.usesProjectMap = true
            selection.harmonyWebLayer = layer
        }
        let request = AppModel.worldRequest(for: selection, projectMap: newProjectMap)
        // Vorbereitung vor jeder Änderung: Netz/Karte wirklich laden, ohne
        // Demo-Ersatz und ohne Ebenen-Fallback. Scheitert sie, bleibt alles
        // beim Alten (Codex-Review R8-UI-4, P3).
        let prepared: WorldRuntime.Prepared
        switch WorldRuntime.prepare(request: request, networkIndex: networkIndex) {
        case .success(let p): prepared = p
        case .failure(let e): return .failure(.prepare(e.message))
        }
        let ae = audioEngine
        let index = networkIndex
        let accepted = projectFlow.begin(
            racks: doc.inserts,
            sources: doc.sources,
            stage: { [unowned self] panic in
                self.selectionEpoch += 1
                return WorldRuntime.stage(self.world, panic: panic, applySettings: {
                    var midi = settings.midi
                    let perf = doc.performance
                    midi.chordVelocity = perf.chordVelocity; midi.bassVelocity = perf.bassVelocity
                    midi.melodyVelMax = perf.melodyVelMax; midi.melodyTempo = perf.melodyTempo
                    midi.chordOctaveShift = perf.chordOctaveShift; midi.bassOctaveShift = perf.bassOctaveShift
                    midi.bassHoldMode = perf.bassHoldMode; midi.quantizeGrid = perf.grid; midi.transportBPM = perf.bpm
                    settings.midi = midi                                // Planer-Abo: synchron
                    var harmony = doc.harmony
                    harmony.networkIndex = index
                    settings.harmony = harmony
                    settings.harmonicMagnet = doc.magnet
                    var audio = settings.audio
                    audio.voiceEngine = doc.voiceEngine
                    audio.chord = doc.channels[0]; audio.bass = doc.channels[1]
                    audio.melody = doc.channels[2]; audio.chordTone = doc.channels[3]
                    settings.audio = audio
                    // Synth direkt (das Abo ist entprellt): vor den ersten neuen
                    // Noten. Knotenwerte gehen an die Steuerseite — vor die
                    // Rack-Übernahme, die erst danach bestätigt.
                    ae?.applyVoiceEngine(audio.voiceEngine)
                    ae?.applyEffectConfigChord(audio.chord); ae?.applyEffectConfigBass(audio.bass)
                    ae?.applyEffectConfigMelody(audio.melody); ae?.applyEffectConfigChordTone(audio.chordTone)
                    self.projectMap = newProjectMap
                    _ = self.worldGate.accept(request, force: true)
                    settings.worldSelection = selection                 // Echo: gleiche Epoche, Gate gleich
                }, build: {
                    WorldRuntime(request: request, networkIndex: index, prepared: prepared,
                                 flightController: self.flightController,
                                 ledger: self.noteLedger, planner: self.scenePlanner, config: AppModel.outputConfig)
                })
            },
            activate: { [unowned self] new in
                WorldRuntime.activate(new, flightController: self.flightController, targetingModel: self.targetingModel)
                self.world = new
                self.worldGeneration += 1
                self.worldStatus.update(new)
                print("[Mode] Projekt übernommen → \(new.info.displayName) (Generation \(self.worldGeneration))")
            },
            publish: publish)
        return accepted ? .success(()) : .failure(.busy)
    }

    /// Nach der Übernahme: eine währenddessen gewählte Welt nachholen.
    private func projectCommitted() {
        if let (selection, seed, force) = deferredWorldSwitch {
            deferredWorldSwitch = nil
            switchWorld(to: selection, seed: seed, force: force)
        }
    }
}

// MARK: – Entry Point

@main
struct HarmonyEngine3DApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel()

    // Beobachtet denselben UserDefaults-Key wie AppSettings.language.
    // didSet in AppSettings schreibt sofort (kein Debounce) → @AppStorage aktualisiert
    // synchron → body re-rendert → neue Locale wird in den View-Baum injiziert.
    // SwiftUI Text()-Views mit LocalizedStringKey lösen automatisch in der richtigen
    // Sprache auf (macOS 13+).
    @AppStorage("he3d.ui.language") private var languageRaw: String = "de"

    /// Vor `AppModel` und `@AppStorage` (beide lesen erst beim Aufbau).
    init() { LegacyDefaultsMigration.runOnce() }

    var body: some Scene {
        WindowGroup("HarmonyEngine 3D") {
            ContentView(
                scene:              model.world.scene,
                flightController:   model.flightController,
                targetingModel:     model.targetingModel,
                stopAllAction:      model.stopAllAction,
                worldInfo:          model.world.info,
                midiInput:          model.midiInput,
                worldStatus:        model.worldStatus
            )
            .frame(minWidth: 1024, minHeight: 768)
            .environment(\.locale, Locale(identifier: languageRaw))
        }
        // Genau ein Fenster mit der Welt (R8-0a): jedes weitere Fenster bekäme
        // einen eigenen SceneKit-Takt für dieselbe Szene und würde Trigger
        // doppelt fortschreiben. `WindowGroup` bleibt (Schließen beendet die
        // App nicht, wie bisher), nur „Neues Fenster“ entfällt.
        .commands {
            AppMenuCommands(flightController: model.flightController, stopAll: model.stopAllAction,
                            worldStatus: model.worldStatus, reloadWorld: model.reloadWorldAction, model: model)
        }
    }
}
