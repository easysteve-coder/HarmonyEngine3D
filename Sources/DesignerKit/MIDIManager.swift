import Foundation
import HarmonyMIDI

// MARK: – Virtueller MIDI-Ausgang für Harmony 2D
//
//  chordChannel      Akkorde        – Nähe zum Knoten
//  chordToneChannel  Chord-Tones    – linker Stick (konfigurierbar)
//  weitere CH        Button-Mappings (frei konfigurierbar)
//
// Transport und Kodierung: gemeinsames Modul HarmonyMIDI (R8-1d). Notenbesitz:
// `DesignerNoteBook` (Main-Actor). Jede Note hat einen Löseweg:
//   Akkord      → nächster Akkord / stopCurrentChord (auf dem Kanal des Ons)
//   Akkordton   → Zeitgeber, an die Anschlag-ID gebunden
//   Button-Note → Loslassen desselben Buttons (nicht das aktuelle Mapping),
//                 Abzug des Controllers
//   alle        → panic (Notaus), shutdown (Beenden)

@MainActor
final class MIDIManager {

    /// Produktiv die virtuelle Quelle; Tests ersetzen die Instanz (Main-Actor),
    /// um die echten Aufrufwege des ViewModels mit einer Byte-Senke zu prüfen.
    static var shared = MIDIManager(sink: VirtualMIDISource(clientName: "Harmony2D",
                                                           sourceName: "Harmony 2D Output"))

    /// Dauer eines Akkordtons (der linke Stick liefert nur Anschläge).
    static let chordToneDuration: TimeInterval = 0.32

