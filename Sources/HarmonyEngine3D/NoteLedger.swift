import Foundation

// MARK: – NoteLedger
//
// Das eine Notenbuch vor dem `AudioOutput` (R8-0b). Jede Note trägt ihren
// Besitzer; der Ausgang kennt nur Kanal und Tonhöhe.
//
// Vertrag gegenüber den Erzeugern:
//   - Alle Noten-Ein- und -Ausschaltungen im Produkt laufen hierüber. Der
//     `AudioOutput` wird für Noten von keiner anderen Stelle gerufen.
//   - Besitzer = Quelle + Spur (`NoteOwner`). Die Spur ist beim MIDI-Eingang
//     der ursprüngliche MIDI-Kanal (CH 1/60 und CH 10/60 landen beide auf
//     App-CH0/60, gehören aber verschiedenen Besitzern); Szene und Gamepad
//     haben eine Spur.
//   - Pro Besitzer ist eine Taste gehalten oder nicht (kein Zähler). Ein
//     doppeltes On desselben Besitzers braucht ein Off.
//   - Eine Quelle beendet nie die Note eines anderen Besitzers.
//   - Ein Off eines Besitzers, der die Taste nicht hält, ändert nichts, solange
//     ein anderer sie hält; hält niemand sie, geht es raus (harmlos, z. B. das
//     verspätete Off der Szene nach Panic).
//
// Vertrag gegenüber dem Ausgang — je Taste höchstens ein offenes On:
//   - erstes On (0 → 1 Besitzer): On;
//   - weiteres On, während die Taste klingt (Neuanschlag durch denselben oder
//     einen anderen Besitzer): Off, dann On. So bleibt jedes On mit genau
//     einem Off gepaart — auch bei MIDI-Empfängern, die je On eine eigene
//     Stimme vergeben (MIDI 1.0, Anhang A-4);
//   - letzter Besitzer lässt los (1 → 0): Off.
//   - Anschlag-IDs (R8-2c): jedes On bekommt eine neue ID (≠ 0), jedes Off
//     trägt die ID des offenen Ons dieser Taste. So kann ein Off nie einen
//     jüngeren (auch geplanten) Anschlag treffen. Ein Off ohne offenes On
//     (niemand hält) geht mit ID 0 raus.
//   - Zeitlinie je Taste (R8-2c, `change(…at:)`): ein geplanter Wechsel
//     bucht Besitz und Ausgang sofort, am Ausgang aber zum Ziel `at`. Bis
//     dieses Ziel vorbei ist (Planungsuhr, `setPlanClock`), gilt es als
//     Schranke der Taste: jede weitere Operation auf dieser Taste — auch ein
//     sofortiges On/Off einer Fremdquelle — geht ebenfalls zu diesem Ziel
//     hinaus, in Buchungsreihenfolge. So ist die Reihenfolge am Ausgang je
//     Taste immer die Buchreihenfolge, und jedes On ist mit genau einem Off
//     gepaart (Neuanschlag: Off des offenen, dann neues On, am selben
//     Zeitpunkt). Preis: eine Fremdquelle auf derselben Taste wartet im
//     Vorlauf höchstens bis zum Ziel (einige 10 ms).
//     Eine Schranke einer anderen Epoche oder ohne Uhr-Auskunft verfällt
//     (andere Epoche) bzw. bleibt bestehen (keine Uhr — Ausgänge ordnen nach
//     Termin; ein überfälliger Termin wirkt sofort).
//   - Die Ausführenden sichern zusätzlich „höchstens ein offenes On je
//     Taste“: ein On auf eine Taste, deren Anschlag noch klingt (z. B. Off
//     wegen Mindestdauer verschoben), schließt diesen vorher.
//   - `panic()` übergibt dem Ausgang alle gehaltenen Tasten in einem Aufruf
//     (`AudioOutput.panic(heldNotes:)`); der Ausgang entscheidet, wie er sie
//     beendet (interner Synth: ein All-Off je Kanal; MIDI: gezielte Offs plus
//     CC 123).
//
// Schnitt: Jede Operation — auch ein ganzer Akkord (`noteOn(…notes:)`) und
// `panic()` — läuft unter einem Lock, und der Ausgang wird UNTER diesem Lock
// gerufen. Die Buchreihenfolge ist damit die Reihenfolge am Ausgang
// (`AudioEngine` reiht in `commandQueue` ein, `MIDIManager` sendet synchron).
// Ein gleichzeitiges Note-On liegt entweder vor einem Panic (beendet) oder
// danach (gebucht). Der Schnitt gilt je Aufruf: ein MIDI-Paket wird je
// Nachricht gebucht, ein Akkord der Szene als Ganzes.
//
// Grenzen (bewusst, nicht von R8-0b gelöst):
//   - Die Szene ist ein Besitzer. Zwei Bass-Portale gleicher Tonhöhe
//     unterscheidet erst die Szene selbst (`InteractionRuntime`).
//   - Das virtuelle MIDI-Ziel kennt keinen Absender: mehrere Programme auf
//     demselben Kanal teilen sich einen Besitzer.
//   - Interner Synth (seit R8-0c): Panic und All-Off sind zustellbar
//     (Schnittmarke im Ring); ein Off ohne Platz im Ring endet als Schnitt
//     des ganzen Kanals. Ein Note-On ohne Platz entfällt (das Buch führt es
//     trotzdem; sein späteres Off ist harmlos).
//
// Threads: Szene (SceneKit-Render-Thread, unter dem Frame-Lock), Gamepad und UI
// (Main), MIDI-Eingang (CoreMIDI-Thread). Lock-Reihenfolge:
// Frame-Lock → `MIDIInputRouter.lock` → `NoteLedger.lock` → Ausgang. Der
// Ausgang ruft nie zurück und wartet auf keinen dieser Wege. Kein
// Audio-Render-Thread ruft hier (Lock und Dictionary sind dort verboten).

