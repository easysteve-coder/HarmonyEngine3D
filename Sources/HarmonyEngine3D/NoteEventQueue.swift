import Foundation
import HarmonyAtomics

// MARK: – NoteEvent

/// Kompaktes Ereignis für den SPSC-Ringpuffer.
/// Wird vom Producer geschrieben und vom Audio-Thread (Consumer) gelesen.
/// Pure Value Type – kein Heap-Zugriff bei Kopie.
///
/// Producer-Identität (korrigiert, Runde 016 / F-02): NICHT "der Main Thread" —
/// noteOn/noteOff kommen real vom SceneKit-Render-Thread (HarmonyScene-Events) und
/// vom GameController-Handler-Thread (CH3/Gamepad), paramUpdate vom Main Thread
/// (Combine). `AudioEngine.commandQueue` ist die alleinige Serialisierungsgrenze,
/// die diese Aufrufer-Threads auf einen einzigen logischen Producer pro Queue
/// abbildet — siehe `AudioEngine.swift`. `push()`/`pop()` selbst bleiben SPSC-korrekt
/// nur unter dieser Voraussetzung: „ein Producer" heißt „ein Thread ruft push() auf",
/// nicht „ein bestimmter benannter Thread".
///
/// Das `params`-Feld ist nur für `.paramUpdate`-Events relevant.
/// Bei allen anderen Kinds enthält es `.defaults` (Null-Overhead, da struct).

struct NoteEvent {
    enum Kind: UInt8 {
        case noteOn      = 1
        case noteOff     = 2
        case allOff      = 3
        case paramUpdate = 4   // Synth-Parameter-Update (Audio-Thread liest SynthParams)
    }
    let kind:     Kind
    let note:     UInt8
    let velocity: UInt8
    let params:   SynthParams   // nur für .paramUpdate relevant, sonst .defaults
    /// Fälligkeit als Render-Sampelzeit (R8-2b). `NoteEvent.immediate` heißt
    /// „am Anfang des nächsten Blocks“ (bisheriges Verhalten); Sample 0 ist
    /// ein gültiges Ziel und deshalb nicht der Marker.
    let due:      Int64
    /// Zeitbasis, auf die `due` sich bezieht (Epoche der Sampleuhr, R8-2b).
    /// Ein geplantes Ereignis einer anderen Epoche ist veraltet: Start
    /// verworfen, Off sofort. Für sofortige Ereignisse ohne Bedeutung.
    let epoch:    Int64
    /// Anschlag-ID (R8-2b): ein Off mit ID ≠ 0 löst nur den Anschlag mit
    /// derselben ID; 0 = ungebunden (löst die Taste wie bisher).
    let strike:   UInt32
    /// Mindest-Haltedauer in Samples ab dem ausgeführten On (2c, Stephan:
    /// kurzer Durchflug soll hörbar sein). Ein früheres Off desselben
    /// Anschlags wird auf Start + Haltedauer verschoben. 0 = keine.
    let hold:     UInt32
    /// Nur On (R8-2c): Anschlag, den dieses On ersetzt (Neuanschlag, ≠ 0).
    /// Wird das On verworfen (Zeitbruch, volle Liste), löst der Synth die
    /// Taste — der ersetzte Ton verstummt, nie eine hängende Note.
    let replaces: UInt32
    /// Nur geplante Ereignisse: Lücken-Generation des Ziel-Synths beim
    /// Einreihen. Ein Start mit älterer Generation, fällig vor dem letzten
    /// Wiedereinstieg, stammt aus der Lücke und wird verworfen — auch wenn
    /// er erst Blöcke später zugestellt wird (Codex 2c0385e P2).
    let gap: UInt32

    static let immediate = Int64.min
    var isImmediate: Bool { due == Self.immediate }

    /// Standard-Init mit optionalem params-Default.
    init(kind: Kind, note: UInt8, velocity: UInt8, params: SynthParams = .defaults,
         due: Int64 = NoteEvent.immediate, epoch: Int64 = 0, strike: UInt32 = 0, hold: UInt32 = 0,
         replaces: UInt32 = 0, gap: UInt32 = 0) {
        self.kind     = kind
        self.note     = note
        self.velocity = velocity
        self.params   = params
        self.due      = due
        self.epoch    = epoch
        self.strike   = strike
        self.hold     = hold
        self.replaces = replaces
        self.gap      = gap
    }

    /// Dasselbe Ereignis mit anderer Fälligkeit (Einreihen am Blockanfang).
    func withDue(_ d: Int64) -> NoteEvent {
        NoteEvent(kind: kind, note: note, velocity: velocity, params: params, due: d, epoch: epoch, strike: strike, hold: hold,
                  replaces: replaces, gap: gap)
    }
}

