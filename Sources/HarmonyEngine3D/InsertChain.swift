import AVFoundation
import AudioToolbox
import Foundation
import HarmonyAtomics
import HarmonyObjCCatch

// MARK: – Insert-Kette eines Kanalzugs (R8-3a)
//
// Kanalzug: Synth → [Insert 1…4] → Umbau-Rampe → Kanal-Gain → (bestehende
// Kette). Diese Klasse besitzt nur die Insert-Kante; Gain, Delays, Reverb
// und Hauptmixer bleiben unberührt verbunden. Vertrag
// `.agent_handoff/latest_codex.md` (R8-3, Verträge 1–6):
//
// – Alles hier läuft auf der Steuerseite (`graphQueue`), nie im Render.
// – Umbau = Rampe stumm → Render-Quittung (Frist 80 ms) → umverbinden →
//   Kanten prüfen → Rampe auf. Läuft die Engine und bleibt die Quittung
//   aus, wird abgebrochen (Kette unverändert). Läuft sie nicht, rendert
//   nichts — dann ohne Quittung.
// – Nur Stereo-Effekte mit Bus 0 im Kettenformat; scheitert ein Slot
//   (Laden, Format, Kante, auch als ObjC-Ausnahme), wird die Kette ohne
//   ihn gebaut und der Slot „nicht verfügbar“ gemeldet.
// – Ein Umbau zur Zeit je Kanal; ein Auftrag während eines Umbaus wartet
//   (der neueste gilt, ein überholter meldet `superseded`).

// `@unchecked Sendable`: jeder Zustand wird nur auf `queue` (Steuerseite,
// seriell) berührt — `apply` prüft das; die Rückrufe von AVAudioUnit und
// die Fristen springen vor jedem Zugriff zurück auf `queue`.
final class InsertChain: @unchecked Sendable {

    static let maxSlots = 4

    /// Test-Halt vor dem Laden (siehe `loadUnits`); instanziiert wird auf Main.
    private static let loadQueue = DispatchQueue(label: "com.harmonyengine3d.audioengine.auload",
                                                 attributes: .concurrent)

    enum SlotState: Equatable {
        case empty
        case active(name: String)
        case unavailable(reason: String)
    }

    /// Verbundene Plugin-Instanz für das Bedienfeld (R8-3b). `instance` ist
    /// je Kette eindeutig und bleibt gleich, solange derselbe Knoten
    /// verbunden ist. `unit` nur auf Main verwenden (Bedienfeld anfordern,
    /// Parameter) — AU-Parameter sind threadsicher; der Graph wird hier nie
    /// berührt.
    struct EditorTarget: Equatable, @unchecked Sendable {
        /// Über alle Ketten eindeutig (Codex 18d2769 P1).
        let instance: UInt64
        /// Komponente der verbundenen Instanz (Zustand gehört zum Wunsch nur,
        /// wenn sie übereinstimmt, R8-3c).
        let component: AudioComponentDescription
        /// Besitzer der Plugin-Instanz: hält sie (samt AUv2-Bridge und
        /// Parameterbaum) am Leben, solange Fenster oder Liste darauf
        /// zeigen — auch nach dem Entladen (Codex fc30866 P2).
        let owner: PluginHandle
        var unit: AUAudioUnit { owner.node.auAudioUnit }
        /// Wird auf der Steuerseite beim Entladen entwertet — unabhängig
        /// davon, wann Main das Ergebnis sieht (Codex 18d2769 P2).
        let liveness: Liveness
        static func == (a: Self, b: Self) -> Bool { a.instance == b.instance }
    }

    /// Lebt die Instanz noch im Graphen? Steuerseite schreibt, Main liest.
    final class Liveness: @unchecked Sendable {
        private let cell: UnsafeMutablePointer<Int64>
        init() { cell = .allocate(capacity: 1); cell.initialize(to: 1) }
        deinit { cell.deallocate() }
        var isAlive: Bool { he_atomic_load_acquire(cell) == 1 }
        func retire() { he_atomic_store_release(cell, 0) }
    }

    /// Instanznummern über alle Ketten (atomar, ab 1).
    private final class InstanceCounter: @unchecked Sendable {   // Zelle nur atomar berührt
        private let cell: UnsafeMutablePointer<Int64>
        init() { cell = .allocate(capacity: 1); cell.initialize(to: 0) }
        func next() -> UInt64 { UInt64(he_atomic_fetch_add_relaxed(cell, 1) + 1) }
    }
    private static let instanceCounter = InstanceCounter()
    static func nextInstanceID() -> UInt64 { instanceCounter.next() }

    struct Result {
        /// Tatsächlich verbundener Stand je Slot (`active`), gewünschte, aber
        /// nicht verbundene Slots `unavailable` mit Grund; `nil` = Auftrag
        /// überholt (der neuere meldet).
        let slots: [SlotState]?
        /// Grund, wenn der Auftrag nicht übernommen wurde (Kette blieb wie sie
        /// war oder Kanal ohne Signalweg); erneut einreichbar. Codex 69b9137 P3.
        let error: String?
        /// Gemeldete Latenz der verbundenen Inserts (Sekunden, nicht ausgeglichen).
        let latency: Double
        /// Je Slot die tatsächlich verbundene Instanz (nil = keine).
        var editors: [EditorTarget?] = Array(repeating: nil, count: InsertChain.maxSlots)
        /// Kanal ohne Signalweg (Quelle → Rampe nicht verbunden).
        var noSignalPath = false
    }

    private let engine: AVAudioEngine
    /// Quelle der Kette (Synth oder Instrument, R8-3d: tauschbar auf der Steuerseite).
    private var source: AVAudioNode
    /// Hält den Lebensdauer-Handle der Quelle (Instrument-Bindung; Synth
    /// `nil`); wird erst nach dem rohen Knoten losgelassen.
    private var sourceKeeper: AnyObject?
    private let fadeNode: AVAudioUnit
    private let fade: ChannelFade
    private let format: AVAudioFormat
    private let queue: DispatchQueue
    /// Zähler der Engine-Neustarts (Gerätewechsel), nur auf `queue` gelesen.
    private let restarts: () -> Int