    typealias Scheduler = (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Void

    private let sink: MIDIByteSink
    let notes: DesignerNoteBook
    private let schedule: Scheduler

    var chordChannel:     Int = 0   // 0-indexed (CH1 in Mainstage)
    var chordToneChannel: Int = 3   // 0-indexed (CH4 in Mainstage)

    private var chordKeys: [DesignerNoteBook.Key] = []
    private var nextStrike = 0
    /// Je Button die angeschlagene Taste und die Controller-Epoche des Press.
    private var pressedButtons: [DesignerNoteBook.ButtonID: (key: DesignerNoteBook.Key, epoch: Int)] = [:]
    private(set) var isShutDown = false

    /// Eigene Senke/Zeitgeber nur für Tests; produktiv genau eine Instanz.
    init(sink: MIDIByteSink, schedule: Scheduler? = nil) {
        self.sink = sink
        self.notes = DesignerNoteBook(sink: sink)
        self.schedule = schedule ?? { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { Task { @MainActor in work() } }
        }
    }

    // MARK: – Akkorde

    func playChord(_ midiNotes: [Int], velocity: UInt8 = 88) {
        guard !isShutDown else { return }
        stopCurrentChord()
        for n in midiNotes {
            let key = DesignerNoteBook.Key(channel: chordChannel, note: n)
            notes.noteOn(key, owner: .chord, velocity: velocity)
            if !chordKeys.contains(key) { chordKeys.append(key) }
        }
        print("🎵 CH\(chordChannel+1) Chord ON: \(midiNotes)")
    }

    func stopCurrentChord() {
        for key in chordKeys { notes.noteOff(key, owner: .chord) }
        chordKeys.removeAll()
    }

    // MARK: – Akkordton

    func playChordTone(_ note: Int, velocity: UInt8) {
        guard !isShutDown else { return }
        nextStrike += 1
        let owner = DesignerNoteBook.Owner.chordTone(strike: nextStrike)
        let key = DesignerNoteBook.Key(channel: chordToneChannel, note: note)
        notes.noteOn(key, owner: owner, velocity: velocity)
        schedule(Self.chordToneDuration) { [weak self] in
            self?.notes.noteOff(key, owner: owner)   // stumm, wenn schon gelöst
        }
    }

    // MARK: – Buttons

    /// Drücken: die Note merkt sich der Button selbst, mit der Epoche des
    /// auslösenden Controllers.
    func buttonNotePressed(_ id: DesignerNoteBook.ButtonID, channel: Int, note: Int, velocity: Int, epoch: Int) {
        guard !isShutDown else { return }
        releasePress(id)   // ein zweites Press ohne Release löst den ersten
        let key = DesignerNoteBook.Key(channel: channel, note: note)
        notes.noteOn(key, owner: .button(id), velocity: UInt8(max(1, min(127, velocity))))
        pressedButtons[id] = (key, epoch)
    }

    /// Loslassen: löst, was dieser Button beim Drücken angeschlagen hat —
    /// unabhängig vom inzwischen eingestellten Mapping. Ein Release aus einer
    /// anderen Epoche als der Press (alter Controller) bleibt stumm.
    func buttonReleased(_ id: DesignerNoteBook.ButtonID, epoch: Int) {
        guard let press = pressedButtons[id], press.epoch == epoch else { return }
        releasePress(id)
    }

    /// Controller-Epoche endet (Abzug/Wechsel): deren Button-Noten lösen —
    /// nicht die eines inzwischen neuen Controllers.
    func releaseButtons(endingEpoch epoch: Int) {
        for id in DesignerNoteBook.ButtonID.allCases where (pressedButtons[id]?.epoch ?? .max) <= epoch {
            releasePress(id)
        }
    }

    private func releasePress(_ id: DesignerNoteBook.ButtonID) {
        guard let press = pressedButtons.removeValue(forKey: id) else { return }
        notes.noteOff(press.key, owner: .button(id))
    }

    /// Bewusste Nutzerzuordnung, kein Sensor — 120–127 erlaubt, Wirkung im Notenbuch.
    func sendCC(channel: Int, cc: Int, value: Int) {
        guard !isShutDown else { return }
        notes.controlChange(channel: channel, cc: cc, value: value)
    }

    // MARK: – MIDI Clock

    private(set) lazy var clock = DesignerMIDIClock(sink: sink)

    func startClock(bpm: Double) {
        guard !isShutDown else { return }
        clock.start(bpm: bpm)
        print("🕐 MIDI Clock gestartet: \(Int(bpm)) BPM")
    }

    func stopClock() {
        clock.stop()
        print("🕐 MIDI Clock gestoppt")
    }

    // MARK: – Notaus / Beenden

    /// Notaus (△, Mapping, Editiermodus, Dokumentwechsel): alle Anschläge
    /// ungültig, Pedale lösen, gezielte Offs, CC 123 auf 16 Kanälen. Die
    /// Clock bleibt, wie eingestellt.
    func stopAll() {
        chordKeys.removeAll()
        pressedButtons.removeAll()
        notes.panic()
    }

    /// Fenster geschlossen (App läuft weiter): Clock anhalten, Notaus. Keine
    /// Sperre — ein neues Fenster spielt wieder.
    func endSession() {
        if clock.isRunning { stopClock() }
        stopAll()
    }

    /// Beenden: Eingaben sperren, Clock anhalten, dann Notaus — synchron,
    /// solange die Quelle lebt.
    func shutdown() {
        guard !isShutDown else { return }
        isShutDown = true
        if clock.isRunning { stopClock() }
        stopAll()
    }
}

// MARK: – DesignerMIDIClock
//
// Start, Tick und Stop laufen auf einer seriellen Queue. Stop erhöht die
// Generation und bricht den Timer auf derselben Queue ab — ein Tick, der
// danach noch ausgeliefert würde, sieht die alte Generation und sendet nicht:
// kein F8 nach FC und keins in der nächsten Clock-Generation.

final class DesignerMIDIClock: @unchecked Sendable {   // Zustand nur auf `queue`
    private let sink: MIDIByteSink
    private let queue = DispatchQueue(label: "harmony2d.midi.clock", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var generation = 0

    init(sink: MIDIByteSink) { self.sink = sink }

    /// Tempowechsel bei laufender Clock: FC, dann FA (wie vor R8-1d).
    func start(bpm: Double) {
        queue.sync {
            if let running = timer {
                running.cancel()
                sink.send(MIDIMessage.stop)
            }
            generation += 1
            let mine = generation
            sink.send(MIDIMessage.start)
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 60.0 / (bpm * 24.0), leeway: .microseconds(200))
            t.setEventHandler { [weak self] in self?.deliverTick(generation: mine) }
            t.resume()
            timer = t
        }
    }

    func stop() {
        queue.sync {
            generation += 1
            timer?.cancel()
            timer = nil
            sink.send(MIDIMessage.stop)
        }
    }

    var isRunning: Bool { queue.sync { timer != nil } }

    /// Aktuelle Generation (für Tests).
    var currentGeneration: Int { queue.sync { generation } }

    /// Ein Tick der Generation `generation` — sendet nur, wenn sie noch gilt.
    /// Läuft auf `queue` (Timer); Tests rufen es über `queue.sync` auf.
    func deliverTick(generation g: Int) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard generation == g else { return }
        sink.send(MIDIMessage.clockTick)
    }

    /// Test-Zugang: einen (alten) Tick kontrolliert zustellen.
    func deliverTickForTest(generation g: Int) { queue.sync { deliverTick(generation: g) } }
}

