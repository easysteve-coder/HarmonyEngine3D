import AVFoundation
import AudioToolbox
import Combine
import Foundation

// MARK: – Kanalzüge: Modell des Fensters (R8-3a)
//
// Main-Thread. Hält je Kanal CH0–CH3 die gewünschte Belegung der vier
// Insert-Slots und den zuletzt von der Steuerseite gemeldeten Zustand.
// Der Host (die `AudioEngine`) baut um; das Modell zeigt nur an und reicht
// Wünsche als ganze Belegung weiter. Zustände: leer, lädt, aktiv, nicht
// verfügbar (mit Grund; „Erneut versuchen“ reicht dieselbe Belegung neu ein).

/// Schmale Sicht auf die Engine (testbar ohne Audio).
protocol InsertHost: AnyObject {
    /// Main: Instanz entladen (Graphseite meldet, nicht der Wunsch).
    var onInsertRetired: ((UInt64) -> Void)? { get set }
    func setInserts(channel: Int, specs: [InsertChain.InsertSpec?],
                    completion: @escaping (InsertChain.Result) -> Void)
}

extension AudioEngine: InsertHost {}

/// Bedienfenster der Plugins (R8-3b), nur Main. Das Modell öffnet nur
/// tatsächlich verbundene Instanzen und schließt Fenster, deren Instanz
/// nicht mehr verbunden ist.
protocol PluginEditorWindows: AnyObject {
    func open(_ target: InsertChain.EditorTarget, title: String)
    func close(instance: UInt64)
}

struct PluginEntry: Identifiable, Hashable {
    let name: String
    let manufacturer: String
    let type: OSType, subType: OSType, manufacturerCode: OSType

    var id: String { "\(type)-\(subType)-\(manufacturerCode)" }

    var description: AudioComponentDescription {
        AudioComponentDescription(componentType: type, componentSubType: subType,
                                  componentManufacturer: manufacturerCode, componentFlags: 0, componentFlagsMask: 0)
    }

    /// Gehört dieser gespeicherte Slot zu genau dieser Komponente?
    func matches(_ slot: ProjectDocument.InsertSlot) -> Bool {
        slot.type == type && slot.subType == subType && slot.manufacturer == manufacturerCode
    }

    init(name: String, manufacturer: String, description d: AudioComponentDescription) {
        self.name = name; self.manufacturer = manufacturer
        type = d.componentType; subType = d.componentSubType; manufacturerCode = d.componentManufacturer
    }

    /// Installierte Instrumente (`aumu`), ohne eigene Testkomponenten;
    /// sortiert nach Hersteller, dann Name.
    static func installedInstruments() -> [PluginEntry] {
        let query = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice, componentSubType: 0,
                                              componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        return AVAudioUnitComponentManager.shared().components(matching: query)
            .filter { $0.audioComponentDescription.componentManufacturer != 0x4845_3344 }   // 'HE3D' (Tests)
            .map { PluginEntry(name: $0.name, manufacturer: $0.manufacturerName, description: $0.audioComponentDescription) }
            .sorted { ($0.manufacturer, $0.name) < ($1.manufacturer, $1.name) }
    }

    /// Installierte Audioeffekte (`aufx`), ohne die eigene Umbau-Rampe;
    /// sortiert nach Hersteller, dann Name.
    static func installedEffects() -> [PluginEntry] {
        let query = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: 0,
                                              componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
        return AVAudioUnitComponentManager.shared().components(matching: query)
            .filter { $0.audioComponentDescription.componentManufacturer != 0x4865_3344 }   // 'He3D'
            .map { PluginEntry(name: $0.name, manufacturer: $0.manufacturerName, description: $0.audioComponentDescription) }
            .sorted { ($0.manufacturer, $0.name) < ($1.manufacturer, $1.name) }
    }
}

final class ChannelStripModel: ObservableObject {

    enum SlotDisplay: Equatable {
        case empty
        case loading
        case active(name: String)
        case unavailable(reason: String)
    }