    /// Verbundene Kette (Reihenfolge = Signalweg), je Slot Beschreibung + Knoten.
    private var active: [(desc: AudioComponentDescription, unit: PluginHandle)?]
    private var busy = false
    private var pending: (job: Job, completion: (Result) -> Void)?

    /// Auftrag: laden (interaktiv) oder vorbereitete Kandidaten übernehmen
    /// (Projekt-Commit, R8-3c).
    private enum Job {
        case load([InsertSpec?])
        case prepared(wanted: [AudioComponentDescription?], loaded: [LoadedSlot])
        /// Quelle tauschen (R8-3d): nach bestätigter Stille `quiesce` (alte
        /// Quelle beruhigen, Quittungen abwarten), dann umverbinden.
        case source(AVAudioNode, keeper: AnyObject?, quiesce: Quiesce)
    }

    /// Quelle tauschen (Steuerseite), seriell mit allen Kettenaufträgen.
    /// Nie eine alte Quelle als Ergebnis: scheitert die Verbindung, gilt
    /// trocken bzw. „kein Signalweg“ mit der neuen Quelle.
    /// Alte Quelle beruhigen; `pulled`: wird sie noch gezogen (sonst kann
    /// sie nichts quittieren und ist auch nicht hörbar).
    typealias Quiesce = (_ pulled: Bool, _ then: @escaping () -> Void) -> Void

    /// `keeper`: hält den Lebensdauer-Handle des Knotens (Instrument-Bindung),
    /// solange er Quelle ist.
    func replaceSource(_ node: AVAudioNode, keeper: AnyObject?, quiesce: @escaping Quiesce,
                       completion: @escaping (Result) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        enqueue(.source(node, keeper: keeper, quiesce: quiesce), completion: completion)
    }

    /// Aktuelle Quelle (Tests, Steuerseite).
    var currentSourceForTest: AVAudioNode { source }

    /// Stumm gehalten (R8-3d: Quelle hat einen Panic nicht quittiert). Kein
    /// Kettenauftrag öffnet die Rampe, bis ein Quellwechsel die Quelle
    /// ersetzt hat. Steuerseite.
    private(set) var isMuted = false

    /// Stummschaltung durch einen Quellwechsel aufgehoben (Steuerseite).
    var onUnmuted: (() -> Void)?

    func mute() {
        dispatchPrecondition(condition: .onQueue(queue))
        isMuted = true
        updateFade()
    }

    // Rampenziel aus drei getrennten Haltegründen (Codex-Planprüfung Notaus):
    // Fehlerstummschaltung (`isMuted`), Umbau mit Stille-Anspruch
    // (`rebuildHoldsSilence`) und Notaus-Haltezeit (`panicHold`). Jeder
    // Halter beendet nur seinen eigenen Grund; offen ist die Rampe erst, wenn
    // keiner mehr hält.
    private var rebuildHoldsSilence = false
    /// Generation der laufenden Notaus-Haltezeit (nil = keine).
    private var panicHold: Int?
    private var panicGeneration = 0
    private var panicHoldDuration: TimeInterval = 0.3
    /// Quittung der beim Notaus aktiven Instrument-Quelle; endet mit dem
    /// Quellwechsel (hält dann keine Altinstanz mehr fest).
    private var panicAck: PanicAck?
    /// Notaus wartet auf einen Signalweg (ohne ihn gibt es keine Quittung).
    private var panicAwaitsSignal = false

    /// Gemeinsame stumme Marke je Audio-Epoche (Codex 280d37f P2): jedes
    /// stumme Kommando geht hierüber. Nach einem Neustart genau einmal
    /// frisch; danach teilen Notaus und Umbau dieselbe Marke und überholen
    /// sich nicht. Eine Quittung zählt nur in ihrer Epoche.
    private var silentMark: (restart: Int, token: UInt32, fresh: Bool)?

    /// `fresh`: frische Marke verlangen (Wartepfad nach Neustart); eine in
    /// dieser Epoche schon frisch ausgegebene, noch geltende wird geteilt.
    private func currentSilentMark(fresh: Bool = false) -> UInt32 {
        let r = restarts()
        if let m = silentMark, m.restart == r, fade.requested == m.token, !fresh || m.fresh { return m.token }
        let needsFresh = fresh || (silentMark.map { $0.restart != r } ?? false)
        let token = needsFresh ? fade.requestFresh(silent: true) : fade.request(silent: true)
        silentMark = (r, token, needsFresh)
        return token
    }

    @discardableResult
    private func updateFade() -> UInt32 {
        if isMuted || rebuildHoldsSilence || panicHold != nil { return currentSilentMark() }
        return fade.request(silent: false)
    }

    /// Umbau beansprucht Stille (Token für die Quittung; nach Neustart die
    /// frische gemeinsame Marke).
    private func claimSilence(fresh: Bool = false) -> UInt32 {
        rebuildHoldsSilence = true
        return currentSilentMark(fresh: fresh)
    }

    /// Umbau endet (auch Abbruch, Rückfall): Anspruch weg, Ziel neu
    /// auswerten; ein auf den Signalweg wartender Notaus läuft weiter.
    private func openFade() {
        rebuildHoldsSilence = false
        updateFade()
        if panicAwaitsSignal, !noSignalPath, let g = panicHold {
            panicAwaitsSignal = false
            awaitPanicSilence(g, since: DispatchTime.now().uptimeNanoseconds)
        }
    }

    /// Notaus-Quittung der beim Notaus aktiven Instrument-Quelle. Die Prüfung
    /// liest nur atomare Zähler der Bindung (beliebiger Thread).
    final class PanicAck: @unchecked Sendable {
        let source: AnyObject
        let isAcked: () -> Bool
        init(source: AnyObject, isAcked: @escaping () -> Bool) { self.source = source; self.isAcked = isAcked }
    }

