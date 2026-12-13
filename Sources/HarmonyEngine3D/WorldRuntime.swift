import Foundation
import HarmonyShared

// MARK: – Eine Welt zur Laufzeit (R8-UI-3)
//
// App Layer. Alles, was je Welt neu entsteht: Beschreibung (`info`), Szene,
// `WorldSession` (HarmonyWeb) und der `OutputCoordinator` mit seinen
// Callbacks. Langlebig bleiben im `AppModel`: Ausgang, Notenbuch, Planer,
// MIDI, Einstellungs-Abos, `FlightController`, `TargetingOverlayModel`.
//
// Vertrag:
//   – Aufbau (`init`) bindet nichts: ein Kandidat für einen Weltwechsel ist
//     ohne Wirkung, bis `AppModel` ihn aktiviert (`coordinator.activate()`).
//   – Aufbau scheitert nie: eine nicht ladbare Karte fällt auf Explore zurück,
//     eine Karte ohne den gewählten Layer auf ihren ersten tragfähigen Layer
//     — beides steht in `notice` statt still zu geschehen.
//   – Nur Main (Szenenaufbau vor dem ersten Frame).

final class WorldRuntime {

    /// Effektive HarmonyWeb-Anforderung (siehe `AppModel.effectiveHarmonyWebRequest`).
    struct Request: Equatable {
        var requested: Bool
        var mapName: String
        var layer: String
        var isExternal: Bool
        /// Karte des geöffneten Projekts (dritte Quelle, R8-UI-4): einmal
        /// gelesen und validiert; Identität = Projekt-ID je Öffnen.
        var projectMap: ProjectMap? = nil
    }

    /// Eingebettete Projektkarte; gleich = dieselbe Öffnung (nicht dieselbe ID
    /// der Karte — zwei Projekte mit gleicher Karten-ID vertauschen nichts).
    struct ProjectMap: Equatable {
        let id: UUID
        let map: HarmonyMap
        static func == (a: ProjectMap, b: ProjectMap) -> Bool { a.id == b.id }
    }

    let info: RuntimeWorldInfo
    /// Die Anforderung, aus der diese Welt gebaut wurde.
    let request: Request
    let scene: HarmonyScene
    let session: WorldSession?
    let coordinator: OutputCoordinator
    /// Hinweis zum Aufbau (Fallback, Ersatz-Layer); nil = wie gewünscht.
    let notice: String?

    /// `prepared`: streng vorbereitete Welt (Projekt öffnen) — dann ohne
    /// Laden und ohne Fallback gebaut; sonst der fehlertolerante Weg.
    init(request: Request,
         networkIndex: Int,
         seed: UInt64? = nil,
         loadMap: (Request) -> HarmonyMap? = defaultMapLoader,
         prepared: Prepared? = nil,
         flightController: FlightController,
         ledger: NoteLedger,
         planner: ScenePlanner,
         config: @escaping () -> OutputConfig) {
        let built = prepared.map { Self.build(prepared: $0, request: request) }
            ?? Self.build(request: request, networkIndex: networkIndex, seed: seed, loadMap: loadMap)
        self.request = request
        info    = built.info
        scene   = built.scene
        session = built.session
        notice  = built.notice
        coordinator = OutputCoordinator(scene: built.scene, flightController: flightController,
                                        ledger: ledger, planner: planner, config: config)
        wireCoordinator(flightController: flightController)
    }

    /// Tatsächlich aufgebaute Welt (nach Fallback und Ersatz-Layer): gleich
    /// = kein sichtbarer Wechsel, also auch kein Neuaufbau mit Panic.
    struct Resolved: Equatable {
        let kind: RuntimeWorldInfo.Kind
        let mapName: String
        let isExternal: Bool
        let layer: String?
        let projectID: UUID?
    }

    var resolved: Resolved {
        info.kind == .explore
            ? Resolved(kind: .explore, mapName: "", isExternal: false, layer: nil, projectID: nil)
            : Resolved(kind: info.kind, mapName: request.mapName, isExternal: request.isExternal, layer: info.layer,
                       projectID: request.projectMap?.id)
    }

