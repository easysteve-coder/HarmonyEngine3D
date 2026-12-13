import AVFoundation
import AudioToolbox
import Combine
import Foundation

// MARK: – Kanalquelle: Modell der Bedienung (R8-3d)
//
// Main-Thread. Je Kanal CH0–CH3 eine Quelle: eigener Synth oder ein
// Instrument-Plugin (`aumu`).
// Ablauf: Instrument laden (Host) → Quellwechsel (`SourceSwitchFlow`:
// Sperre, Schnitt, Umbau hinter bestätigter Stille, Freigabe). Nur die
// jüngste Wahl je Kanal kommt weiter; eine überholte, noch nicht
// eingebaute Bindung wird nur fallen gelassen (nie angehängt). Bedienfeld
// nur für die tatsächlich verbundene Instanz; beim Weggang wird sie auf
// Main entwertet, bevor der Umbau beginnt.

/// Engine-Seite: Instrument laden (Produktion: `AudioEngine`).
protocol InstrumentSourceHost: AnyObject {
    func makeInstrument(_ desc: AudioComponentDescription, state: Data?, deadline: TimeInterval,
                        completion: @escaping (Result<InstrumentBinding, InstrumentLoadError>) -> Void)
}

extension AudioEngine: InstrumentSourceHost {}

final class ChannelSourceModel: ObservableObject {

    enum Display: Equatable {
        case synth
        case loading(name: String)
        case active(name: String)
        case unavailable(reason: String)
    }

    struct Source: Equatable {
        /// Gewünschtes Instrument (`nil` = eigener Synth).
        var plugin: PluginEntry?
        var display: Display = .synth
        /// Tatsächlich verbundene Instanz.
        var editor: InsertChain.EditorTarget?
        /// Gesicherte Bytes zu genau `plugin` (Projekt oder letztes Sichern).
        var stored: ProjectDocument.InsertSlot?
    }

    /// Kanäle mit wählbarer Quelle (alle vier, Stephan 22.11.2026).
    static let selectableChannels = 0..<4

    @Published private(set) var sources = Array(repeating: Source(), count: 4)
    @Published private(set) var catalog: [PluginEntry] = []
    let isAvailable: Bool

    private weak var host: InstrumentSourceHost?
    private let flow: SourceSwitchFlow?
    /// Direkter Wechsel für die Projekt-Übernahme (Sperre und Planer macht
    /// dort `ProjectCommitFlow`).
    private weak var switcher: SourceSwitchHost?
    private weak var strips: ChannelStripModel?
    weak var editors: PluginEditorWindows?
    private var submitted = [0, 0, 0, 0]
    private var catalogLoaded = false
    var loadDeadline: TimeInterval = 10

    init(host: InstrumentSourceHost?, flow: SourceSwitchFlow?, strips: ChannelStripModel?,
         switcher: SourceSwitchHost? = nil, catalog: [PluginEntry]? = nil) {
        self.host = host
        self.flow = flow
        self.switcher = switcher
        self.strips = strips
        isAvailable = host != nil && flow != nil
        if let catalog { self.catalog = catalog; catalogLoaded = true }
    }

    func loadCatalogIfNeeded() {
        guard isAvailable, !catalogLoaded else { return }
        catalogLoaded = true
        catalog = PluginEntry.installedInstruments()
    }

    /// Wählt gerade (Laden oder Umbau)?
    func isBusy(_ c: Int) -> Bool {
        if case .loading = sources[c].display { return true }
        return flow?.inFlight.contains(c) ?? false
    }

    /// Quelle wählen (`nil` = eigener Synth).
    func choose(channel c: Int, plugin: PluginEntry?) {
        precondition(Thread.isMainThread)
        guard isAvailable, Self.selectableChannels.contains(c), !(flow?.inFlight.contains(c) ?? true),
              !projectInFlight, !(flow?.projectBusy() ?? false) else { return }
        submitted[c] += 1
        let g = submitted[c]
        sources[c].plugin = plugin
        if let stored = sources[c].stored, plugin.map({ $0.matches(stored) }) != true { sources[c].stored = nil }
        guard let plugin else {
            sources[c].display = .loading(name: AppLanguage.text("source.synth"))
            return start(c, g, .synth, name: nil, desc: nil)
        }
        sources[c].display = .loading(name: plugin.name)
        let state = sources[c].stored.flatMap { plugin.matches($0) ? $0.state : nil }
        host?.makeInstrument(plugin.description, state: state, deadline: loadDeadline) { [weak self] result in
            guard let self, g == self.submitted[c] else { return }          // überholt: nie angehängt
            switch result {
            case .failure(let e):
                self.sources[c].display = .unavailable(reason: e.reason)
            case .success(let b):
                self.start(c, g, .instrument(b), name: plugin.name, desc: plugin.description)
            }
        }
    }