    /// Nur Tests: Haltegründe.
    var panicHoldActiveForTest: Bool { panicHold != nil }
    /// Nur Tests: hält die Kette noch eine Instrument-Quittung?
    var panicAckHeldForTest: Bool { panicAck != nil }
    /// Nur Tests: Abfragen des Notaus-Wartens.
    private(set) var panicPollsForTest = 0

    /// Ausdrücklicher Notaus (R8-3d, Stephan 23.11.): Rampe stumm, ab der
    /// Render-Quittung dieser Audio-Epoche `hold` Sekunden halten, dann —
    /// falls nichts anderes hält — wieder öffnen. Ein zweiter Notaus beginnt
    /// neu. Ohne Render bleibt „stumm“ angefordert; ohne Signalweg wartet der
    /// Notaus ohne Abfragen auf die Wiederverbindung. `ack`: Notaus-Quittung
    /// der Instrument-Quelle, die dabei aktiv war; vor dem Öffnen muss sie
    /// vorliegen, die Quelle gewechselt oder der Kanal fehlerstumm sein.
    func holdSilenceAfterPanic(hold: TimeInterval = 0.3, ack: PanicAck? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        panicGeneration += 1
        panicHold = panicGeneration
        panicHoldDuration = hold
        // Nur eine Quittung der noch aktiven Quelle speichern (Codex 7706bf5):
        // der Quellwechsel kann vor diesem Auftrag fertig sein — dann hielte
        // die Quittung die abgehängte Altinstanz fest, bedeutungslos.
        panicAck = ack.flatMap { $0.source === sourceKeeper ? $0 : nil }
        updateFade()
        awaitPanicSilence(panicGeneration, since: DispatchTime.now().uptimeNanoseconds)
    }

    /// Wartet auf die Quittung der aktuellen stummen Marke (gleiche Epoche).
    /// Abfrage 2 ms, nach 200 ms ohne Quittung oder bei stehender Engine
    /// 20 ms; ohne Signalweg gar nicht.
    private func awaitPanicSilence(_ g: Int, since start: UInt64) {
        guard g == panicGeneration else { return }                       // jüngerer Notaus übernimmt
        if noSignalPath { panicAwaitsSignal = true; return }
        panicPollsForTest += 1
        let restart = restarts()
        if fade.reached(currentSilentMark()) {
            queue.asyncAfter(deadline: .now() + panicHoldDuration) { [weak self] in self?.endPanicHold(g, restart: restart) }
            return
        }
        let slow = !engine.isRunning || DispatchTime.now().uptimeNanoseconds - start > 200_000_000
        queue.asyncAfter(deadline: .now() + (slow ? .milliseconds(20) : .milliseconds(2))) { [weak self] in
            self?.awaitPanicSilence(g, since: start)
        }
    }