    // MARK: – Übergabe (Commit eines Weltwechsels)

    /// Feste Folge, nur Main: alte Welt entwerten (Callbacks, eingereihte
    /// Jobs) → ihren Frame auslaufen lassen und stilllegen → Panic über alle
    /// Quellen (erreicht auch schon gebuchte Noten an beiden Ausgängen und
    /// die Absichten des Planers; die Clock bleibt) → Flug und Welt-HUD neu →
    /// neue Welt aktiv → CH3 neu auswerten. Danach veröffentlicht der
    /// Aufrufer `new`.
    static func handOver(from old: WorldRuntime, to new: WorldRuntime, ledger: NoteLedger,
                         flightController: FlightController, targetingModel: TargetingOverlayModel) {
        _ = replace(old, ledger: ledger, flightController: flightController, targetingModel: targetingModel,
                    applySettings: {}, build: { new })
    }

    /// Allgemeine Übergabe (Projekt öffnen/neu, R8-UI-4): wie `handOver`, aber
    /// die Projektwerte werden **nach** dem Panic gesetzt (sonst spielte z. B.
    /// „Raster aus“ eine gebuchte alte Note sofort) und die neue Welt erst
    /// danach gebaut (liest die neuen Werte). `build` darf nicht scheitern:
    /// das Projekt ist vorher streng geprüft.
    static func replace(_ old: WorldRuntime, ledger: NoteLedger,
                        flightController: FlightController, targetingModel: TargetingOverlayModel,
                        applySettings: () -> Void, build: () -> WorldRuntime) -> WorldRuntime {
        precondition(Thread.isMainThread, "Weltwechsel nur auf Main")
        let new = stage(old, panic: ledger.panic, applySettings: applySettings, build: build)
        activate(new, flightController: flightController, targetingModel: targetingModel)
        return new
    }

    /// Phase 1 (Projekt-Commit, R8-3c): alte Welt still, genau ein Panic
    /// (`panic` — beim Projekt mit Startsperre), Werte übernehmen, neue Welt
    /// bauen — **nicht** aktivieren.
    static func stage(_ old: WorldRuntime, panic: () -> Void,
                      applySettings: () -> Void, build: () -> WorldRuntime) -> WorldRuntime {
        precondition(Thread.isMainThread, "Weltwechsel nur auf Main")
        old.coordinator.deactivate()
        old.scene.retire()
        panic()
        applySettings()
        return build()
    }

    /// Phase 2: Flug/HUD neu, Coordinator aktiv, CH3 neu auswerten.
    static func activate(_ new: WorldRuntime, flightController: FlightController,
                         targetingModel: TargetingOverlayModel) {
        precondition(Thread.isMainThread, "Weltwechsel nur auf Main")
        flightController.resetForNewWorld()
        targetingModel.targets = []
        // Preset-Anzeige aus der neuen Szene (sie meldet es erst beim nächsten Schritt).
        flightController.melodyPresetName = new.scene.interactionRuntime.currentMelodyPresetName
        new.coordinator.activate()
        GamepadController.shared.restartChordTone()
    }

    // MARK: – Welt bauen

    struct Built {
        let info: RuntimeWorldInfo
        let scene: HarmonyScene
        let session: WorldSession?
        let notice: String?
    }

    /// Baut Szene und Session ohne Bindungen (auch für Tests).
    /// Lädt die Karte einer Anforderung (Importordner oder Bundle).
    static let defaultMapLoader: (Request) -> HarmonyMap? = { request in
        if let project = request.projectMap { return project.map }
        return request.isExternal
            ? RuntimeMapImportStore.load(fileName: request.mapName)
            : HarmonyMapLoader.load(named: request.mapName)
    }

