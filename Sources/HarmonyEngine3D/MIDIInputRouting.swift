import Foundation

// MARK: – MIDI-Eingang: reine Routing-Schicht (Runde 073 / W-04)
//
// Diese Datei ist bewusst CoreMIDI-frei. Dekodierung, Kanal-Politik und die
// Abbildung auf das Notenbuch liegen hier und sind ohne Gerätezugriff
// testbar. Die CoreMIDI-Anbindung (virtuelles Ziel, Eingangsport,
// Quellenliste, Gerätewechsel) liegt getrennt in `MIDIInputManager.swift`.
//
// ── Thread-Vertrag ────────────────────────────────────────────────────────────
//
// MIDI-Callbacks kommen von einem CoreMIDI-eigenen Thread. Der Router bucht
// ausschließlich im gemeinsamen `NoteLedger` (R8-0b), mit dem Eingangsweg als
// Quelle; das Notenbuch ruft den `AudioOutput` unter seinem Lock. Bei
// `AudioEngine` reiht dieser Aufruf nur in `commandQueue` ein — erst deren
// Worker schreibt in die `NoteEventQueue` (SPSC-Vertrag unverändert). Der
// CoreMIDI-Thread ist damit kein Producer der Queue.
//
// Eigener Zustand dieser Schicht: Sperre des Quellwegs (Router-Lock) und das
// CC-Register (eigenes Lock). Beide werden vom CoreMIDI-Thread und vom Main
// Thread berührt. Locks und Allokationen (Dictionary im Notenbuch und im
// CC-Register) sind hier zulässig, weil diese Schicht nicht im
// Audio-Render-Thread läuft; die Trennlinie verläuft an `AudioOutput`.

// MARK: – Endpunkt-Namen

/// Die beiden Namen, unter denen die App in der MIDI-Geraeteliste erscheint.
/// `virtualSource` ist der seit Rev. 5 unveraenderte Ausgang — der Wert wird
/// hier nur zentral benannt, nicht geaendert.
enum MIDIEndpointNames {
    static let virtualSource      = "HarmonyEngine3D Output"
    static let virtualDestination = "HarmonyEngine3D Input"
}

// MARK: – Quellenbeschreibung

/// Eine auswaehlbare externe MIDI-Quelle. `uniqueID` ist die stabile
/// CoreMIDI-Kennung (`kMIDIPropertyUniqueID`) und ueberlebt Umbenennungen und
/// Neustarts; `displayName` dient nur der Anzeige.
struct MIDIInputSourceDescriptor: Identifiable, Equatable, Hashable {
    let uniqueID:    Int32
    let displayName: String

    var id: Int32 { uniqueID }
}

// MARK: – Persistierte Auswahl

/// Persistierte Eingangs-Einstellung (`AppSettings.midiInput`).
///
/// `selectedSourceUniqueID == nil` heisst ausdruecklich NICHT "kein Eingang":
/// das virtuelle Ziel "HarmonyEngine3D Input" existiert unabhaengig davon und
/// bleibt fuer DAWs erreichbar. Die Auswahl betrifft nur die zusaetzliche
/// Verbindung zu einer externen Hardware-/Software-Quelle.
struct MIDIInputConfig: Equatable {
    /// Schaltet den gesamten Eingang ab (virtuelles Ziel bleibt bestehen,
    /// eingehende Ereignisse werden aber nicht mehr weitergereicht).
    var isEnabled: Bool = true

    /// Gewaehlte externe Quelle. `nil` = keine, nur das virtuelle Ziel.
    var selectedSourceUniqueID: Int32? = nil

    /// Zuletzt gesehener Anzeigename der gewaehlten Quelle. Wird nur gebraucht,
    /// um ein fehlendes Geraet nachvollziehbar benennen zu koennen
    /// ("Launchkey 49 – nicht verbunden") statt nur eine nackte Zahl zu zeigen.
    var selectedSourceName: String = ""

    /// Zuordnung CC-Nummer -> Performance-Makro (Runde 074 / W-05).
    ///
    /// Bewusst hier und nicht in `AppSettings.AudioConfig`: die Zuordnung
    /// beschreibt den EINGANG, nicht den Klang. Sie teilt damit auch die
    /// Abo-Kette des Eingangs (`AppSettings.$midiInput`) und braucht keine
    /// zweite Subscription. Siehe MIDIMacroMapping.swift.
    var macroCCMapping: MIDIMacroCCMapping = .defaults
}