    private func endPanicHold(_ g: Int, restart: Int) {
        guard g == panicGeneration else { return }
        // Neustart während der Haltezeit: die Quittung gehört zur alten
        // Epoche — neu auf Stille in dieser warten.
        if restarts() != restart { return awaitPanicSilence(g, since: DispatchTime.now().uptimeNanoseconds) }
        if let ack = panicAck, !isMuted, sourceKeeper === ack.source, !ack.isAcked() {
            // Quittung fehlt noch: weiter halten, bis sie kommt, die Wache
            // stumm schaltet oder die Quelle wechselt.
            queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in self?.endPanicHold(g, restart: restart) }
            return
        }
        panicHold = nil
        panicAck = nil
        updateFade()
    }
    /// Generation je Auftragseingang (Vertrag 1): ein laufender Auftrag, der
    /// überholt wurde, verdrahtet nicht mehr (Codex 69b9137 P2).
    private var requested = 0
    /// Wartende Quellaufträge (FIFO, Steuerseite).
    private var pendingSources: [(job: Job, completion: (Result) -> Void)] = []
    /// Kanal ohne Signalweg (Synth → Rampe nicht verbunden, Codex f0d7c4d P1):
    /// kein Schnellpfad, keine Rampen-Quittung (die Rampe wird nicht
    /// gezogen); repariert erst mit einer geprüft verbundenen Kette.
    private(set) var noSignalPath = false
    /// Alle von dieser Kette angehängten Effekt-Knoten (schwach): aufgegebene
    /// werden gelöst, Tests prüfen, dass keiner liegen bleibt.
    private let attached = NSHashTable<AVAudioUnit>.weakObjects()
    /// Instanznummer je angehängtem Knoten (R8-3b).
    private var instanceIDs: [ObjectIdentifier: (id: UInt64, liveness: Liveness)] = [:]
    /// Entladen einer Instanz (Steuerseite); AudioEngine leitet nach Main.
    var onRetire: ((UInt64) -> Void)?

    /// Nur Tests: Kante zu diesem Slot-Index scheitern lassen.
    var failConnectForTest: Set<Int> = []
    /// Nur Tests: so oft scheitert die Kante zur Rampe (Bypass/letzter Slot).
    var failFadeEdgeForTest = 0
    /// Nur Tests: Ladeabschluss zurückhalten, bis die Schranke öffnet.
    var holdLoadForTest: DispatchSemaphore?
    /// Nur Tests: Formatsetzungen auf der Steuerseite.
    private(set) var formatSetsForTest = 0
    /// Frist für die Render-Quittung.
    var fadeDeadline: TimeInterval = 0.080
    /// Frist für das Laden eines Plugins.
    var loadDeadline: TimeInterval = 5

    init(engine: AVAudioEngine, source: AVAudioNode, fadeNode: AVAudioUnit, fade: ChannelFade,
         format: AVAudioFormat, queue: DispatchQueue, restarts: @escaping () -> Int = { 0 }) {
        self.engine = engine; self.source = source; self.fadeNode = fadeNode; self.fade = fade
        self.format = format; self.queue = queue; self.restarts = restarts
        active = Array(repeating: nil, count: Self.maxSlots)
    }

    // MARK: Auftrag

    /// Gewünschter Slot (R8-3c): Komponente, optional Plugin-Zustand
    /// (binäre Property-List, vor dem Anhängen gesetzt), `fresh` = immer neu
    /// laden, auch bei gleicher Komponente (Projektpfad).
    struct InsertSpec {
        var desc: AudioComponentDescription
        var state: Data? = nil
        var fresh = false
    }

    /// Auf `queue`. `descs`: gewünschte Belegung (bis `maxSlots`, nil = leer).
    /// `completion` läuft auf `queue`.
    func apply(_ descs: [AudioComponentDescription?], completion: @escaping (Result) -> Void) {
        apply(specs: descs.map { $0.map { InsertSpec(desc: $0) } }, completion: completion)
    }

    func apply(specs: [InsertSpec?], completion: @escaping (Result) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        let wanted = Array((specs + Array(repeating: nil, count: Self.maxSlots)).prefix(Self.maxSlots))
        enqueue(.load(wanted), completion: completion)
    }

    /// Projekt-Commit: losgelöst vorbereitete Kandidaten (siehe
    /// `prepareDetached`) übernehmen, ohne zu laden. Überholt laufende und
    /// wartende interaktive Aufträge (Generation). Nicht übernommene
    /// Kandidaten werden freigegeben.
    func applyPrepared(_ slots: [PreparedSlot], completion: @escaping (Result) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        let padded = Array((slots + Array(repeating: .empty, count: Self.maxSlots)).prefix(Self.maxSlots))
        enqueue(.prepared(wanted: padded.map(\.desc), loaded: padded.map(\.loaded)), completion: completion)
    }

    private func enqueue(_ job: Job, completion: @escaping (Result) -> Void) {
        // Quellaufträge (R8-3d, Codex 0173821 P1) werden nie überholt und
        // überholen nichts: eigene FIFO vor wartenden Insert-Aufträgen, ohne
        // Generation. Ein Wechsel endet immer mit der neuen Quelle.
        if case .source = job {
            if busy { pendingSources.append((job, completion)) } else { start(job, generation: requested, completion: completion) }
            return
        }
        requested += 1
        if busy {
            if let old = pending {
                old.completion(Result(slots: nil, error: nil, latency: latency))   // überholt
            }
            pending = (job, completion)
            return
        }
        start(job, generation: requested, completion: completion)
    }

    private func start(_ job: Job, generation g: Int,
                       completion: @escaping (Result) -> Void) {
        busy = true
        let finish: (Result) -> Void = { [weak self] result in
            completion(result)
            guard let self else { return }
            self.busy = false
            if !self.pendingSources.isEmpty {
                let next = self.pendingSources.removeFirst()
                self.start(next.job, generation: self.requested, completion: next.completion)
            } else if let next = self.pending {
                self.pending = nil
                self.start(next.job, generation: self.requested, completion: next.completion)
            }
        }
        var project = false
        if case .prepared = job { project = true }
        let isProject = project
        let proceed: (_ wanted: [AudioComponentDescription?], _ loaded: [Loaded]) -> Void = { [weak self] wanted, loaded in
            guard let self else { return }
            guard g == self.requested else {                             // überholt vor dem Umbau (Handles enden auf Main)
                return finish(Result(slots: nil, error: nil, latency: self.latency))
            }
            self.rebuild(wanted: wanted, loaded: loaded, generation: g, project: isProject, done: finish)
        }
        switch job {
        case .load(let specs): load(specs) { proceed(specs.map { $0?.desc }, $0) }
        case .prepared(let wanted, let loaded): proceed(wanted, loaded)
        case .source(let node, let keeper, let quiesce): swapSource(node, keeper: keeper, quiesce: quiesce, generation: g, done: finish)
        }
    }

    /// Ein losgelöst vorbereiteter Slot (Projektpfad).
    struct PreparedSlot: @unchecked Sendable {   // Knoten nur auf der Steuerseite angefasst
        var desc: AudioComponentDescription?
        var loaded: LoadedSlot
        static let empty = PreparedSlot(desc: nil, loaded: .empty)
    }

    /// Projektpfad: je Slot frisch laden, Zustand setzen (fehlend = Plugin-
    /// Standard), Format auf beiden Bussen setzen — losgelöst, nicht
    /// angehängt, abseits der Steuerseite. Die Frist gilt bis zum Ende der
    /// Vorbereitung. `completion` auf `queue`.
    static func prepareDetached(_ specs: [InsertSpec?], format: AVAudioFormat, deadline: TimeInterval,
                                queue: DispatchQueue, completion: @escaping ([PreparedSlot]) -> Void) {
        let padded = Array((specs + Array(repeating: nil, count: maxSlots)).prefix(maxSlots))
        loadUnits(padded, keep: { _, _ in nil }, format: format, deadline: deadline, queue: queue, hold: nil) { loaded in
            completion(zip(padded, loaded).map { spec, slot in
                if case .new(let u) = slot { return PreparedSlot(desc: spec?.desc, loaded: .prepared(u)) }
                return PreparedSlot(desc: spec?.desc, loaded: slot)
            })
        }
    }

    var latency: Double {
        active.compactMap { $0?.unit.node.auAudioUnit.latency }.reduce(0, +)
    }

    /// Verbundener Stand; gewünschte, nicht verbundene Slots mit Grund.
    private func report(wanted: [AudioComponentDescription?], reasons: [Int: String], error: String?) -> Result {
        var slots = Array(repeating: SlotState.empty, count: Self.maxSlots)
        for i in 0..<Self.maxSlots {
            // Verbunden hat Vorrang (auch ein anderer als der gewünschte —
            // der Fehler des Auftrags steht in `error`), Codex 69b9137 P3.
            if let a = active[i] {
                slots[i] = .active(name: a.unit.node.name)
            } else if wanted[i] != nil {
                slots[i] = .unavailable(reason: reasons[i] ?? "nicht übernommen")
            }
        }
        var editors: [EditorTarget?] = Array(repeating: nil, count: Self.maxSlots)
        for i in 0..<Self.maxSlots {
            if let a = active[i], let entry = instanceIDs[ObjectIdentifier(a.unit)] {
                editors[i] = EditorTarget(instance: entry.id, component: a.desc, owner: a.unit, liveness: entry.liveness)
            }
        }
        return Result(slots: slots, error: error, latency: latency, editors: editors, noSignalPath: noSignalPath)
    }

    // MARK: Laden (asynchron, Ergebnis auf `queue`)

    typealias Loaded = LoadedSlot
    enum LoadedSlot {
        case keep(PluginHandle)                      // derselbe Effekt bleibt an seinem Platz
        case new(PluginHandle)
        case prepared(PluginHandle)                  // Projektpfad: Zustand und Format schon gesetzt
        case failed(String)

        /// Frisch geladener Knoten (gehört dem Auftrag, bis er verbunden ist).
        var fresh: PluginHandle? {
            switch self { case .new(let u), .prepared(let u): return u; default: return nil }
        }
        case empty
    }

    private func load(_ specs: [InsertSpec?], then: @escaping ([Loaded]) -> Void) {
        let active = self.active
        Self.loadUnits(specs, keep: { i, desc in
            guard let current = active[i], Self.same(current.desc, desc) else { return nil }
            return current.unit
        }, format: nil, deadline: loadDeadline, queue: queue, hold: holdLoadForTest, then: then)
    }

    /// Laden je Slot auf der Lade-Queue; Zustand (und optional Format)
    /// vor Fristende. `keep`: vorhandener Knoten bei gleicher Komponente
    /// (nicht bei `fresh`). Ergebnis auf `queue`.
    private static func loadUnits(_ specs: [InsertSpec?], keep: (Int, AudioComponentDescription) -> PluginHandle?,
                                  format: AVAudioFormat?, deadline: TimeInterval, queue: DispatchQueue,
                                  hold: DispatchSemaphore?, then: @escaping ([Loaded]) -> Void) {
        let results = LoadResults(count: maxSlots)
        let group = DispatchGroup()
        let then = Handoff(then)
        for (i, spec) in specs.enumerated() {
            guard let spec else { continue }
            let desc = spec.desc
            if !spec.fresh, let unit = keep(i, desc) { results.set(i, .keep(unit)); continue }
            let state = spec.state
            guard desc.componentType == kAudioUnitType_Effect else { results.set(i, .failed("kein Audioeffekt")); continue }
            group.enter()
            let ticket = LoadTicket(deadline: deadline)                // Gesamtfrist ab Auftrag
            let formatBox = FormatBox(format)
            // Instanziieren auf Main (Prüflauf R8-3d, 22.11.: Plugins wie
            // Cardinal legen beim Laden Fenster an — abseits von Main bricht
            // AppKit ab; Planarium lädt ebenso von Main). `instantiate` ruft
            // seinen Abschluss teils synchron: ein langsames AUv2 hält Main
            // kurz an, nie die Steuerseite (Fader, Neustart, Ladefrist).
            // Test-Halt davor auf der Lade-Queue (blockiert Main nicht).
            loadQueue.async {
                hold?.wait(); hold?.signal()
                DispatchQueue.main.async {
                guard !ticket.expired else { return }                  // abgelaufen: Plugin gar nicht starten
                AVAudioUnit.instantiate(with: desc, options: []) { unit, error in
                  deliverPluginOnMain(unit, error) { unit, error in
                    // Ab hier gehört die Instanz dem Main-Register; verworfene
                    // Handles enden hier auf Main.
                    let plugin = unit.map(PluginHandle.init)
                    // Später Rückruf: nicht mehr vorbereiten (Timer meldet).
                    if ticket.expired { return }
                    // Zustand (und Format) vor dem Anhängen; die Frist gilt bis hier.
                    var outcome: Loaded = plugin.map { .new($0) }
                        ?? .failed(error.map { "Laden: \($0.localizedDescription)" } ?? "Laden fehlgeschlagen")
                    if let plugin, let state, let reason = restore(state, into: plugin.node.auAudioUnit) {
                        outcome = .failed(reason)
                    }
                    if case .new(let u) = outcome, let f = formatBox.format, let reason = setFormat(f, on: u.node.auAudioUnit) {
                        outcome = .failed(reason)
                    }
                    guard ticket.claimInTime() else { return }
                    results.set(i, outcome)
                    group.leave()
                  }
                }
                }
            }
            // Schwach: der Timer hält kein Ergebnis (und damit keinen Handle)
            // bis Fristende fest. Gewinnt er, hält `notify` die Ergebnisse noch.
            queue.asyncAfter(deadline: .now() + deadline) { [weak results] in
                guard ticket.claim() else { return }
                results?.set(i, .failed("Zeitgrenze beim Laden"))
                group.leave()
            }
        }
        group.notify(queue: queue) { then.value(results.all) }
    }

    private final class FormatBox: @unchecked Sendable {   // unveränderlich
        let format: AVAudioFormat?
        init(_ f: AVAudioFormat?) { format = f }
    }

    /// Stereoformat auf Bus 0 ein/aus setzen; `nil` = gesetzt, sonst Grund.
    private static func setFormat(_ format: AVAudioFormat, on au: AUAudioUnit) -> String? {
        guard au.inputBusses.count > 0, au.outputBusses.count > 0 else { return "kein Ein-/Ausgang" }
        do {
            if au.renderResourcesAllocated { au.deallocateRenderResources() }
            try au.inputBusses[0].setFormat(format)
            try au.outputBusses[0].setFormat(format)
        } catch {
            return "Format nicht unterstützt (Stereo \(Int(format.sampleRate)) Hz)"
        }
        return nil
    }

    // MARK: Umbau

    private typealias Candidate = (index: Int, desc: AudioComponentDescription, unit: PluginHandle, isNew: Bool)

    /// `project`: Projekt-Übernahme (R8-3c) — nie eine alte Kette als
    /// Ergebnis: umverbunden wird erst nach bestätigter Stille (bei
    /// laufender Engine wird weiter gewartet; die Startsperre hält, der
    /// Wächter meldet; Codex 87bc683 P2), bei abgelehnter Direktkante
    /// trocken, sonst kein Signalweg.
    private func rebuild(wanted: [AudioComponentDescription?], loaded: [Loaded], generation g: Int,
                         project: Bool = false, done: @escaping (Result) -> Void) {
        var reasons: [Int: String] = [:]
        var candidates: [Candidate] = []
        for i in 0..<Self.maxSlots {
            switch loaded[i] {
            case .empty: break
            case .failed(let reason): reasons[i] = reason
            case .keep(let unit): candidates.append((i, wanted[i]!, unit, false))
            case .new(let unit), .prepared(let unit):
                var isPrepared = false
                if case .prepared = loaded[i] { isPrepared = true }
                if let reason = prepare(unit, formatReady: isPrepared) {
                    reasons[i] = reason
                    if unit.node.engine === engine { engine.detach(unit.node) }
                } else {
                    candidates.append((i, wanted[i]!, unit, true))
                }
            }
        }
        // Unverändert (gleiche Kette, nichts Neues): kein Umbau, keine Rampe.
        let unchanged = !noSignalPath && candidates.allSatisfy { !$0.isNew }
            && candidates.map(\.index) == active.indices.filter { active[$0] != nil }
        if unchanged { return done(report(wanted: wanted, reasons: reasons, error: nil)) }

        let discardNew = { [self] in
            for c in candidates where c.isNew { retire(c.unit) }
        }
        // Ohne Signalweg wird die Rampe nicht gezogen: nicht auf ihre
        // Quittung warten (es klingt nichts, das knacken könnte).
        let wait: (@escaping (Bool) -> Void) -> Void = noSignalPath
            ? { [self] then in _ = claimSilence(); then(true) }
            : project ? { [self] then in waitConfirmed(g, then: then) }
            : { [self] then in waitForSilence(then: then) }
        wait { [self] reached in
            guard g == requested else {                                  // überholt während der Rampe
                discardNew()
                openFade()
                return done(Result(slots: nil, error: nil, latency: latency))
            }
            guard reached || !engine.isRunning else {
                // Kein Render bei laufender Engine: Kette bleibt, wie sie ist.
                discardNew()
                openFade()
                return done(report(wanted: wanted, reasons: reasons,
                                   error: "keine Audioverarbeitung – erneut versuchen"))
            }
            let previous: [Candidate] = active.indices.compactMap { i in
                active[i].map { (i, $0.desc, $0.unit, false) }
            }
            var chain = candidates
            wiring: while true {
                switch wire(chain) {
                case .ok:
                    break wiring
                case .slotFailed(let k):
                    reasons[chain.remove(at: k).index] = "Verbindung abgelehnt"
                case .bypassFailed:
                    // Auch Synth → Rampe abgelehnt: letzte funktionierende Kette
                    // geprüft zurück (Codex 69b9137 P1); sonst trocken; sonst
                    // kein Signalweg. Die Meldung sagt, was tatsächlich gilt.
                    discardNew()
                    let message: String
                    if !project, !previous.isEmpty, wire(previous) == .ok {
                        message = "Verbindung abgelehnt – vorherige Kette bleibt"
                    } else if wire([]) == .ok {
                        release(previous)
                        active = Array(repeating: nil, count: Self.maxSlots)
                        message = "Verbindung abgelehnt – Kanal ohne Effekte"
                    } else {
                        release(previous)
                        active = Array(repeating: nil, count: Self.maxSlots)
                        noSignalPath = true
                        openFade()
                        return done(report(wanted: wanted, reasons: reasons,
                                           error: "Kanal ohne Signalweg – erneut versuchen"))
                    }
                    noSignalPath = false
                    openFade()
                    return done(report(wanted: wanted, reasons: reasons, error: message))
                }
            }
            // Nicht mehr verwendete Knoten lösen (erst nach geprüfter Verbindung).
            let keptUnits = Set(chain.map { ObjectIdentifier($0.unit) })
            for old in previous where !keptUnits.contains(ObjectIdentifier(old.unit)) { retire(old.unit) }
            for c in candidates where c.isNew && !keptUnits.contains(ObjectIdentifier(c.unit)) { retire(c.unit) }
            active = Array(repeating: nil, count: Self.maxSlots)
            for c in chain { active[c.index] = (c.desc, c.unit) }
            noSignalPath = false                                         // geprüft verbunden
            openFade()
            done(report(wanted: wanted, reasons: reasons, error: nil))
        }
    }

    /// Quellentausch (R8-3d): Stille bestätigt abwarten (wie Projektpfad),
    /// alte Quelle beruhigen, alte Quelle abziehen, neue mit den vorhandenen
    /// Inserts verbinden — abgelehnter Insert fällt heraus, abgelehnte
    /// Direktkante → noch ein Versuch trocken, sonst kein Signalweg.
    private func swapSource(_ node: AVAudioNode, keeper: AnyObject?, quiesce: @escaping Quiesce,
                            generation g: Int, done: @escaping (Result) -> Void) {
        let wanted = active.map { $0?.desc }
        let pulled = !noSignalPath
        let wait: (@escaping (Bool) -> Void) -> Void = noSignalPath
            ? { [self] then in _ = claimSilence(); then(true) }
            : { [self] then in waitSilentAnyGeneration(then: then) }
        wait { [self] _ in
            quiesce(pulled) { [self] in
                engine.disconnectNodeOutput(source)
                // Erst den rohen Knoten ersetzen, dann den alten Halter lösen.
                let oldKeeper = sourceKeeper
                source = node
                sourceKeeper = keeper
                panicAck = nil                                           // alte Quelle: Quittung zählt nicht mehr
                withExtendedLifetime(oldKeeper) {}
                if isMuted { isMuted = false; onUnmuted?() }             // neue Quelle: Stummschaltung endet
                var reasons: [Int: String] = [:]
                var chain: [Candidate] = active.indices.compactMap { i in active[i].map { (i, $0.desc, $0.unit, false) } }
                let all = chain
                var error: String?
                wiring: while true {
                    switch wire(chain) {
                    case .ok:
                        break wiring
                    case .slotFailed(let k):
                        reasons[chain.remove(at: k).index] = "Verbindung abgelehnt"
                    case .bypassFailed:
                        if wire([]) == .ok { error = "Verbindung abgelehnt – Kanal ohne Effekte"; break wiring }
                        release(all)
                        active = Array(repeating: nil, count: Self.maxSlots)
                        noSignalPath = true
                        openFade()
                        return done(report(wanted: wanted, reasons: reasons, error: "Kanal ohne Signalweg – erneut versuchen"))
                    }
                }
                let kept = Set(chain.map { ObjectIdentifier($0.unit) })
                for c in all where !kept.contains(ObjectIdentifier(c.unit)) { retire(c.unit) }
                active = Array(repeating: nil, count: Self.maxSlots)
                for c in chain { active[c.index] = (c.desc, c.unit) }
                noSignalPath = false
                openFade()
                done(report(wanted: wanted, reasons: reasons, error: error))
            }
        }
    }

    /// Formate setzen und anhängen; `nil` = bereit, sonst Grund.
    private func prepare(_ plugin: PluginHandle, formatReady: Bool = false) -> String? {
        let unit = plugin.node
        if formatReady {
            // Vorbereitet: nur prüfen, keine Plugin-Arbeit auf der Steuerseite.
            let au = unit.auAudioUnit
            guard au.inputBusses.count > 0, au.outputBusses.count > 0,
                  au.inputBusses[0].format == format, au.outputBusses[0].format == format else {
                return "Format nicht unterstützt (Stereo \(Int(format.sampleRate)) Hz)"
            }
        } else {
            formatSetsForTest += 1
            if let reason = Self.setFormat(format, on: unit.auAudioUnit) { return reason }
        }
        do { try Self.catching { engine.attach(unit) } } catch { return "Anhängen abgelehnt" }
        attached.add(unit)
        instanceIDs[ObjectIdentifier(plugin)] = (Self.nextInstanceID(), Liveness())
        return nil
    }

    private enum WireOutcome: Equatable {
        case ok
        case slotFailed(Int)        // Index in der Kette
        case bypassFailed           // leere Kette: Synth → Rampe abgelehnt
    }

    /// Kette `source → c… → fade` verbinden und jede Kante prüfen.
    private func wire(_ chain: [Candidate]) -> WireOutcome {
        engine.disconnectNodeOutput(source)
        for case let old? in active where old.unit.node.engine === engine { engine.disconnectNodeOutput(old.unit.node) }
        for c in chain where c.unit.node.engine === engine { engine.disconnectNodeOutput(c.unit.node) }
        var from: AVAudioNode = source
        for (k, c) in chain.enumerated() {
            do {
                if failConnectForTest.contains(c.index) { throw ChannelFade.Failure(description: "Test") }
                try Self.catching { engine.connect(from, to: c.unit.node, format: format) }
            } catch { return .slotFailed(k) }
            guard isWired(from, to: c.unit.node) else { return .slotFailed(k) }
            from = c.unit.node
        }
        let failed: WireOutcome = chain.isEmpty ? .bypassFailed : .slotFailed(chain.count - 1)
        do {
            if failFadeEdgeForTest > 0 { failFadeEdgeForTest -= 1; throw ChannelFade.Failure(description: "Test") }
            try Self.catching { engine.connect(from, to: fadeNode, format: format) }
        } catch { return failed }
        return isWired(from, to: fadeNode) ? .ok : failed
    }

    private func isWired(_ from: AVAudioNode, to: AVAudioNode) -> Bool {
        engine.inputConnectionPoint(for: to, inputBus: 0)?.node === from
    }

    /// Rampe stumm und Quittung abwarten, ohne die Queue zu blockieren (Poll
    /// alle 2 ms, Frist monoton). Startet die Engine dazwischen neu
    /// (Gerätewechsel), wird neu angefordert und die Frist neu gesetzt.
    private func waitForSilence(fresh: Bool = false, then: @escaping (Bool) -> Void) {
        // Nach einem Neustart frische Marke: eine Quittung von vorher zählt
        // nicht (Codex f0d7c4d P2).
        let token = claimSilence(fresh: fresh)
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(fadeDeadline * 1e9)
        poll(token, deadline: deadline, restart: restarts(), then: Handoff(then))
    }

    /// Projektpfad: Stille abwarten, bis quittiert, die Engine steht (kein
    /// Render, nichts knackt) oder der Auftrag überholt ist.
    private func waitConfirmed(_ g: Int, then: @escaping (Bool) -> Void) {
        waitForSilence { [self] reached in
            if reached || !engine.isRunning || g != requested { return then(reached) }
            silenceRetriesForTest += 1
            waitConfirmed(g, then: then)
        }
    }

    /// Stille bestätigt abwarten, unabhängig von der Auftragsgeneration
    /// (Quellauftrag); ohne laufende Engine ist nichts hörbar.
    private func waitSilentAnyGeneration(then: @escaping (Bool) -> Void) {
        waitForSilence { [self] reached in
            if reached || !engine.isRunning { return then(reached) }
            silenceRetriesForTest += 1
            waitSilentAnyGeneration(then: then)
        }
    }

    /// Nur Tests: erneute Wartezyklen im Projektpfad.
    private(set) var silenceRetriesForTest = 0

    private func poll(_ token: UInt32, deadline: UInt64, restart: Int, then: Handoff<(Bool) -> Void>) {
        if restarts() != restart { return waitForSilence(fresh: true, then: then.value) }
        if fade.reached(token) { return then.value(true) }
        if DispatchTime.now().uptimeNanoseconds >= deadline { return then.value(false) }
        queue.asyncAfter(deadline: .now() + .milliseconds(2)) { [weak self] in
            self?.poll(token, deadline: deadline, restart: restart, then: then)
        }
    }

    /// Knoten endgültig lösen: Bedienfeld-Zugriff entwerten, Main melden,
    /// aus dem Graph nehmen. Ressourcen gibt das Register auf Main frei,
    /// wenn der letzte Handle endet.
    private func retire(_ plugin: PluginHandle) {
        if let entry = instanceIDs.removeValue(forKey: ObjectIdentifier(plugin)) {
            entry.liveness.retire()
            onRetire?(entry.id)
        }
        let unit = plugin.node
        if unit.engine === engine { engine.detach(unit) }
    }

    /// Aufgegebene Knoten lösen (aus dem Graph, Ressourcen frei).
    private func release(_ chain: [Candidate]) {
        for c in chain { retire(c.unit) }
    }

    /// Nur Tests: von dieser Kette angehängte, noch im Graph hängende Knoten.
    var attachedInsertCountForTest: Int {
        attached.allObjects.filter { $0.engine === engine }.count
    }

    /// Nur Tests: Neustart-Pfad des Wartens direkt anstoßen.
    func waitForSilenceAfterRestartForTest(then: @escaping (Bool) -> Void) {
        waitForSilence(fresh: true, then: then)
    }

    /// Nur Tests: speist die Kette die Rampe (Synth oder letzter Insert)?
    var fadeIsFedForTest: Bool { engine.inputConnectionPoint(for: fadeNode, inputBus: 0)?.node != nil }

    /// Nur Tests: Knotennamen der verbundenen Kette von der Quelle zur Rampe.
    var wiredNamesForTest: [String] {
        var names: [String] = []
        var node: AVAudioNode = fadeNode
        while let point = engine.inputConnectionPoint(for: node, inputBus: 0), let up = point.node, up !== source {
            names.insert((up as? AVAudioUnit)?.name ?? "?", at: 0)
            node = up
        }
        return names
    }

    // MARK: Hilfen

    static func same(_ a: AudioComponentDescription, _ b: AudioComponentDescription) -> Bool {
        a.componentType == b.componentType && a.componentSubType == b.componentSubType
            && a.componentManufacturer == b.componentManufacturer
    }

    private static func isActive(_ slot: (desc: AudioComponentDescription, unit: PluginHandle)?,
                                 _ desc: AudioComponentDescription?) -> Bool {
        guard let slot, let desc else { return false }
        return same(slot.desc, desc)
    }

    /// Plugin-Zustand setzen (`fullStateForDocument`). Apple meldet beim
    /// Setzen keinen Erfolg — beobachtbar sind nur ungültige Daten und
    /// gefangene Ausnahmen; stilles Ignorieren durch ein Plugin bleibt eine
    /// Grenze. `nil` = gesetzt.
    static func restore(_ state: Data, into au: AUAudioUnit) -> String? {
        guard let dict = (try? PropertyListSerialization.propertyList(from: state, options: [], format: nil))
                as? [String: Any] else { return "Zustand ungültig" }
        do { try catching { au.fullStateForDocument = dict } } catch { return "Zustand abgelehnt" }
        return nil
    }

    /// Plugin-Zustand lesen (`fullStateForDocument`, sonst `fullState`) als
    /// binäre Property-List. `nil` bei Fehler (Aufrufer behält alte Bytes).
    static func captureState(of au: AUAudioUnit) -> Data? {
        var dict: [String: Any]?
        do { try catching { dict = au.fullStateForDocument ?? au.fullState } } catch { return nil }
        guard let dict else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    }

    private static func catching(_ body: () -> Void) throws {
        do { try HarmonyObjCCatch.perform(body) }
        catch { throw ChannelFade.Failure(description: error.localizedDescription) }
    }
}