    struct Slot: Equatable {
        var plugin: PluginEntry?
        var display: SlotDisplay = .empty
        /// Tatsächlich verbundene Instanz (aus dem letzten gültigen Ergebnis).
        var editor: InsertChain.EditorTarget?
        /// Gesicherte Bytes, die zu genau `plugin` gehören (R8-3c): aus dem
        /// Projekt oder dem letzten Sichern; bleiben, solange der Wunsch
        /// nicht verbunden ist oder das Auslesen scheitert.
        var stored: ProjectDocument.InsertSlot?
    }

    struct Strip: Equatable {
        var slots = Array(repeating: Slot(), count: InsertChain.maxSlots)
        var latency: Double = 0
        /// Auftrag nicht übernommen (Kette blieb oder Kanal ohne Signalweg).
        var error: String?
    }

    static var channelNames: [String] { (0..<4).map { AppLanguage.text("strips.channel.\($0)") } }

    @Published private(set) var strips = Array(repeating: Strip(), count: 4)
    @Published private(set) var catalog: [PluginEntry] = []
    /// Hinweise vom letzten Sichern (z. B. Effekt ohne Zustand gesichert).
    @Published private(set) var saveNotes: [String] = []
    /// Nur mit internem Synth (laufendem Audio-Backend); sonst ausgegraut.
    let isAvailable: Bool

    private weak var host: InsertHost?
    /// Auftragsgeneration je Kanal: ein verspäteter Abschluss eines älteren
    /// Auftrags ändert die Anzeige nicht mehr (Codex f0d7c4d P3).
    private var submitted = [0, 0, 0, 0]
    /// Fensterverwaltung der Bedienfelder (App Layer setzt sie).
    weak var editors: PluginEditorWindows?

    /// `catalog`: fester Katalog (Tests); sonst beim ersten Öffnen gelesen.
    init(host: InsertHost?, catalog: [PluginEntry]? = nil) {
        self.host = host
        isAvailable = host != nil
        host?.onInsertRetired = { [weak self] id in self?.instanceRetired(id) }
        if let catalog { self.catalog = catalog; catalogLoaded = true }
    }

    private var catalogLoaded = false

    /// Installierte Effekte lesen (beim Öffnen des Fensters, nicht beim Start).
    func loadCatalogIfNeeded() {
        guard isAvailable, !catalogLoaded else { return }
        catalogLoaded = true
        catalog = PluginEntry.installedEffects()
    }

    /// Slot belegen (`nil` = leeren). Reicht die ganze Belegung ein.
    func set(channel: Int, slot: Int, plugin: PluginEntry?) {
        precondition(Thread.isMainThread)
        guard isAvailable, !commitInFlight, strips[channel].slots.indices.contains(slot) else { return }
        strips[channel].slots[slot].plugin = plugin
        // Bytes gehören nur zur eigenen Komponente.
        if let stored = strips[channel].slots[slot].stored, plugin?.matches(stored) != true {
            strips[channel].slots[slot].stored = nil
        }
        submit(channel)
    }

    /// Dieselbe Belegung neu einreichen (nach „nicht verfügbar“).
    func retry(channel: Int) {
        precondition(Thread.isMainThread)
        guard isAvailable, !commitInFlight else { return }
        submit(channel)
    }

    private func submit(_ channel: Int) {
        // Gesicherter Zustand nur für Slots, die (neu) geladen werden: ist der
        // Wunsch schon lebendig verbunden, behält die Kette ihn.
        let wanted: [InsertChain.InsertSpec?] = strips[channel].slots.map { slot in
            guard let plugin = slot.plugin else { return nil }
            let connected = slot.editor.map { $0.liveness.isAlive && InsertChain.same($0.component, plugin.description) } ?? false
            let state = !connected && slot.stored.map(plugin.matches) == true ? slot.stored?.state : nil
            return InsertChain.InsertSpec(desc: plugin.description, state: state)
        }
        for i in strips[channel].slots.indices {
            if strips[channel].slots[i].plugin != nil {
                strips[channel].slots[i].display = .loading
            } else if case .active = strips[channel].slots[i].display {
                // bleibt „aktiv“, bis die Steuerseite das Entfernen bestätigt
            } else {
                strips[channel].slots[i].display = .empty
            }
        }
        strips[channel].error = nil
        submitted[channel] += 1
        let generation = submitted[channel]
        host?.setInserts(channel: channel, specs: wanted) { [weak self] result in
            guard let self, generation == self.submitted[channel] else { return }   // veraltet: der neuere meldet
            self.applyResult(channel, result)
        }
    }