enum NoteSource: UInt8, CaseIterable {
    case scene                  = 0   // CH0–CH2: Akkorde, Bass, Melodie
    case gamepad                = 1   // CH3: Akkordtöne am linken Stick
    case midiVirtualDestination = 2   // MIDI-Eingang „HarmonyEngine3D Input“
    case midiExternalSource     = 3   // MIDI-Eingang gewählte Fremdquelle
}

/// Besitzer einer gehaltenen Taste: Quelle plus Spur (0…15).
struct NoteOwner: Hashable {
    let source: NoteSource
    let lane:   UInt8

    init(_ source: NoteSource, lane: UInt8 = 0) {
        self.source = source
        self.lane   = lane & 0x0F
    }

    fileprivate var bit: UInt64 { 1 << (UInt64(source.rawValue) * 16 + UInt64(lane)) }

    fileprivate static func sourceMask(_ source: NoteSource) -> UInt64 {
        0xFFFF << (UInt64(source.rawValue) * 16)
    }
}

struct NoteKey: Hashable, Comparable {
    let channel: Int
    let note:    UInt8

    static func < (a: NoteKey, b: NoteKey) -> Bool {
        (a.channel, a.note) < (b.channel, b.note)
    }
}

final class NoteLedger: @unchecked Sendable {
    // @unchecked Sendable: `holders` und `isShutDown` nur unter `lock`;
    // `output` ist unveränderlich, seine Aufrufe laufen ebenfalls unter `lock`.

    private let lock = NSLock()
    private let output: any AudioOutput
    private var holders: [NoteKey: UInt64] = [:]   // Bitmaske der Besitzer
    private var strikes: [NoteKey: UInt32] = [:]       // offenes On je Taste (Ende der Zeitlinie)
    private var barriers: [NoteKey: PlanInstant] = [:] // ausstehender Termin je Taste
    private var lastStrike: UInt32 = 0
    private var planClock: PlanClock?
    private var isShutDown = false
    private var startsBlocked = false
    /// Je Kanal gesperrt (Quellwechsel, R8-3d) — getrennt von der globalen Sperre.
    private var blockedChannels = Set<Int>()
    private var blockedStarts = 0
    private var panics = 0
    private var rejectedAfterShutdown = 0

    init(output: any AudioOutput) {
        self.output = output
    }

    /// Uhr, nach der „geplanter Anschlag hat begonnen“ entschieden wird.
    func setPlanClock(_ clock: PlanClock?) {
        lock.lock(); defer { lock.unlock() }
        planClock = clock
        barriers.removeAll()            // Schranken der alten Zeitbasis gelten nicht
    }

    // MARK: – Noten