// MARK: – NoteEventQueue
//
// SPSC-Ringpuffer (ein Producer, ein Consumer) mit zustellbarem Notaus (R8-0c).
//
// ── Rollen ────────────────────────────────────────────────────────────────────
//   Producer: genau EIN Thread — `AudioEngine.commandQueue` (bzw. im Test der
//             aufrufende Thread). Schreibt `writeSeq`, `cutSeq`, Puffer-Slots.
//   Consumer: der Audio-Render-Thread (`SynthNode`-Rendercallback). Schreibt
//             `readSeq`; `handledCut` ist rein lokal.
//   Ruft mehr als ein Thread `push`/`requestCut` auf, ist der Vertrag verletzt;
//   der Ring erzwingt das nicht (Aufgabe des Aufrufers).
//
// ── Atomarer Vertrag ──────────────────────────────────────────────────────────
//   `writeSeq`, `readSeq` und `cutSeq` sind fortlaufende 64-Bit-Zähler (kein
//   Modulo, kein Überlauf in realer Laufzeit) in atomaren Zellen
//   (`HarmonyAtomics`, Acquire/Release):
//     push:  r = load_acquire(readSeq); w - r < capacity? → Slot w schreiben →
//            store_release(writeSeq, w + 1)
//     pop:   w = load_acquire(writeSeq); r < w? → Slot r lesen →
//            store_release(readSeq, r + 1)
//   Acquire auf dem fremden Zähler macht den Slot-Inhalt sichtbar; Release auf
//   dem eigenen gibt ihn frei. Vorher (bis 3.9.11) waren die Indizes
//   gewöhnliche Variablen mit `OSMemoryBarrier()` — Barrieren ordnen, machen
//   den Zugriff aber nicht atomar (formal ein Datenwettlauf).
//
// ── Zustellbarer Notaus: die Schnittmarke ─────────────────────────────────────
//   `requestCut()` läuft NICHT durch den Ring und kann daher nicht verloren
//   gehen. Es setzt `cutSeq` auf die aktuelle Schreibposition (Release). Der
//   Consumer arbeitet bis zu dieser Position ab und wendet dabei nur
//   Parameter-Updates an (Noten vor dem Schnitt sind abgeschnitten), meldet
//   dann `.cut` (→ alle Stimmen in Release) und fährt mit späteren Ereignissen
//   normal fort. Mehrere Schnitte vor dem nächsten Render fallen zusammen.
//   Verwendet für: All-Notes-Off/Panic und als Rückfall, wenn ein `.noteOff`
//   oder `.allOff` keinen Platz im Ring findet (dann endet der ganze Kanal —
//   gröber, aber nie eine hängende Note).
//
// ── Kapazität und Verlust ─────────────────────────────────────────────────────
//   256 Ereignisse. Ein verworfenes `.noteOn` ist eine fehlende Note (kein
//   Hänger); ein verworfenes `.paramUpdate` lässt den Klang bis zum nächsten
//   Update auf altem Stand (bekannte Grenze). Beides wird gezählt.

final class NoteEventQueue: @unchecked Sendable {
    // @unchecked Sendable: Thread-Sicherheit kommt aus dem SPSC-Vertrag oben;
    // geteilte Zustände liegen ausschließlich in den atomaren Zellen.

    static let capacity = 256

    /// Schritt für den Consumer.
    enum Step {
        case event(NoteEvent)
        case cut
    }

    private let slots: UnsafeMutablePointer<NoteEvent>
    // Zellen: [0] writeSeq, [1] readSeq, [2] cutSeq
    private let cells: UnsafeMutablePointer<Int64>

    // Nur Producer:
    private(set) var droppedEventCount = 0
    private(set) var overflowCutCount  = 0
    /// Parameterstand, der nicht in den vollen Ring passte (neuester gilt).
    /// Wird vor jedem späteren Ereignis zuerst eingereiht: ein später
    /// angenommenes On findet die Parameter also immer schon vor sich im Ring
    /// (Codex-Review R8-UI-4, P2). Ohne weiteres Ereignis wartet er bis zum
    /// nächsten `push`/`flushPendingParams`.
    private(set) var pendingParams: NoteEvent?

    // Nur Consumer:
    private var handledCut: Int64 = 0

    init() {
        slots = .allocate(capacity: Self.capacity)
        slots.initialize(repeating: NoteEvent(kind: .allOff, note: 0, velocity: 0),
                         count: Self.capacity)
        cells = .allocate(capacity: 4)
        cells.initialize(repeating: 0, count: 4)
    }

    deinit {
        slots.deinitialize(count: Self.capacity)
        slots.deallocate()
        cells.deinitialize(count: 4)
        cells.deallocate()
    }