/// Genau einer von Rückruf und Zeitgrenze gewinnt.
/// Ladeauftrag mit absoluter, monotoner Frist (Codex 05dbfd4): der Timer
/// beansprucht unbedingt (`claim`), der Plugin-Rückruf nur innerhalb der
/// Frist (`claimInTime`). Läuft der Rückruf synchron auf Main, kann der
/// Timer nicht vorher feuern — die Frist gilt trotzdem.
final class LoadTicket: @unchecked Sendable {   // `once` sperrt selbst; `end` unveränderlich
    private let once = Once()
    private let end: UInt64
    init(deadline: TimeInterval) {
        end = DispatchTime.now().uptimeNanoseconds + UInt64(max(0, deadline) * 1e9)
    }
    var expired: Bool { DispatchTime.now().uptimeNanoseconds >= end }
    func claim() -> Bool { once.claim() }
    func claimInTime() -> Bool { !expired && once.claim() }
}

/// Ergebnis von `AVAudioUnit.instantiate` auf Main weiterreichen (synchron,
/// wenn der Rückruf schon dort kommt; asynchrone AUv3-Rückrufe kommen von
/// beliebigen Threads — wie Planarium). Der Knoten reist als zusätzlich
/// gehaltene Referenz, die erst auf Main übernommen wird: kein Kasten auf dem
/// Rückruf-Thread, der den Knoten länger halten könnte als Main
/// (`PluginLifetime.swift`; die eigene Referenz des Systems bis zur Rückkehr
/// seines Rückrufs liegt außerhalb).
func deliverPluginOnMain(_ unit: AVAudioUnit?, _ error: Error?,
                         _ body: @escaping (AVAudioUnit?, Error?) -> Void) {
    if Thread.isMainThread { return body(unit, error) }
    let token = unit.map { Unmanaged.passRetained($0) }
    let rest = Handoff((body, error))
    DispatchQueue.main.async {
        let (body, error) = rest.value
        body(token?.takeRetainedValue(), error)
    }
}

final class Once: @unchecked Sendable {
    // @unchecked Sendable: `done` nur unter `lock`.
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Ergebnisse je Slot; Rückrufe kommen von beliebigen Threads.
private final class LoadResults: @unchecked Sendable {
    // @unchecked Sendable: `values` nur unter `lock`.
    private let lock = NSLock()
    private var values: [InsertChain.LoadedSlot]
    init(count: Int) { values = Array(repeating: .empty, count: count) }
    func set(_ i: Int, _ v: InsertChain.LoadedSlot) { lock.lock(); values[i] = v; lock.unlock() }
    var all: [InsertChain.LoadedSlot] { lock.lock(); defer { lock.unlock() }; return values }
}

/// Übergabe eines Abschlusses an die Steuerseite (läuft nur dort).
final class Handoff<T>: @unchecked Sendable {
    // @unchecked Sendable: `value` wird genau auf einer seriellen Queue ausgeführt.
    let value: T
    init(_ value: T) { self.value = value }
}