    /// Wechsel eines Besitzers als ein Schnitt (R8-2c): erst `releasing`
    /// lösen, dann `starting` anschlagen, dann `releasingAfter` (kurzer
    /// Durchflug: On und Off am selben Ziel; die Mindestdauer sichert der
    /// Ausführende). `at = nil`: sofort. `expectedPanics`: Stand von
    /// `panicCount` bei der Planung — kam seitdem ein Panic, wird nichts
    /// gebucht (`false`).
    @discardableResult
    func change(_ owner: NoteOwner, channel: Int, releasing: [UInt8],
                starting: [(note: UInt8, velocity: UInt8)], releasingAfter: [UInt8] = [],
                at: PlanInstant?, holdSeconds: Double = 0, expectedPanics: Int? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let expectedPanics, expectedPanics != panics { return false }
        for n in releasing { releaseLocked(NoteKey(channel: channel, note: n), mask: owner.bit, at: at) }
        // Startsperre (Projekt-Commit, R8-3c): Releases laufen, Starts nicht;
        // `false`, damit der Planer nichts als ausgeführt verbucht.
        if (startsBlocked || blockedChannels.contains(channel)) && !starting.isEmpty {
            blockedStarts += starting.count
            return false
        }
        for (n, v) in starting {
            startLocked(owner, NoteKey(channel: channel, note: n), velocity: v, at: at, hold: holdSeconds)
        }
        for n in releasingAfter { releaseLocked(NoteKey(channel: channel, note: n), mask: owner.bit, at: at) }
        return true
    }

    func noteOn(_ owner: NoteOwner, channel: Int, note: UInt8, velocity: UInt8) {
        lock.lock()
        defer { lock.unlock() }
        startLocked(owner, NoteKey(channel: channel, note: note), velocity: velocity)
    }

    /// Mehrere Töne als ein Schnitt (Akkord).
    func noteOn(_ owner: NoteOwner, channel: Int, notes: [UInt8], velocity: UInt8) {
        lock.lock()
        defer { lock.unlock() }
        for note in notes {
            startLocked(owner, NoteKey(channel: channel, note: note), velocity: velocity)
        }
    }

    func noteOff(_ owner: NoteOwner, channel: Int, note: UInt8) {
        lock.lock()
        defer { lock.unlock() }
        releaseLocked(NoteKey(channel: channel, note: note), mask: owner.bit)
    }

    /// Mehrere Töne als ein Schnitt (Akkord).
    func noteOff(_ owner: NoteOwner, channel: Int, notes: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        for note in notes {
            releaseLocked(NoteKey(channel: channel, note: note), mask: owner.bit)
        }
    }

    /// Löst alle Tasten eines Besitzers (auf allen App-Kanälen).
    @discardableResult
    func releaseAll(_ owner: NoteOwner) -> Int {
        releaseAll(mask: owner.bit)
    }

    /// Löst alle Tasten aller Spuren einer Quelle.
    @discardableResult
    func releaseAll(source: NoteSource) -> Int {
        releaseAll(mask: NoteOwner.sourceMask(source))
    }

    /// Panic und Startsperre als ein Schnitt (Projekt-Commit, R8-3c): bis
    /// `unblockStarts` werden keine Starts angenommen (Szene, Gamepad,
    /// MIDI-Eingang); Offs und Panic laufen weiter.
    func panicAndBlockStarts() {
        lock.lock()
        defer { lock.unlock() }
        panicLocked()
        startsBlocked = true
    }

    /// Quellwechsel (R8-3d): Kanal sperren und alle Besitzer dieses Kanals
    /// lösen — ein Schnitt. Offs gehen an die noch gültige Quelle; ein
    /// späteres Off einer so gelösten Taste trifft keinen neuen Besitz
    /// (der neue Besitzer hält sein eigenes Bit). Andere Kanäle laufen weiter.
    func blockChannelAndRelease(_ channel: Int) {
        lock.lock()
        defer { lock.unlock() }
        blockedChannels.insert(channel)
        for key in holders.keys.filter({ $0.channel == channel }).sorted() {
            releaseLocked(key, mask: ~0)
        }
        for key in barriers.keys where key.channel == channel { barriers.removeValue(forKey: key) }
    }

    func unblockChannel(_ channel: Int) {
        lock.lock()
        defer { lock.unlock() }
        blockedChannels.remove(channel)
    }