    /// Gemeldeten (tatsächlich verbundenen) Stand eines Kanals übernehmen.
    private func applyResult(_ channel: Int, _ result: InsertChain.Result) {
        guard let slots = result.slots else { return }
        let before = Set(strips[channel].slots.compactMap { $0.editor?.instance })
        for (i, state) in slots.enumerated() where i < strips[channel].slots.count {
            strips[channel].slots[i].display = Self.display(state)
            strips[channel].slots[i].editor = i < result.editors.count ? result.editors[i] : nil
        }
        // Fenster gelöster Instanzen schließen (Entladen, Ersetzen).
        let after = Set(strips[channel].slots.compactMap { $0.editor?.instance })
        for gone in before.subtracting(after) { editors?.close(instance: gone) }
        strips[channel].latency = result.latency
        strips[channel].error = result.error
    }

    /// Quellwechsel (R8-3d) hat die Kette neu verbunden: gemeldeten Stand
    /// übernehmen (ein abgelehnter Insert fällt dabei heraus).
    func adoptSourceSwap(channel: Int, _ result: InsertChain.Result) {
        precondition(Thread.isMainThread)
        applyResult(channel, result)
    }

    /// Bedienfeld der verbundenen Instanz öffnen (nicht des Wunsches).
    func openEditor(channel: Int, slot: Int) {
        precondition(Thread.isMainThread)
        guard strips.indices.contains(channel), strips[channel].slots.indices.contains(slot),
              let target = strips[channel].slots[slot].editor,
              target.liveness.isAlive else { return }                       // entladen: kein AU-Zugriff
        let name: String
        if case .active(let n) = strips[channel].slots[slot].display { name = n } else { name = target.unit.audioUnitName ?? "Plugin" }
        editors?.open(target, title: "\(Self.channelNames[channel]) · \(slot + 1) · \(name)")
    }

    // MARK: – Projekt (R8-3c)

    /// Racks fürs Sichern (Main), ohne das Modell zu ändern (Codex
    /// 9cb306b P2): je Slot eine lebendige Instanz derselben Komponente →
    /// frischer Zustand, sofern er die Codec-Regeln des Slots erfüllt;
    /// sonst die eigenen Bytes; sonst ohne Zustand. `notes`: was der
    /// Nutzer wissen muss. Den Zwischenspeicher übernimmt erst
    /// `adoptSaved` nach erfolgreichem Schreiben.
    func rackDocument() -> (racks: [[ProjectDocument.InsertSlot?]], notes: [String]) {
        precondition(Thread.isMainThread)
        var notes: [String] = []
        let capture = captureStateForTest ?? InsertChain.captureState(of:)
        let racks: [[ProjectDocument.InsertSlot?]] = strips.indices.map { c in
            strips[c].slots.indices.map { i -> ProjectDocument.InsertSlot? in
                let slot = strips[c].slots[i]
                guard let plugin = slot.plugin else { return nil }
                let place = "\(Self.channelNames[c]) · \(i + 1): \(plugin.name)"
                var out = ProjectDocument.InsertSlot(type: plugin.type, subType: plugin.subType,
                                                     manufacturer: plugin.manufacturerCode, name: plugin.name,
                                                     version: nil, state: nil)
                let own = slot.stored.flatMap { plugin.matches($0) ? $0 : nil }
                let fallback = own?.state != nil ? "letzter gesicherter Stand" : "ohne Zustand gesichert"
                if let target = slot.editor, target.liveness.isAlive,
                   InsertChain.same(target.component, plugin.description) {
                    // Dieselbe lebendige Instanz: jeder Rückgriff wird gemeldet
                    // (auch ein fehlgeschlagenes Auslesen, Codex 87bc683 P3).
                    if let fresh = capture(target.unit), target.liveness.isAlive {   // nach dem Auslesen noch lebendig
                        var candidate = out
                        candidate.state = fresh
                        candidate.version = UInt32(truncatingIfNeeded: target.unit.componentVersion)
                        if Self.slotIsValid(candidate) { return candidate }
                        notes.append("\(place): aktueller Zustand nicht sicherbar (zu groß/ungültig) – \(fallback)")
                    } else {
                        notes.append("\(place): aktueller Zustand nicht lesbar – \(fallback)")
                    }
                } else if own?.state == nil {
                    notes.append("\(place): ohne Zustand gesichert")
                }
                out.state = own?.state
                out.version = own?.version
                return out
            }
        }
        saveNotes = notes
        return (racks, notes)
    }