// MARK: – Verbindungszustand

/// Auswertung der persistierten Auswahl gegen die real vorhandenen Quellen.
/// Ein fehlendes Geraet ist ein eigener, benannter Zustand — kein Fehler, kein
/// stiller Totalausfall.
enum MIDIInputConnectionState: Equatable {
    /// Eingang per Einstellung abgeschaltet.
    case disabled
    /// Kein externes Geraet gewaehlt; nur das virtuelle Ziel ist aktiv.
    case virtualOnly
    /// Gewaehltes Geraet ist vorhanden und verbunden.
    case connected(MIDIInputSourceDescriptor)
    /// Gewaehltes Geraet ist aktuell nicht vorhanden (abgezogen, DAW zu).
    /// Die Auswahl bleibt gespeichert und greift wieder, sobald es zurueckkommt.
    case unavailable(uniqueID: Int32, name: String)
}

/// Aussortieren nicht anbietbarer Quellen. Ohne CoreMIDI, damit die Regel
/// testbar bleibt.
enum MIDIInputSourceFilter {

    /// Entfernt den eigenen virtuellen Ausgang aus der Auswahlliste.
    ///
    /// Grund: der Eingang reicht empfangene Ereignisse an den aktiven
    /// `AudioOutput` weiter. Bei `outputMode == .midi` ist das der virtuelle
    /// Ausgang — waere er zugleich als Eingangsquelle waehlbar, entstuende eine
    /// echte MIDI-Endlosschleife (jedes Ereignis erzeugt sich selbst neu).
    /// Eine von aussen gepatchte Schleife (DAW verbindet unseren Ausgang mit
    /// unserem Eingang) kann die App nicht verhindern; die selbst gebaute
    /// verhindert sie hier.
    ///
    /// Zusaetzlich fliegen Endpunkte mit `uniqueID == 0` raus
    /// (`kMIDIInvalidUniqueID`) — sie waeren nicht wiederfindbar.
    static func selectable(from sources: [MIDIInputSourceDescriptor]) -> [MIDIInputSourceDescriptor] {
        sources.filter { $0.uniqueID != 0 && $0.displayName != MIDIEndpointNames.virtualSource }
    }
}

/// Reine Aufloesung Auswahl x vorhandene Geraete. Ohne CoreMIDI, damit die
/// Robustheit gegen fehlende Geraete testbar ist.
enum MIDIInputSourceResolver {

    static func resolve(config: MIDIInputConfig,
                        available: [MIDIInputSourceDescriptor]) -> MIDIInputConnectionState {
        guard config.isEnabled else { return .disabled }
        guard let uniqueID = config.selectedSourceUniqueID, uniqueID != 0 else { return .virtualOnly }
        if let match = available.first(where: { $0.uniqueID == uniqueID }) {
            return .connected(match)
        }
        return .unavailable(uniqueID: uniqueID, name: config.selectedSourceName)
    }
}

// MARK: – Kanal-Politik (VORLAEUFIG, Stephan-Entscheidung offen)

/// Abbildung des eingehenden MIDI-Kanals auf die vier App-Kanaele.
///
/// **Vorlaeufig gewaehlt, nicht entschieden.** Der Eingang hoert auf ALLEN 16
/// MIDI-Kanaelen — ein stiller Kanalfilter waere der undankbarste Fehlermodus
/// ("Tasten gedrueckt, nichts passiert"). Die Abbildung spiegelt die bereits
/// festgeschriebene Ausgangsbelegung:
///
///   MIDI-Kanal 1-4  →  App-Kanal CH0-CH3 (Akkorde / Bass / Melodie / Chord-Tones)
///   MIDI-Kanal 5-16 →  CH0
///
/// Ein einfaches Keyboard sendet ab Werk auf Kanal 1 und landet damit auf CH0,
/// dem polyphonen Akkordkanal — das ist der erwartete Normalfall. Alternative
/// fuer Stephan, falls das Uebersprechen mit den vom Spiel selbst gespielten
/// Noten stoert: ein fester, eigener Eingangskanal.
enum MIDIInputChannelPolicy {

    /// App-Kanal fuer MIDI-Kanaele ausserhalb 1-4.
    static let fallbackChannel = 0