    func isChannelBlocked(_ channel: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return blockedChannels.contains(channel)
    }

    /// Nur Tests: Sperre ohne Panic (Release-Pfad unter Sperre prüfen).
    func blockStartsForTest() { lock.lock(); startsBlocked = true; lock.unlock() }

    func unblockStarts() {
        lock.lock()
        defer { lock.unlock() }
        startsBlocked = false
    }

    var areStartsBlocked: Bool { lock.lock(); defer { lock.unlock() }; return startsBlocked }
    /// Anzahl während der Sperre abgewiesener Starts (Diagnose, Tests).
    var blockedStartCount: Int { lock.lock(); defer { lock.unlock() }; return blockedStarts }

    /// Globaler Notaus über alle Quellen — ein Schnitt.
    func panic() {
        lock.lock()
        defer { lock.unlock() }
        panicLocked()
    }

    /// Ausdrücklicher Notaus (Menü ⌘., Knopf, △): Schnitt wie `panic()`,
    /// dazu hält der Ausgang die Kanäle kurz still. Welt- und Projektwechsel
    /// nutzen `panic()` (dort beginnt sofort die neue Welt).
    func panicHoldingSilence() {
        lock.lock()
        defer { lock.unlock() }
        panicLocked()
        output.holdSilenceAfterPanic()
    }