    /// Nach erfolgreichem Schreiben: gesicherte Bytes als eigenen Stand
    /// übernehmen, nur wo der Wunsch noch derselbe ist.
    func adoptSaved(_ racks: [[ProjectDocument.InsertSlot?]]) {
        precondition(Thread.isMainThread)
        for c in strips.indices where c < racks.count {
            for i in strips[c].slots.indices where i < racks[c].count {
                guard let saved = racks[c][i], saved.state != nil,
                      strips[c].slots[i].plugin?.matches(saved) == true else { continue }
                strips[c].slots[i].stored = saved
            }
        }
    }

    private static func slotIsValid(_ slot: ProjectDocument.InsertSlot) -> Bool {
        var racks = ProjectDocument.emptyRacks
        racks[0][0] = slot
        return (try? ProjectDocument.validate(racks)) != nil
    }

    /// Nur Tests: Auslesen des AU-Zustands ersetzen.
    var captureStateForTest: ((AUAudioUnit) -> Data?)?

    /// Racks aus einem Projekt übernehmen (Wunsch + Bytes). Mit Host wird
    /// eingereicht (3c-3 ersetzt das durch die vorbereitete Übernahme);
    /// ohne Host bleiben sie Dokumentdaten.
    func setRacks(_ racks: [[ProjectDocument.InsertSlot?]]) {
        precondition(Thread.isMainThread)
        for c in strips.indices where c < racks.count {
            for i in strips[c].slots.indices where i < racks[c].count {
                let doc = racks[c][i]
                strips[c].slots[i].stored = doc
                strips[c].slots[i].plugin = doc.map { d in
                    catalog.first { $0.matches(d) }
                        ?? PluginEntry(name: d.name, manufacturer: "–",
                                       description: AudioComponentDescription(componentType: d.type, componentSubType: d.subType,
                                                                             componentManufacturer: d.manufacturer,
                                                                             componentFlags: 0, componentFlagsMask: 0))
                }
                if !isAvailable {
                    strips[c].slots[i].display = doc == nil ? .empty
                        : .unavailable(reason: AppLanguage.text("strips.unavailable.short"))
                }
            }
            if isAvailable { submit(c) }
        }
    }

    /// Projekt-Commit läuft (R8-3c): Bedienung gesperrt.
    @Published private(set) var commitInFlight = false

    /// Vorbereitungsaufträge für ein Projekt: immer frisch geladen, mit Zustand.
    static func projectSpecs(_ racks: [[ProjectDocument.InsertSlot?]]) -> [[InsertChain.InsertSpec?]] {
        racks.map { rack in
            rack.map { slot in
                slot.map {
                    InsertChain.InsertSpec(desc: AudioComponentDescription(componentType: $0.type, componentSubType: $0.subType,
                                                                          componentManufacturer: $0.manufacturer,
                                                                          componentFlags: 0, componentFlagsMask: 0),
                                           state: $0.state, fresh: true)
                }
            }
        }
    }