    private func start(_ c: Int, _ g: Int, _ choice: AudioEngine.SourceChoice, name: String?,
                       desc: AudioComponentDescription?) {
        guard let flow else { return }
        let leaving = sources[c].editor
        let ok = flow.switchSource(channel: c, to: choice) { [weak self] result in
            guard let self else { return }
            guard let result, result.slots != nil else {
                // Überholt / kein Kanalzug: alte Quelle gilt weiter.
                if g == self.submitted[c] { self.sources[c].display = .unavailable(reason: AppLanguage.text("source.notswitched")) }
                return
            }
            self.strips?.adoptSourceSwap(channel: c, result)
            if result.noSignalPath {
                self.sources[c].display = .unavailable(reason: result.error ?? "")
            } else if let name, let desc, case .instrument(let b) = choice {
                self.sources[c].display = .active(name: name)
                self.sources[c].editor = InsertChain.EditorTarget(instance: InsertChain.nextInstanceID(), component: desc,
                                                                   owner: b.plugin, liveness: InsertChain.Liveness())
            } else {
                self.sources[c].display = .synth
            }
        }
        guard ok else {
            sources[c].display = .unavailable(reason: AppLanguage.text("source.busy"))
            return
        }
        // Weggang: alte Instanz entwerten, Fenster zu — vor jedem Umbau.
        if let leaving {
            leaving.liveness.retire()
            editors?.close(instance: leaving.instance)
            sources[c].editor = nil
        }
    }

    // MARK: – Projekt (R8-3d, v3)

    /// Übernahme läuft (Main): keine Wahl.
    @Published private(set) var projectInFlight = false

    /// Quellen fürs Sichern, ohne das Modell zu ändern: lebendige Instanz →
    /// frischer Zustand (falls gültig), sonst eigene Bytes, sonst ohne.
    func sourceDocument() -> (sources: [ProjectDocument.InsertSlot?], notes: [String]) {
        precondition(Thread.isMainThread)
        var notes: [String] = []
        let capture = captureStateForTest ?? InsertChain.captureState(of:)
        let out: [ProjectDocument.InsertSlot?] = sources.indices.map { c in
            guard Self.selectableChannels.contains(c), let plugin = sources[c].plugin else { return nil }
            let place = "\(ChannelStripModel.channelNames[c]) · \(AppLanguage.text("source.title")): \(plugin.name)"
            var slot = ProjectDocument.InsertSlot(type: plugin.type, subType: plugin.subType, manufacturer: plugin.manufacturerCode,
                                                  name: plugin.name, version: nil, state: nil)
            let own = sources[c].stored.flatMap { plugin.matches($0) ? $0 : nil }
            if let target = sources[c].editor, target.liveness.isAlive, InsertChain.same(target.component, plugin.description) {
                if let fresh = capture(target.unit), target.liveness.isAlive {
                    var candidate = slot
                    candidate.state = fresh
                    candidate.version = UInt32(truncatingIfNeeded: target.unit.componentVersion)
                    var probe = ProjectDocument.emptySources
                    probe[c] = candidate
                    if (try? ProjectDocument.validate(ProjectDocument.emptyRacks, sources: probe)) != nil { return candidate }
                    notes.append("\(place): aktueller Zustand nicht sicherbar (zu groß/ungültig)")
                } else {
                    notes.append("\(place): aktueller Zustand nicht lesbar")
                }
            } else if own?.state == nil {
                notes.append("\(place): ohne Zustand gesichert")
            }
            slot.state = own?.state
            slot.version = own?.version
            return slot
        }
        return (out, notes)
    }

    /// Nach erfolgreichem Schreiben: Bytes übernehmen, wo der Wunsch gleich ist.
    func adoptSaved(_ saved: [ProjectDocument.InsertSlot?]) {
        precondition(Thread.isMainThread)
        for c in sources.indices where c < saved.count {
            guard let s = saved[c], s.state != nil, sources[c].plugin?.matches(s) == true else { continue }
            sources[c].stored = s
        }
    }

    var captureStateForTest: ((AUAudioUnit) -> Data?)?