    /// - Parameter inputChannel: roher MIDI-Kanal, 0-basiert (0 = MIDI-Kanal 1).
    static func appChannel(forInputChannel inputChannel: Int) -> Int {
        (0...3).contains(inputChannel) ? inputChannel : fallbackChannel
    }
}

// MARK: – Eingangsweg

/// Die beiden Wege, auf denen Ereignisse hereinkommen. Sie werden getrennt
/// gefuehrt, weil sie unterschiedliche Lebensdauern haben: das virtuelle Ziel
/// existiert, solange die App laeuft; die externe Quelle kann jederzeit
/// verschwinden. Ein gemeinsames Notenbuch wuerde beim Abziehen eines Keyboards
/// auch die Noten beenden, die eine DAW gerade haelt.
enum MIDIInputPath: Hashable {
    case virtualDestination
    case externalSource
}

// MARK: – Dekodierte Eingangsnachricht

/// Bereits interpretierte Eingangsnachricht. `channel` ist durchgehend der rohe
/// MIDI-Kanal (0-15); die Abbildung auf App-Kanaele passiert erst im Router,
/// damit die CC-Seite den Originalkanal behaelt (W-05 braucht ihn).
enum MIDIInputMessage: Equatable {
    case noteOn(channel: Int, note: UInt8, velocity: UInt8)
    case noteOff(channel: Int, note: UInt8)
    case controlChange(channel: Int, controller: UInt8, value: UInt8)
    /// Channel-Mode-Nachricht mit Notenwirkung (CC 120, 123-127).
    case allNotesOff(channel: Int)
}

// MARK: – Dekoder

/// Uebersetzt einen empfangenen MIDI-Datensatz in eine `MIDIInputMessage`.
///
/// Der Eingang haengt an `MIDIInputPortCreateWithProtocol`/
/// `MIDIDestinationCreateWithProtocol` mit `MIDIProtocolID._1_0`. CoreMIDI
/// liefert dort Universal MIDI Packets (UMP) und uebernimmt die Uebersetzung
/// aus dem klassischen Bytestrom — inklusive Aufloesung des Running Status.
/// Jedes UMP-Wort traegt deshalb immer ein vollstaendiges Statusbyte; ein
/// eigener Running-Status-Automat waere toter Code und ist bewusst nicht da.
///
/// Bewusst nicht die aeltere `...WithBlock`-Variante: die ist seit macOS 11
/// als deprecated markiert (`API_DEPRECATED_WITH_REPLACEMENT`) und haette eine
/// neue Warnkategorie in den Build gebracht.
enum MIDIInputDecoder {

    /// UMP-Message-Type 0x2: MIDI 1.0 Channel Voice, genau ein 32-Bit-Wort.
    private static let channelVoiceMessageType: UInt32 = 0x2

    /// UMP-Typ 0x1 (System): Echtzeit-Status 0xF8 Clock, 0xFA Start, 0xFB
    /// Continue, 0xFC Stopp (R8-2); sonst nil.
    static func systemRealtime(fromWord word: UInt32) -> UInt8? {
        guard word >> 28 == 0x1 else { return nil }
        let status = UInt8((word >> 16) & 0xFF)
        return [0xF8, 0xFA, 0xFB, 0xFC].contains(status) ? status : nil
    }

    /// Dekodiert ein einzelnes UMP-Wort.
    ///
    /// Wortaufbau (Message Type 2):
    ///   Bits 31-28 Message Type | 27-24 Group | 23-16 Status | 15-8 Data 1 | 7-0 Data 2
    ///
    /// Die Group wird bewusst ignoriert: eine klassische MIDI-Verbindung
    /// erzeugt genau eine Group, und eine Group-Politik waere eine
    /// musikalische Entscheidung, die W-04 nicht trifft.
    static func message(fromWord word: UInt32) -> MIDIInputMessage? {
        guard (word >> 28) == channelVoiceMessageType else { return nil }
        let status = UInt8((word >> 16) & 0xFF)
        let data1  = UInt8((word >> 8)  & 0xFF)
        let data2  = UInt8(word         & 0xFF)
        return message(status: status, data1: data1, data2: data2)
    }