    /// Commit beginnt: Wunsch und Bytes aus dem Projekt, Anzeige „lädt“,
    /// Bedienung gesperrt, offene interaktive Ergebnisse verworfen.
    func beginProjectCommit(_ racks: [[ProjectDocument.InsertSlot?]]) {
        precondition(Thread.isMainThread)
        commitInFlight = true
        for c in strips.indices {
            submitted[c] += 1                                            // alte Abschlüsse ändern nichts mehr
            for i in strips[c].slots.indices {
                let doc = c < racks.count && i < racks[c].count ? racks[c][i] : nil
                strips[c].slots[i].stored = doc
                strips[c].slots[i].plugin = doc.map(entry)
                strips[c].slots[i].display = doc == nil ? .empty : .loading
            }
            strips[c].error = nil
        }
    }

    /// Commit bestätigt: tatsächlich verbundener Stand je Kanal.
    func finishProjectCommit(_ results: [InsertChain.Result?], missingReason: String? = nil) {
        precondition(Thread.isMainThread)
        for c in strips.indices {
            if c < results.count, let result = results[c] {
                applyResult(c, result)
            } else {
                for i in strips[c].slots.indices where strips[c].slots[i].plugin != nil {
                    strips[c].slots[i].display = .unavailable(reason: missingReason ?? "Kanalzug ohne Umbau-Rampe")
                }
            }
        }
        // Sperre bleibt bis `endProjectCommit` (nach Schritt 4, Quellen):
        // sonst überholt ein Insert-Auftrag den Projektaufbau (Codex 0173821 P1).
        commitStalled = false
    }

    /// Übernahme ganz abgeschlossen (alle Schritte): Bedienung frei.
    func endProjectCommit() {
        precondition(Thread.isMainThread)
        commitInFlight = false
        commitStalled = false
    }

    /// Übernahme wartet über die Wächterfrist auf die Steuerseite — eigener
    /// Zustand, getrennt von Kanalfehlern (Codex 23fa417 P3).
    @Published private(set) var commitStalled = false

    /// Wächter: nur Anzeige; `endProjectCommit` setzt zurück.
    func markCommitStalled() {
        precondition(Thread.isMainThread)
        guard commitInFlight else { return }
        commitStalled = true
    }

    private func entry(_ d: ProjectDocument.InsertSlot) -> PluginEntry {
        catalog.first { $0.matches(d) }
            ?? PluginEntry(name: d.name, manufacturer: "–",
                           description: AudioComponentDescription(componentType: d.type, componentSubType: d.subType,
                                                                 componentManufacturer: d.manufacturer,
                                                                 componentFlags: 0, componentFlagsMask: 0))
    }

    /// Lebenszyklus: Instanz auf der Graphseite entladen. Gilt immer, auch
    /// wenn das zugehörige Ergebnis als veraltet verworfen wird (Codex
    /// 18d2769 P2): Bedienfeld-Ziel weg, Fenster zu.
    func instanceRetired(_ instance: UInt64) {
        precondition(Thread.isMainThread)
        for c in strips.indices {
            for i in strips[c].slots.indices where strips[c].slots[i].editor?.instance == instance {
                strips[c].slots[i].editor = nil
            }
        }
        editors?.close(instance: instance)
    }

    /// Ist diese Instanz noch irgendwo verbunden? (Fenster prüfen späte
    /// Rückrufe damit auf Main.)
    func isConnected(instance: UInt64) -> Bool {
        strips.contains { $0.slots.contains { $0.editor?.instance == instance && $0.editor?.liveness.isAlive == true } }
    }

    private static func display(_ state: InsertChain.SlotState) -> SlotDisplay {
        switch state {
        case .empty: return .empty
        case .active(let name): return .active(name: name)
        case .unavailable(let reason): return .unavailable(reason: reason)
        }
    }
}