    static func build(request: Request, networkIndex: Int, seed: UInt64? = nil,
                      loadMap: (Request) -> HarmonyMap? = defaultMapLoader) -> Built {
        guard request.requested else { return buildExplore(networkIndex: networkIndex, notice: nil) }
        guard let harmonyMap = loadMap(request) else {
            let note = "HarmonyWeb '\(request.mapName)' konnte nicht geladen werden – Explore"
            print("[Mode] ⚠️ \(note)")
            return buildExplore(networkIndex: networkIndex, notice: note)
        }
        // Gewählter Layer zuerst, sonst der erste tragfähige Layer der Karte.
        var layers = [request.layer]
        layers += harmonyMap.layers.map(\.id).filter { $0 != request.layer }
        var lastError: Error?
        for layer in layers {
            do {
                let session = try WorldSession(map: harmonyMap, activeLayer: layer, seed: seed)
                let notice = layer == request.layer
                    ? nil : "Layer '\(request.layer)' fehlt in '\(harmonyMap.id)' – '\(layer)'"
                if let notice { print("[Mode] ⚠️ \(notice)") }
                return harmonyWeb(session: session, request: request, notice: notice)
            } catch {
                lastError = error
                // Nur Layer-Fehler erlauben einen weiteren Versuch.
                guard let e = error as? WorldSessionError else { break }
                switch e {
                case .unknownLayer, .emptyLayerView: continue
                default: break
                }
                break
            }
        }
        let note = "HarmonyWeb '\(request.mapName)' – WorldSession fehlgeschlagen"
            + " (\(lastError.map { "\($0)" } ?? "?")) – Explore"
        print("[Mode] ⚠️ \(note)")
        return buildExplore(networkIndex: networkIndex, notice: note)
    }

    private static func harmonyWeb(session: WorldSession, request: Request, notice: String?) -> Built {
        let harmonyMap = session.map, layer = session.activeLayer
        for warning in session.warnings {
            print("ℹ️  WorldSession [\(harmonyMap.id)]: \(warning)")
        }
        let info = RuntimeWorldInfo(
            kind:        .mapPreview,
            displayName: harmonyMap.id,
            detail:      "\(harmonyMap.nodes.count) Nodes · \(harmonyMap.edges.count) Edges"
                + (request.isExternal ? " (importiert)" : ""),
            emoji:       request.isExternal ? "📂" : "🧪",
            layer:       layer,
            // Nur tragfähige Ebenen (mit aktiven Knoten) — eine leere
            // wiese `WorldSession` ab und fiele auf eine andere zurück.
            availableLayers: harmonyMap.layers.map(\.id).filter { !harmonyMap.activeNodeIDs(in: $0).isEmpty }
        )
        print("[HarmonyTest] ✅ HarmonyWeb aktiv: \(harmonyMap.id) (\(harmonyMap.nodes.count) Nodes, \(harmonyMap.edges.count) Edges), Layer '\(layer)'")
        return Built(info: info, scene: HarmonyScene(worldSession: session), session: session, notice: notice)
    }

    /// Fehlertolerant: unladbares Netz → Demo, dann ohne bestätigtes Netz
    /// (`shownNetworkIndex` nil — Sichern lehnt ab statt eine falsche ID zu
    /// schreiben, Codex-Nachprüfung 916474e, P2).
    private static func buildExplore(networkIndex requested: Int, notice: String?) -> Built {
        let idx = NetworkParser.clampedIndex(requested)
        let strict = NetworkParser.loadStrict(index: idx)
        return buildExplore(networkIndex: idx, network: strict ?? NetworkParser.demo(),
                            confirmed: strict != nil, notice: notice)
    }

    private static func buildExplore(networkIndex idx: Int, network: ChordNetwork, confirmed: Bool,
                                     notice: String?) -> Built {
        let def = NetworkParser.definitions[NetworkParser.clampedIndex(idx)]
        let scene = HarmonyScene(network: network, curated: (def.isCurated, def.filename))
        scene.shownNetworkIndex.set(confirmed ? idx : nil)
        return Built(info: RuntimeWorldInfo(kind: .explore, displayName: def.name,
                                            detail: def.description, emoji: def.emoji),
                     scene: scene, session: nil, notice: notice)
    }