    private var writeCell: UnsafeMutablePointer<Int64> { cells }
    private var readCell:  UnsafeMutablePointer<Int64> { cells + 1 }
    /// Schnitt als EIN Wort (Codex a85a7f3): Position (obere 40 Bit) und
    /// Marke (untere 23 Bit, z. B. die zuletzt angeforderte Panic-ID einer
    /// Instrument-Bindung) — Position und Marke sind nie gemischt.
    private var cutCell:   UnsafeMutablePointer<Int64> { cells + 2 }
    static let cutTagBits: Int64 = 23
    static let cutTagMask: Int64 = (1 << cutTagBits) - 1
    /// Producer: Marke, die jeder folgende Schnitt trägt (monoton; 0 = keine).
    var cutTag: Int64 = 0
    /// Schnitt-Version (Codex 345cd93): zählt jeden `requestCut` — auch an
    /// unveränderter Position ist ein neuer Schnitt erkennbar.
    private var cutSeqCell: UnsafeMutablePointer<Int64> { cells + 3 }

    // MARK: – Producer-API (genau ein Thread)

    /// Reiht ein Ereignis ein. `false`, wenn der Ring voll ist.
    /// Ein `.noteOff`/`.allOff` oder Ersatz-On (`replaces ≠ 0`) ohne Platz
    /// wird zu einem Schnitt hochgestuft
    /// (zustellbar); gemeldet wird trotzdem `false`.
    @discardableResult
    func push(_ event: NoteEvent) -> Bool {
        if event.kind == .allOff {
            requestCut()
            return true
        }
        if event.kind == .paramUpdate {
            pendingParams = nil                     // neuerer Stand ersetzt den wartenden
        } else if !flushPendingParams() {
            // Parameter warten noch: kein Ereignis darf sie überholen.
            return overflow(event)
        }
        guard store(event) else {
            if event.kind == .paramUpdate {
                droppedEventCount += 1
                pendingParams = event
                return false
            }
            return overflow(event)
        }
        return true
    }

    /// Wartenden Parameterstand einreihen; `true`, wenn keiner (mehr) wartet.
    @discardableResult
    func flushPendingParams() -> Bool {
        guard let p = pendingParams else { return true }
        guard store(p) else { return false }
        pendingParams = nil
        return true
    }

    /// Producer: passt ein weiteres Ereignis sicher hinein (samt wartendem
    /// Parameterstand)? Der Consumer gibt nur Platz frei — ein `true` bleibt
    /// bis zum nächsten eigenen Einreihen gültig.
    var canAcceptOneMore: Bool {
        let w = he_atomic_load_relaxed(writeCell)
        let r = he_atomic_load_acquire(readCell)
        return w - r + (pendingParams == nil ? 0 : 1) < Int64(Self.capacity)
    }

    /// Slot schreiben, falls Platz; sonst `false` (ohne Zählung).
    private func store(_ event: NoteEvent) -> Bool {
        let w = he_atomic_load_relaxed(writeCell)   // eigener Zähler
        let r = he_atomic_load_acquire(readCell)
        guard w - r < Int64(Self.capacity) else { return false }
        slots[Int(w % Int64(Self.capacity))] = event
        he_atomic_store_release(writeCell, w + 1)
        return true
    }

    /// Ereignis ohne Platz: zählen; Off oder Ersatz-On wird zum Schnitt.
    private func overflow(_ event: NoteEvent) -> Bool {
        droppedEventCount += 1
        // Off oder Ersatz-On ohne Platz: Schnitt. Ein verlorenes Ersatz-On
        // ließe sonst einen wartenden Vorgänger der Kette offen, dessen
        // Off das Notenbuch nie mehr sendet (Codex 48c01db).
        if event.kind == .noteOff || (event.kind == .noteOn && event.replaces != 0) {
            overflowCutCount += 1
            print("⚠️ NoteEventQueue: Puffer voll — noteOff \(event.note) als Kanal-Schnitt zugestellt (Schnitte: \(overflowCutCount))")
            requestCut()
        }
        return false
    }

    /// Notaus an der aktuellen Schreibposition. Geht nie verloren.
    func requestCut() {
        let w = he_atomic_load_relaxed(writeCell)
        he_atomic_store_release(cutCell, (w << Self.cutTagBits) | (cutTag & Self.cutTagMask))
        // Version nach der Position: wer die neue Version sieht, sieht eine
        // Position ≥ dieser (eigener Zähler, nur Producer schreibt).
        he_atomic_store_release(cutSeqCell, he_atomic_load_relaxed(cutSeqCell) + 1)
        // Ein Schnitt an Position 0 (noch nie etwas eingereiht) hätte nichts zu
        // beenden; der Consumer erkennt neue Schnitte an `cutSeq > handledCut`.
    }