    /// Interpretation eines klassischen Status-/Datenbyte-Tripels. Getrennt
    /// vom Wort-Zerlegen, damit die musikalisch relevanten Regeln
    /// (Velocity-0-Konvention, Channel-Mode-Nachrichten) ohne UMP-Bitschieben
    /// testbar sind.
    static func message(status: UInt8, data1: UInt8, data2: UInt8) -> MIDIInputMessage? {
        let channel = Int(status & 0x0F)
        let note    = data1 & 0x7F
        let value   = data2 & 0x7F

        switch status & 0xF0 {
        case 0x80:
            return .noteOff(channel: channel, note: note)

        case 0x90:
            // MIDI-Konvention: Note-On mit Velocity 0 ist ein Note-Off.
            return value == 0
                ? .noteOff(channel: channel, note: note)
                : .noteOn(channel: channel, note: note, velocity: value)

        case 0xB0:
            switch note {
            case 120, 123, 124, 125, 126, 127:
                // All Sound Off, All Notes Off, Omni/Mono/Poly — alle mit
                // Notenwirkung laut MIDI-Spezifikation.
                return .allNotesOff(channel: channel)
            case 121, 122:
                // Reset All Controllers / Local Control: keine Notenwirkung,
                // kein Parameterziel fuer W-05.
                return nil
            default:
                return .controlChange(channel: channel, controller: note, value: value)
            }

        default:
            // Polyphoner Aftertouch, Program Change, Channel Pressure, Pitch
            // Bend: bewusst nicht Teil von W-04.
            return nil
        }
    }
}

// MARK: – Control Changes fuer W-05

/// Ein empfangener Control Change. `channel` ist der rohe MIDI-Kanal (0-15) —
/// nicht die App-Kanal-Abbildung: welche Rolle der Kanal beim Parameter-Mapping
/// spielt, entscheidet W-05.
struct MIDIInputControlChange: Equatable {
    let channel:    Int
    let controller: UInt8
    let value:      UInt8
}

/// Abholpunkt fuer Control Changes. W-04 bildet ausdruecklich nichts ab: hier
/// steht nur der jeweils letzte Wert je (Kanal, Controller) plus ein
/// Beobachter-Haken. W-05 haengt sich an `onControlChange` oder liest
/// `latestValue(...)`.
///
/// Thread-sicher per Lock, weil geschrieben wird vom CoreMIDI-Thread und
/// gelesen (spaeter) vom Main Thread.
final class MIDIControlChangeRegistry {

    private let lock = NSLock()
    private var values: [Int: UInt8] = [:]
    private var observer: ((MIDIInputControlChange) -> Void)?

    /// Wird synchron auf dem CoreMIDI-Thread aufgerufen. Wer hier UI anfasst,
    /// muss selbst auf den Main Thread wechseln.
    func setObserver(_ observer: ((MIDIInputControlChange) -> Void)?) {
        lock.lock()
        self.observer = observer
        lock.unlock()
    }

    func record(_ change: MIDIInputControlChange) {
        lock.lock()
        values[Self.key(channel: change.channel, controller: change.controller)] = change.value
        let observer = self.observer
        lock.unlock()
        observer?(change)
    }

    func latestValue(channel: Int, controller: UInt8) -> UInt8? {
        lock.lock()
        defer { lock.unlock() }
        return values[Self.key(channel: channel, controller: controller)]
    }

    /// Alle bisher gesehenen Controller, aufsteigend nach Kanal und Nummer —
    /// stabile Reihenfolge fuer Anzeige und Tests.
    func snapshot() -> [MIDIInputControlChange] {
        lock.lock()
        let copy = values
        lock.unlock()
        return copy
            .map { MIDIInputControlChange(channel: $0.key >> 8,
                                          controller: UInt8($0.key & 0xFF),
                                          value: $0.value) }
            .sorted { ($0.channel, $0.controller) < ($1.channel, $1.controller) }
    }

