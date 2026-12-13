import Foundation
import HarmonyMIDI

// MARK: – Virtueller MIDI-Ausgang (4 Kanäle)
//
//  CH 0  Akkorde        → Chord-Kugeln    (MIDI-Byte: 0x90)
//  CH 1  Bass           → Portal-Ringe    (MIDI-Byte: 0x91)
//  CH 2  Melodie        → Nebel-Wolken    (MIDI-Byte: 0x92)
//  CH 3  Chord-Tones    → Linker Stick    (MIDI-Byte: 0x93)
//
// Alle vier erscheinen in Mainstage als dieselbe Source "HarmonyEngine3D Output".
// Dort einfach vier Instrument-Spuren mit je einem MIDI-Input-Filter anlegen.
//
// Interface: ausschließlich AudioOutput-Protokoll (noteOn/noteOff/allNotesOff/applyFXConfig).
// MIDIManager verwaltet keinen eigenen Noten-State — das ist Aufgabe des Aufrufers
// (NoteLedger). Transport und Kodierung: gemeinsames Modul HarmonyMIDI (R8-1d).

final class MIDIManager {

    static let shared = MIDIManager(sink: VirtualMIDISource(clientName: "HarmonyEngine3D",
                                                           sourceName: "HarmonyEngine3D Output"))

    private let sink: MIDIByteSink
    /// Alle Noten laufen hierüber (sofort oder geplant, R8-2c): seine
    /// Klingend-Tabelle filtert alte Offs und löst beim Notaus gezielt.
    let scheduler: ScheduledMIDISender

    /// Eigene Senke nur für Tests; produktiv genau eine Instanz (`shared`).
    init(sink: MIDIByteSink, now: @escaping () -> UInt64 = { mach_absolute_time() }) {
        self.sink = sink
        self.scheduler = ScheduledMIDISender(sink: sink, now: now)
    }

    // MARK: – CC: Sensor-Daten (Gyro / Touchpad, Kanal konfigurierbar)

    func sendCC(channel: Int, cc: Int, value: Int) {
        // CC 120–127 sind Kanalmodus-Nachrichten (u. a. All Notes Off). Ein
        // Sensor darf sie nie senden: der Empfänger beendete Noten, die das
        // Notenbuch weiter als gehalten führt (R8-0b). Gilt auch für bereits
        // gespeicherte Zuordnungen.
        guard Self.isSendableSensorCC(cc) else { return }
        sink.send(MIDIMessage.controlChange(channel: channel, cc: cc, value: value))
    }

    /// Nur Controller 0–119; 120–127 sind Kanalmodus-Nachrichten.
    static func isSendableSensorCC(_ cc: Int) -> Bool {
        MIDIMessage.isSendableSensorCC(cc)
    }
}

// MARK: – MIDI-Clock des Transports (R8-2)

extension MIDIManager: TransportClockOut {
    /// Echtzeit-Byte zur Hostzeit über den geplanten Sender, mit eigener
    /// Transport-Kennung (Panic für Noten lässt es stehen).
    func transportClock(_ byte: UInt8, atHostTicks: UInt64) {
        scheduler.schedule([byte], at: atHostTicks, tag: ScheduledMIDISender.transportTag)
    }

    /// Stopp: wartende Clock/Start entwerten, FC als letzter Befehl.
    func transportStop() {
        scheduler.stopTransport([0xFC])
    }
}

// MARK: – AudioOutput-Konformität (Rev. 5)
//
// Mappt das noteOn/noteOff/allNotesOff-Protokoll direkt auf MIDI-Byte-Ebene.
// channel-Parameter: 0-indexed (0–3), entspricht MIDI-Kanälen CH 0–3.
//
// MIDIManager hält keinen eigenen Noten-State:
//   – noteOn/noteOff sind zustandslos (reines Byte-Senden).
//   – allNotesOff() sendet CC 123 auf allen vier Kanälen — kein eigenes Tracking nötig.
//   – applyFXConfig ist No-Op (keine eigene Effektkette).

extension MIDIManager: AudioOutput {

    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {
        scheduler.sendNow(MIDIMessage.noteOn(channel: channel, note: note, velocity: velocity))
    }

    func noteOff(channel: Int, note: UInt8) {
        scheduler.sendNow(MIDIMessage.noteOff(channel: channel, note: note))
    }

    func noteOn(channel: Int, note: UInt8, velocity: UInt8, strike: UInt32) {
        scheduler.sendNow(MIDIMessage.noteOn(channel: channel, note: note, velocity: velocity), tag: strike)
    }

    func noteOff(channel: Int, note: UInt8, strike: UInt32) {
        scheduler.sendNow(MIDIMessage.noteOff(channel: channel, note: note), tag: strike)
    }

    /// Geplant: (Off des ersetzten Anschlags,) On zur Hostzeit des Ziels;
    /// Haltedauer ab tatsächlichem Senden. Gleiches Ziel: Reihenfolge der
    /// Einreihung.
    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant,
                        strike: UInt32, holdSeconds: Double, replacing: UInt32) {
        if replacing != 0 {
            scheduler.schedule(MIDIMessage.noteOff(channel: channel, note: note), at: at.hostTicks, tag: replacing)
        }
        scheduler.schedule(MIDIMessage.noteOn(channel: channel, note: note, velocity: velocity),
                           at: at.hostTicks, tag: strike, hold: HostTime.ticks(fromSeconds: holdSeconds))
    }

    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) {
        scheduler.schedule(MIDIMessage.noteOff(channel: channel, note: note), at: at.hostTicks, tag: strike)
    }

    func allNotesOff(channel: Int) {
        sink.send(MIDIMessage.allNotesOff(channel: channel))   // CC 123
    }

    func allNotesOff() {
        // CC 123 auf allen vier Kanälen — kein eigenes Noten-Tracking erforderlich.
        for ch in 0..<4 { sink.send(MIDIMessage.allNotesOff(channel: ch)) }
    }

    /// Panic für externe Empfänger:
    ///   1. Hold (CC 64), Sostenuto (CC 66) und Hold 2 (CC 69) auf 0 — ein
    ///      Sensor kann sie gesetzt haben, und ein MIDI-konformer Empfänger
    ///      verschöbe sonst jedes Release, bis Hold aus ist (MIDI 1.0, A-5);
    ///   2. ein gezieltes Off je gehaltener Taste (für Empfänger, die CC 123
    ///      ignorieren — das Notenbuch garantiert je Taste höchstens ein
    ///      offenes On);
    ///   3. CC 123 auf allen vier Kanälen.
    /// Setzt ein Sensor Hold danach wieder, ist das eine neue Eingabe.
    func panic(heldNotes: [NoteKey]) {
        for ch in 0..<4 {
            for cc in [64, 66, 69] { sink.send(MIDIMessage.controlChange(channel: ch, cc: cc, value: 0)) }
        }
        // Wartendes verwerfen; je gehaltener (oder laut Sender klingender)
        // Taste genau ein Off.
        scheduler.cancelAll(releasing: heldNotes.map { ($0.channel, $0.note) })
        allNotesOff()
    }

    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {
        // MIDIManager hat keine eigene Effektkette – No-Op.
    }
}