    // MARK: – Consumer-API (Audio-Render-Thread: kein Lock, keine Allokation)
    //
    // Pro Render-Block genau ein Ausschnitt (`drainBatch`): Schreibstand und
    // Schnittmarke werden EINMAL am Anfang gelesen — in dieser Reihenfolge.
    // Wer einen Schreibstand sieht, der ein nach dem Schnitt eingereihtes On
    // enthält, sieht per Acquire auch den davor gesetzten Schnitt (Release-
    // Reihenfolge des Producers). Umgekehrt (erst Schnitt, dann Schreibstand)
    // konnte ein späteres On vor dem Schnitt durchlaufen und sofort wieder
    // abgeschnitten werden (Codex-Review R8-0). Ein Schnitt jenseits des
    // gelesenen Schreibstands ist ebenfalls sicher: der Acquire auf `cutSeq`
    // veröffentlicht die Slots bis dorthin.
    //
    // Arbeit je Block ist begrenzt: höchstens `capacity` Slots plus ein
    // Schnitt; was danach eingereiht wird, gehört zum nächsten Block.

    private var batchEnd: Int64 = 0
    private var batchCut: Int64 = 0
    private var batchCutSeq: Int64 = 0
    private var batchCutTag: Int64 = 0
    private var handledCutSeq: Int64 = 0

    /// Consumer: Position des gerade ausgegebenen Schnitts (gültig während
    /// der `.cut`-Schritt verarbeitet wird).
    var currentCutPosition: Int64 { batchCut }
    /// Consumer: Marke des gerade ausgegebenen Schnitts (mit der Position
    /// beim Übernehmen des Ausschnitts gelesen).
    var currentCutTag: Int64 { batchCutTag }

    /// Producer: aktuelle Schreibposition (= Position eines jetzt
    /// angeforderten Schnitts).
    var writePosition: Int64 { he_atomic_load_relaxed(writeCell) }

    #if DEBUG
    /// Nur Tests: läuft zwischen dem Laden von Schreibstand und Schnittmarke,
    /// um die Überholung deterministisch zu erzwingen.
    nonisolated(unsafe) static var testHookBetweenLoads: (() -> Void)?
    /// Nur Tests: nach dem Übernehmen des Ausschnitts, vor dem ersten Schritt.
    nonisolated(unsafe) static var testHookAfterBeginBatch: (() -> Void)?
    #endif

    /// Übernimmt den Ausschnitt für diesen Block.
    func beginBatch() {
        let w = he_atomic_load_acquire(writeCell)
        #if DEBUG
        Self.testHookBetweenLoads?()
        #endif
        let seq = he_atomic_load_acquire(cutSeqCell)   // Version vor Position
        let word = he_atomic_load_acquire(cutCell)
        let cut = word >> Self.cutTagBits
        batchEnd = max(w, cut)
        batchCut = cut
        batchCutTag = word & Self.cutTagMask
        #if DEBUG
        Self.testHookAfterBeginBatch?()
        #endif
        batchCutSeq = seq
    }

    /// Nächster Schritt im aktuellen Ausschnitt oder `nil`.
    func nextInBatch() -> Step? {
        while true {
            let r = he_atomic_load_relaxed(readCell)   // eigener Zähler
            // Neuer Schnitt: größere Position ODER neue Version (gleiche
            // Position erneut angefordert, z. B. Panic-Ersatz hinter einem
            // schon verarbeiteten weichen Schnitt).
            if batchCut > handledCut || batchCutSeq > handledCutSeq {
                if r < batchCut {
                    let event = slots[Int(r % Int64(Self.capacity))]
                    he_atomic_store_release(readCell, r + 1)
                    // Vor dem Schnitt: nur Parameter gelten weiter.
                    if event.kind == .paramUpdate { return .event(event) }
                    continue
                }
                handledCut = batchCut
                handledCutSeq = batchCutSeq
                return .cut
            }
            guard r < batchEnd else { return nil }
            let event = slots[Int(r % Int64(Self.capacity))]
            he_atomic_store_release(readCell, r + 1)
            return .event(event)
        }
    }

    /// Ein Block: Ausschnitt übernehmen und vollständig abarbeiten.
    /// Nicht-escapender Closure-Parameter — keine Allokation.
    func drainBatch(_ body: (Step) -> Void) {
        beginBatch()
        while let step = nextInBatch() { body(step) }
    }

    /// Bequemer Einzelzugriff (Tests): nimmt bei leerem Ausschnitt einmal
    /// einen neuen. Im Renderpfad `drainBatch` verwenden.
    func pop() -> Step? {
        if let step = nextInBatch() { return step }
        beginBatch()
        return nextInBatch()
    }

    // MARK: – Diagnose

    /// Anzahl eingereihter, noch nicht gelesener Ereignisse (Momentaufnahme).
    var pendingCount: Int {
        Int(he_atomic_load_acquire(writeCell) - he_atomic_load_acquire(readCell))
    }
}