    func removeAll() {
        lock.lock()
        values.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    private static func key(channel: Int, controller: UInt8) -> Int {
        (channel << 8) | Int(controller)
    }
}

// MARK: – Router

/// Übersetzt dekodierte Eingangsnachrichten in Buchungen im gemeinsamen
/// Notenbuch (`NoteLedger`, R8-0b). Besitzer ist der Eingangsweg plus der
/// ursprüngliche MIDI-Kanal (Spur): CH 1/60 und CH 10/60 landen beide auf
/// App-CH0/60, ein Off oder All-Notes-Off auf CH 10 lässt CH 1/60 stehen. Das
/// Notenbuch ist die einzige Buchführung; der Router hält nur, welcher Weg
/// gerade gilt.
///
/// Gültigkeit der Wege — jeder Weg hat genau eine gültige Marke (0 = zu):
///   - Virtuelles Ziel: neue Marke bei jedem Öffnen (Eingang eingeschaltet).
///     Der Manager übernimmt sie beim Eintritt in den Callback
///     (`currentToken(for:)`); ein Callback, der vor Schließen und
///     Wiederöffnen begann, trägt die alte Marke.
///   - Fremdquelle: Marke je Verbindung, als RefCon durch CoreMIDI gereicht;
///     ein verspäteter Callback einer abgelösten Verbindung trägt die alte.
/// Nachrichten mit ungültiger Marke werden verworfen — Noten, Offs und
/// Control Changes gleichermaßen. Schließen löst alle Noten des Wegs; ein
/// verspätetes Off träfe sonst die Note eines Nachfolgers, ein verspäteter CC
/// bewegte ein Makro.
///
/// Der Router kennt weder CoreMIDI noch AVFoundation und ist mit einem
/// Test-Output hinter einem `NoteLedger` vollständig prüfbar.
final class MIDIInputRouter {

    /// Verbindungsmarke der Fremdquelle (≠ 0; 0 bedeutet „keine“).
    typealias ConnectionToken = UInt32

    private let ledger: NoteLedger

    // ── Ein Lock um Gültigkeitsprüfung UND Buchung ───────────────────────────
    //
    // Schließen eines Wegs (Lösen seiner Noten) und das Buchen einer
    // eintreffenden Nachricht schließen sich aus: sonst könnte ein Note-On
    // nach der Prüfung, aber nach dem Lösen buchen und für immer klingen.
    //
    // Lock-Reihenfolge: dieses Lock → `NoteLedger.lock` → Ausgang, und für
    // Control Changes dieses Lock → Registry-Lock (der Beobachter läuft nach
    // dem Registry-Lock, noch unter diesem; der Makro-Coalescer nimmt nur sein
    // eigenes Lock und ruft nie zurück). Kein Weg führt zurück in den Router.
    // CoreMIDI-Trennen geschieht außerhalb aller Locks (`MIDIInputManager`).
    private let lock = NSLock()

    private var virtualToken:  ConnectionToken = 1   // beim Start offen
    private var externalToken: ConnectionToken = 0
    private var lastVirtualToken: ConnectionToken = 1

    let controlChanges = MIDIControlChangeRegistry()

    /// Zählt Nachrichten, die an einem geschlossenen Weg oder mit abgelöster
    /// Marke verworfen wurden.
    private var droppedMessages: Int = 0

    init(ledger: NoteLedger) {
        self.ledger = ledger
    }

    // MARK: – Zustand

    /// Anzahl aktuell gehaltener externer Tasten, über beide Wege.
    var activeExternalNoteCount: Int {
        ledger.count(source: .midiVirtualDestination) + ledger.count(source: .midiExternalSource)
    }

    func activeExternalNoteCount(on path: MIDIInputPath) -> Int {
        ledger.count(source: path.noteSource)
    }

    var droppedMessageCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedMessages
    }

    var currentExternalToken: ConnectionToken {
        lock.lock()
        defer { lock.unlock() }
        return externalToken
    }