    // MARK: – Strenge Vorbereitung (Projekt öffnen, R8-UI-4)

    /// Geladene, geprüfte Weltdaten — noch ohne Szene. Wird **vor** jeder
    /// Änderung erzeugt; scheitert sie, bleibt die alte Welt unberührt.
    enum Prepared {
        case explore(index: Int, network: ChordNetwork)
        case harmonyWeb(WorldSession)
    }

    /// Ohne Fallback: unladbares Netz, fehlende Karte oder Ebene → Fehlertext.
    static func prepare(request: Request, networkIndex: Int, seed: UInt64? = nil,
                        loadMap: (Request) -> HarmonyMap? = defaultMapLoader) -> Result<Prepared, PrepareError> {
        guard request.requested else {
            guard let network = NetworkParser.loadStrict(index: networkIndex) else {
                return .failure(PrepareError(message: "Netz \(ProjectDocument.networkID(forIndex: networkIndex)) nicht ladbar"))
            }
            return .success(.explore(index: networkIndex, network: network))
        }
        guard let map = loadMap(request) else {
            return .failure(PrepareError(message: "Karte '\(request.mapName)' nicht ladbar"))
        }
        do {
            return .success(.harmonyWeb(try WorldSession(map: map, activeLayer: request.layer, seed: seed)))
        } catch {
            return .failure(PrepareError(message: "Ebene '\(request.layer)': \(error)"))
        }
    }

    struct PrepareError: Error, CustomStringConvertible {
        let message: String
        var description: String { message }
    }

    static func build(prepared: Prepared, request: Request) -> Built {
        switch prepared {
        case let .explore(index, network):
            return buildExplore(networkIndex: index, network: network, confirmed: true, notice: nil)
        case let .harmonyWeb(session): return harmonyWeb(session: session, request: request, notice: nil)
        }
    }

    // MARK: – Coordinator-Callbacks dieser Welt

    private func wireCoordinator(flightController fc: FlightController) {
        let coordinator = self.coordinator
        // App-level state mutations: AppSettings-Zugriff bleibt im App Layer.
        // Jeder Main-Job prüft, ob seine Welt noch aktiv ist (Weltwechsel).
        coordinator.onBassToggle = { [weak coordinator] in
            DispatchQueue.main.async {
                guard coordinator?.isActive == true else { return }
                AppSettings.shared.midi.bassHoldMode.toggle()
            }
        }
        // Netzwerkwechsel per D-Pad wirkt nur im Explore-Modus – im Map Preview
        // ignoriert HarmonyScene den networkIndex ohnehin (jsonWebMode-Guard in
        // loadNetwork), aber ein stiller No-Op hier verhindert zusätzlich, dass
        // AppSettings.harmony.networkIndex sich unbemerkt weiterdreht.
        let kind = info.kind
        let step: (Int) -> Void = { [weak coordinator] delta in
            guard kind == .explore else {
                print("[Mode] Netzwerkwechsel im Map-Preview-Modus ignoriert")
                return
            }
            DispatchQueue.main.async {
                guard coordinator?.isActive == true else { return }
                let n = NetworkParser.definitions.count
                AppSettings.shared.harmony.networkIndex = (AppSettings.shared.harmony.networkIndex + delta + n) % n
            }
        }
        coordinator.onNetworkPrev = { step(-1) }
        coordinator.onNetworkNext = { step(+1) }
        coordinator.onToggleHelp = { [weak coordinator, weak fc] in
            DispatchQueue.main.async {
                guard coordinator?.isActive == true else { return }
                fc?.showControlsOverlay.toggle()
            }
        }

        // RuntimeHarmonik-Hook: Akkord-Aktivierung → strukturierte Entscheidung →
        // räumliches Ziel (Magnetismus). Läuft synchron auf dem Render-Thread
        // (Akkord-Aktivierung): der Magnet-Stand kommt aus der Frame-Kopie der
        // Szene (R8-0a). RuntimeHarmonik liest AppSettings nie.
        if let rh = session?.runtimeHarmonik {
            let s = scene
            coordinator.onGraphHook = { [weak rh, weak s] chordName in
                guard let hm = s?.settings.harmonicMagnet else { return }
                let magnetConfig = HarmonicMagnetConfig(
                    isEnabled:  hm.isEnabled,
                    intensity:  Float(hm.intensity),
                    rangeScale: Float(hm.rangeScale)
                )
                guard let decision = rh?.process(
                    currentChord: chordName,
                    localNodes:   s?.localChordNodes ?? [],
                    magnetConfig: magnetConfig
                ) else { return }
                s?.applyHarmonicDecision(decision)
            }
        }
    }
}