    /// Panic und danach dauerhaft keine neuen Noten mehr (App-Ende).
    /// Offs werden weiter angenommen (es gibt nichts mehr zu lösen).
    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        panicLocked()
        isShutDown = true
    }

    /// Quellen-Sicht für einen Erzeuger, der nur seine eigenen Noten kennt.
    func port(for source: NoteSource) -> NotePort {
        NotePort(ledger: self, owner: NoteOwner(source))
    }

    // MARK: – Auskunft (Tests, Diagnose, Anzeige)

    /// Anzahl der Tasten, die diese Quelle (irgendeine ihrer Spuren) hält.
    func count(source: NoteSource) -> Int {
        let mask = NoteOwner.sourceMask(source)
        lock.lock()
        defer { lock.unlock() }
        return holders.values.filter { $0 & mask != 0 }.count
    }

    /// Alle Tasten, die mindestens ein Besitzer hält.
    var heldKeys: Set<NoteKey> {
        lock.lock()
        defer { lock.unlock() }
        return Set(holders.keys)
    }

    /// Gehaltene Tasten eines Besitzers und `panicCount` aus einem Schnitt.
    func heldKeysAndPanicCount(_ owner: NoteOwner) -> (keys: [NoteKey], panics: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (holders.filter { $0.value & owner.bit != 0 }.map(\.key).sorted(), panics)
    }

    /// Alle Tasten, die dieser Besitzer hält.
    func heldKeys(_ owner: NoteOwner) -> [NoteKey] {
        lock.lock()
        defer { lock.unlock() }
        return holders.filter { $0.value & owner.bit != 0 }.map(\.key).sorted()
    }

    func owners(holding key: NoteKey) -> Set<NoteOwner> {
        lock.lock()
        let mask = holders[key] ?? 0
        lock.unlock()
        var result = Set<NoteOwner>()
        for source in NoteSource.allCases {
            for lane in UInt8(0)..<16 where mask & NoteOwner(source, lane: lane).bit != 0 {
                result.insert(NoteOwner(source, lane: lane))
            }
        }
        return result
    }

    var panicCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return panics
    }

    var rejectedAfterShutdownCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return rejectedAfterShutdown
    }

    // MARK: – Intern (nur unter lock)

    private func startLocked(_ owner: NoteOwner, _ key: NoteKey, velocity: UInt8,
                             at requested: PlanInstant? = nil, hold: Double = 0) {
        guard !isShutDown else {
            rejectedAfterShutdown += 1
            return
        }
        guard !startsBlocked, !blockedChannels.contains(key.channel) else {   // weder Besitzer noch Anschlag noch Schranke
            blockedStarts += 1
            return
        }
        let t = effectiveLocked(key, requested)
        let open = strikes[key]
        if let open, t == nil {
            // Neuanschlag einer klingenden Taste: das offene On erst schließen.
            emitOff(key, strike: open, at: nil)
        }
        holders[key] = (holders[key] ?? 0) | owner.bit
        let strike = nextStrikeLocked()
        strikes[key] = strike
        if let t {
            // Geplant: das ersetzte On schließt der Ausgang am Ziel; verfällt
            // dieses On (Zeitbruch), klingt das ersetzte weiter.
            output.scheduleNoteOn(channel: key.channel, note: key.note, velocity: velocity, at: t,
                                  strike: strike, holdSeconds: hold, replacing: open ?? 0)
        } else {
            output.noteOn(channel: key.channel, note: key.note, velocity: velocity, strike: strike)
        }
    }

    /// Zeitpunkt am Ausgang: nie vor der Schranke der Taste; setzt sie neu.
    /// Die Schranke fällt nicht schon, wenn die Planungszeit das Ziel
    /// erreicht — der Ausgang kann das On dann noch nicht ausgeführt haben
    /// (Rundung, Versand auf eigener Queue). Ein Termin in der Vergangenheit
    /// wirkt am Ausgang sofort, aber in Terminreihenfolge. Sie fällt erst bei
    /// anderer Epoche (dort verworfen) oder mehr als eine Sekunde danach.
    private func effectiveLocked(_ key: NoteKey, _ requested: PlanInstant?) -> PlanInstant? {
        if let b = barriers[key], let now = planClock?.now(),
           b.epoch != now.epoch || now.current - b.sample > Int64(now.sampleRate) {
            barriers.removeValue(forKey: key)
        }
        var t = requested
        if let b = barriers[key] {
            if let r = t, r.epoch == b.epoch, r.sample > b.sample { t = r } else { t = b }
        }
        if let t { barriers[key] = t }
        return t
    }

    private func emitOff(_ key: NoteKey, strike: UInt32, at t: PlanInstant?) {
        if let t {
            output.scheduleNoteOff(channel: key.channel, note: key.note, at: t, strike: strike)
        } else {
            output.noteOff(channel: key.channel, note: key.note, strike: strike)
        }
    }

    private func nextStrikeLocked() -> UInt32 {
        lastStrike &+= 1
        if lastStrike == 0 { lastStrike = 1 }
        return lastStrike
    }

    private func releaseLocked(_ key: NoteKey, mask: UInt64, at requested: PlanInstant? = nil) {
        let before = holders[key] ?? 0
        let remaining = before & ~mask
        if remaining == 0 {
            holders.removeValue(forKey: key)
            if let open = strikes.removeValue(forKey: key) {
                emitOff(key, strike: open, at: effectiveLocked(key, requested))
            } else if requested == nil && effectiveLocked(key, nil) == nil {
                // Niemand hält, nichts ausstehend: harmloses Tasten-Off (z. B.
                // verspätetes Off der Szene nach Panic). Mit Schranke nicht —
                // es träfe einen geplanten Anschlag.
                output.noteOff(channel: key.channel, note: key.note, strike: 0)
            }
        } else {
            holders[key] = remaining
        }
    }

    private func releaseAll(mask: UInt64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let keys = holders.filter { $0.value & mask != 0 }.map(\.key).sorted()
        for key in keys { releaseLocked(key, mask: mask) }
        return keys.count
    }

    private func panicLocked() {
        let keys = holders.keys.sorted()
        holders.removeAll(keepingCapacity: true)
        strikes.removeAll(keepingCapacity: true)
        barriers.removeAll(keepingCapacity: true)
        output.panic(heldNotes: keys)
        panics += 1
    }
}

// MARK: – NotePort

/// Sicht eines Erzeugers auf das Notenbuch: schreibt immer als derselbe
/// Besitzer. Bewusst kein `AudioOutput` — ein Port kann weder Panic noch
/// Klangparameter auslösen; Panic geht nur über `NoteLedger.panic()`.
struct NotePort {
    let ledger: NoteLedger
    let owner:  NoteOwner

    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {
        ledger.noteOn(owner, channel: channel, note: note, velocity: velocity)
    }

    func noteOn(channel: Int, notes: [UInt8], velocity: UInt8) {
        ledger.noteOn(owner, channel: channel, notes: notes, velocity: velocity)
    }

    func noteOff(channel: Int, note: UInt8) {
        ledger.noteOff(owner, channel: channel, note: note)
    }

    func noteOff(channel: Int, notes: [UInt8]) {
        ledger.noteOff(owner, channel: channel, notes: notes)
    }
}