    var isVirtualDestinationAccepting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return virtualToken != 0
    }

    /// Gültige Marke eines Wegs (0 = geschlossen). Der Manager liest sie für
    /// das virtuelle Ziel beim Eintritt in den Callback.
    func currentToken(for path: MIDIInputPath) -> ConnectionToken {
        lock.lock()
        defer { lock.unlock() }
        switch path {
        case .virtualDestination: return virtualToken
        case .externalSource:     return externalToken
        }
    }

    // MARK: – Empfang

    /// Verarbeitet eine Nachricht. Aufruf erfolgt real vom CoreMIDI-Thread.
    /// - Parameter token: Marke des Wegs beim Eintritt in den Callback
    ///   (Fremdquelle: RefCon; virtuelles Ziel: `currentToken(for:)`).
    func handle(_ message: MIDIInputMessage, from path: MIDIInputPath,
                token: ConnectionToken) {
        lock.lock()
        defer { lock.unlock() }

        guard isValid(path, token: token) else {
            droppedMessages += 1
            return
        }

        switch message {
        case let .noteOn(channel, note, velocity):
            ledger.noteOn(owner(path, channel),
                          channel: MIDIInputChannelPolicy.appChannel(forInputChannel: channel),
                          note: note, velocity: velocity)

        case let .noteOff(channel, note):
            ledger.noteOff(owner(path, channel),
                           channel: MIDIInputChannelPolicy.appChannel(forInputChannel: channel),
                           note: note)

        case let .allNotesOff(channel):
            // Gezielte Freigabe nur der Noten dieses Wegs auf diesem
            // ursprünglichen Kanal (CC 120/123–127). Szene, Gamepad, der andere
            // Weg und andere Kanäle bleiben unberührt (R8-0b).
            ledger.releaseAll(owner(path, channel))

        case let .controlChange(channel, controller, value):
            // Unter dem Router-Lock: ein CC eines geschlossenen oder
            // abgelösten Wegs kann nach dem Schließen nichts mehr bewegen.
            controlChanges.record(MIDIInputControlChange(channel: channel,
                                                         controller: controller,
                                                         value: value))
        }
    }

    // MARK: – Wege öffnen und schließen (Main Thread)

    /// Öffnet die Fremdquelle für genau diese Verbindungsmarke.
    func openExternalSource(token: ConnectionToken) {
        precondition(token != 0, "Marke 0 heißt „keine Verbindung“")
        lock.lock()
        externalToken = token
        lock.unlock()
    }

    /// Schließt den Weg und beendet alle seine Noten einzeln.
    ///
    /// Quellenwechsel, abgezogenes Kabel, abgeschalteter Eingang. Gezielte
    /// Offs nur für diesen Weg; Noten anderer Besitzer bleiben unberührt, auch
    /// auf derselben Taste. Schließen und Lösen geschehen unter `lock`; ein
    /// gleichzeitig eintreffendes Note-On wartet und wird danach verworfen.
    /// Der Preis — der aufrufende Thread blockiert über N Offs — ist
    /// beschränkt und liegt nicht im Audio-Render-Thread.
    func close(_ path: MIDIInputPath) {
        lock.lock()
        defer { lock.unlock() }
        switch path {
        case .virtualDestination: virtualToken = 0
        case .externalSource:     externalToken = 0
        }
        ledger.releaseAll(source: path.noteSource)
    }

    /// Öffnet das virtuelle Ziel (Eingang eingeschaltet). Ist es schon offen,
    /// bleibt die Marke; sonst gibt es eine neue.
    func openVirtualDestination() {
        lock.lock()
        defer { lock.unlock() }
        guard virtualToken == 0 else { return }
        lastVirtualToken = lastVirtualToken &+ 1
        if lastVirtualToken == 0 { lastVirtualToken = 1 }
        virtualToken = lastVirtualToken
    }

    // MARK: – Intern (immer mit gehaltenem Lock)

    /// Echtzeit-Bytes (R8-2) zustellen, solange die Marke dieses Wegs gilt —
    /// Prüfung und Zustellung im selben Schnitt wie bei Noten, damit nach
    /// `close` nichts mehr ankommt. `deliver` darf den Router nicht rufen.
    func deliverRealtime(_ path: MIDIInputPath, token: ConnectionToken, _ deliver: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard isValid(path, token: token) else { droppedMessages += 1; return }
        deliver()
    }

    private func isValid(_ path: MIDIInputPath, token: ConnectionToken) -> Bool {
        switch path {
        case .virtualDestination: return virtualToken != 0 && token == virtualToken
        case .externalSource:     return externalToken != 0 && token == externalToken
        }
    }

    private func owner(_ path: MIDIInputPath, _ inputChannel: Int) -> NoteOwner {
        NoteOwner(path.noteSource, lane: UInt8(inputChannel & 0x0F))
    }
}

extension MIDIInputPath {
    /// Quelle im Notenbuch: jeder Eingangsweg hat eigene Lebensdauer (ein
    /// abgezogenes Keyboard darf die Noten einer DAW am virtuellen Ziel nicht
    /// beenden).
    var noteSource: NoteSource {
        switch self {
        case .virtualDestination: return .midiVirtualDestination
        case .externalSource:     return .midiExternalSource
        }
    }
}