    /// Projekt-Übernahme (in `ProjectCommitFlow`, Starts und Bedienung
    /// gesperrt): je Kanal die Quelle des Dokuments ausdrücklich herstellen —
    /// immer ein Wechsel, nie aus dem Modell geschlossen, was läuft (Codex
    /// 0173821 P1: Editorziel ≠ aktive Quelle). Lädt ein Instrument nicht,
    /// wird der eigene Synth eingesetzt (Wunsch und Bytes bleiben, sichtbar
    /// „nicht verfügbar“). Endet ein Wechsel nicht mit bestätigtem Signalweg
    /// der gewünschten Quelle, wird der Kanal stumm gehalten — nie spielt
    /// die alte Quelle weiter. `done` auf Main, wenn alle Kanäle gemeldet
    /// haben (Stummschaltung eingeschlossen).
    func applyProject(_ doc: [ProjectDocument.InsertSlot?], done: @escaping () -> Void) {
        precondition(Thread.isMainThread)
        projectInFlight = true
        var open = 1                                                     // Wächter: erst nach der Schleife frei
        var finished = false
        let finish = { [weak self] in
            guard !finished, open == 0 else { return }
            finished = true
            self?.projectInFlight = false
            done()
        }
        for c in Self.selectableChannels {
            let want = c < doc.count ? doc[c] : nil
            submitted[c] += 1                                            // laufende Wahl verwerfen
            let g = submitted[c]
            sources[c].stored = want
            sources[c].plugin = want.map(entry)
            guard isAvailable, let host, let switcher else {
                sources[c].display = want == nil ? .synth : .unavailable(reason: AppLanguage.text("strips.unavailable.short"))
                continue
            }
            open += 1
            let then = { open -= 1; finish() }
            guard let want, let plugin = sources[c].plugin else {
                projectSwitch(c, g, .synth, plugin: nil, reason: nil, switcher, then: then)
                continue
            }
            sources[c].display = .loading(name: plugin.name)
            host.makeInstrument(plugin.description, state: want.state, deadline: loadDeadline) { [weak self] result in
                guard let self else { return then() }
                switch result {
                case .success(let b):
                    self.projectSwitch(c, g, .instrument(b), plugin: plugin, reason: nil, switcher, then: then)
                case .failure(let e):
                    let reason = String(format: AppLanguage.text("source.fallback"), e.reason)
                    self.projectSwitch(c, g, .synth, plugin: plugin, reason: reason, switcher, then: then)
                }
            }
        }
        open -= 1
        finish()
    }

    /// Ein Kanal der Übernahme; `reason` ≠ nil: Rückfall auf den Synth.
    /// Gilt nur ein bestätigter Wechsel mit Signalweg; sonst stumm.
    private func projectSwitch(_ c: Int, _ g: Int, _ choice: AudioEngine.SourceChoice, plugin: PluginEntry?,
                               reason: String?, _ switcher: SourceSwitchHost, then: @escaping () -> Void) {
        if let leaving = sources[c].editor {                            // vor dem Umbau entwerten
            leaving.liveness.retire()
            editors?.close(instance: leaving.instance)
            sources[c].editor = nil
        }
        switcher.switchSource(channel: c, to: choice) { [weak self] result in
            guard let self else { return then() }
            guard let result, result.slots != nil, !result.noSignalPath else {
                // Kein bestätigter Stand: stumm halten, bevor freigegeben wird.
                let why = result?.error ?? AppLanguage.text("source.notswitched")
                if g == self.submitted[c] { self.sources[c].display = .unavailable(reason: why) }
                return switcher.muteChannel(c, done: then)
            }
            if g == self.submitted[c] {
                self.strips?.adoptSourceSwap(channel: c, result)
                if let reason {
                    self.sources[c].display = .unavailable(reason: reason)
                } else if case .instrument(let b) = choice, let plugin {
                    self.sources[c].display = .active(name: plugin.name)
                    self.sources[c].editor = InsertChain.EditorTarget(instance: InsertChain.nextInstanceID(),
                                                                       component: plugin.description, owner: b.plugin,
                                                                       liveness: InsertChain.Liveness())
                } else {
                    self.sources[c].display = .synth
                }
            }
            then()
        }
    }

    private func entry(_ d: ProjectDocument.InsertSlot) -> PluginEntry {
        catalog.first { $0.matches(d) }
            ?? PluginEntry(name: d.name, manufacturer: "–",
                           description: AudioComponentDescription(componentType: d.type, componentSubType: d.subType,
                                                                 componentManufacturer: d.manufacturer,
                                                                 componentFlags: 0, componentFlagsMask: 0))
    }

    func openEditor(channel c: Int) {
        precondition(Thread.isMainThread)
        guard let target = sources[c].editor, target.liveness.isAlive, case .active(let name) = sources[c].display else { return }
        editors?.open(target, title: "\(ChannelStripModel.channelNames[c]) · \(AppLanguage.text("source.title")) · \(name)")
    }

    func isConnected(instance: UInt64) -> Bool {
        sources.contains { $0.editor?.instance == instance && $0.editor?.liveness.isAlive == true }
    }
}