// MARK: – Sperre gegen unnötigen Neuaufbau

/// Merkt die übernommene Anforderung. Eine entprellte Auswahl, die wieder der
/// aktiven Welt entspricht (A → B → A im Entprellfenster), baut nicht neu —
/// sonst schnitte ein Panic alle Noten ohne sichtbaren Wechsel ab.
struct WorldSwitchGate {
    private(set) var applied: WorldRuntime.Request

    init(applied: WorldRuntime.Request) { self.applied = applied }

    /// Anforderung zum Bauen, oder nil (gleich der aktiven, ohne `force`).
    mutating func accept(_ request: WorldRuntime.Request, force: Bool = false) -> WorldRuntime.Request? {
        guard force || request != applied else { return nil }
        applied = request
        return request
    }
}

// MARK: – Beobachtbarer Weltstand (Menü, Einstellungsfenster)

final class WorldStatus: ObservableObject {
    @Published private(set) var info = RuntimeWorldInfo(kind: .explore, displayName: "", detail: "", emoji: "")
    /// Hinweis des letzten Aufbaus (Fallback, Ersatz-Layer), nil = wie gewählt.
    @Published private(set) var notice: String?

    /// Anforderung der aktiven Welt: die Ebenenliste gehört zu dieser Karte.
    @Published private(set) var request = WorldRuntime.Request(requested: false, mapName: "", layer: "", isExternal: false)

    func update(_ world: WorldRuntime) {
        info = world.info
        notice = world.notice
        request = world.request
    }

    /// Übersprungener Wechsel (Welt unverändert): nur die Meldung der letzten
    /// Anforderung übernehmen — auch `nil` (Warnung erledigt).
    func updateNotice(_ text: String?) { notice = text }

    /// Ebenenwahl nur, wenn die Auswahl noch auf die geladene Karte zeigt
    /// (kein Kartenwechsel ausstehend), die Karte mehrere Ebenen hat und kein
    /// Developer-Override die Ebene festlegt.
    func layerChoiceAvailable(for pending: WorldRuntime.Request,
                              overrideActive: Bool = AppModel.mapPreviewRequest().requested) -> Bool {
        !overrideActive && info.kind == .mapPreview && info.availableLayers.count > 1
            && pending.requested && pending.mapName == request.mapName && pending.isExternal == request.isExternal
            && pending.projectMap == request.projectMap
    }

    /// Schreibweg der Ebenenwahl: `shown` ist die Karte der angezeigten Liste.
    /// Liefert die neue Auswahl nur, wenn diese Karte noch geladen UND noch
    /// gewählt ist (eine verspätete Aktion nach Kartenwechsel schreibt nichts).
    func selecting(layer: String, shownFor shown: WorldRuntime.Request,
                   in selection: RuntimeWorldSelection,
                   overrideActive: Bool = AppModel.mapPreviewRequest().requested) -> RuntimeWorldSelection? {
        let pending = AppModel.worldRequest(for: selection, projectMap: request.projectMap)
        guard layerChoiceAvailable(for: pending, overrideActive: overrideActive),
              shown.mapName == request.mapName, shown.isExternal == request.isExternal,
              shown.projectMap == request.projectMap,
              info.availableLayers.contains(layer) else { return nil }
        var sel = selection
        sel.harmonyWebLayer = layer
        return sel
    }
}
