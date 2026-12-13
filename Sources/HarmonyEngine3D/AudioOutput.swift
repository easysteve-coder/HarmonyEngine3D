import Foundation

// MARK: – AudioOutput
//
// Minimales Protokoll für alle Audio-Ausgabepfade (AudioEngine, MIDIManager).
//
// Grundprinzip: Die Engine ist ausschließlich ein Note-Event-Generator.
// Sie entscheidet nicht über Polyphonie, Legato, Voice-Stealing oder ADSR.
// Diese Entscheidungen trifft der Synth (SynthNode) bzw. das externe MIDI-Instrument.
//
// Kanalkonventionen:
//   CH 0 = Akkorde     CH 1 = Bass     CH 2 = Melodie     CH 3 = Chord-Tones
//
// ── Eventmodell: alle vier Kanäle verwenden noteOn/noteOff mit Notennummer ─────────
//
// CH0–CH3 senden noteOn(channel:note:velocity:) und noteOff(channel:note:) mit
// vollständiger Notennummer. allNotesOff(channel:) bleibt im Protokoll für
// außerordentliche Resets (z. B. △-Taste, App-Pause), nicht für reguläre Off-Events.

protocol AudioOutput: AnyObject {

    /// Startet eine Note auf dem angegebenen Kanal.
    /// Polyphonie, Legato und Voice-Stealing sind Entscheidungen des Implementierers
    /// (SynthNode, AVAudioUnitSampler oder MIDI-Instrument) – nicht des Aufrufers.
    func noteOn(channel: Int, note: UInt8, velocity: UInt8)

    /// Stoppt eine bestimmte Note auf dem angegebenen Kanal.
    /// Verwendung: CH0 – chord.midiNotes liefert die konkrete Notennummer.
    /// Für CH1/CH2 ist derzeit allNotesOff(channel:) erforderlich – siehe Kopfkommentar.
    func noteOff(channel: Int, note: UInt8)

    /// Wie oben, mit Anschlag-ID (R8-2c, ≠ 0): das Notenbuch vergibt je On
    /// eine ID und schließt mit genau dieser. Ein Off mit fremder ID beendet
    /// nie einen jüngeren Anschlag (Synth: Anschlagtabelle, MIDI: Klingend-
    /// Tabelle des Senders). Standard: ohne ID weiterreichen.
    func noteOn(channel: Int, note: UInt8, velocity: UInt8, strike: UInt32)
    func noteOff(channel: Int, note: UInt8, strike: UInt32)

    /// Geplant (R8-2c): On mit `strike` am Zeitpunkt `at`. `holdSeconds`:
    /// Mindestdauer ab dem ausgeführten On; ein früheres Off desselben
    /// Anschlags wird dorthin verschoben. Ein On auf eine noch klingende
    /// Taste schließt deren Anschlag vorher (Ausführender). `replacing`:
    /// der offene Anschlag, den dieses On ersetzt (0 = keiner) — er wird
    /// am Ziel geschlossen; verfällt das On (Zeitbruch), wird die Taste
    /// gelöst. Standard: sofort.
    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant,
                        strike: UInt32, holdSeconds: Double, replacing: UInt32)
    /// Geplantes Off genau dieses Anschlags (nie früher als `at`).
    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32)

    /// Stoppt alle laufenden Noten auf einem bestimmten Kanal.
    /// Eingesetzt wenn das Off-Event keine spezifische Notennummer trägt (CH1, CH2).
    func allNotesOff(channel: Int)

    /// Stoppt alle Noten auf allen Kanälen (z. B. △-Taste, App-Pause).
    func allNotesOff()

    /// Globaler Notaus aus dem Notenbuch (R8-0b): `heldNotes` sind alle Tasten,
    /// die laut `NoteLedger` noch ein offenes On haben. Ein Aufruf = ein
    /// Schnitt; die Implementierung entscheidet, wie sie beendet.
    /// Standard: `allNotesOff()` (interner Synth — ein Ereignis je Kanal statt
    /// vieler gezielter Offs, die den Ring füllen und das All-Off verdrängen
    /// könnten).
    func panic(heldNotes: [NoteKey])

    /// Nach einem ausdrücklichen Notaus (Menü, Knopf, △): Kanäle kurz still
    /// halten, damit Ausklang und Effektfahnen sofort verstummen (R8-3d).
    /// Standard: nichts (MIDI-Ausgang, Testausgänge).
    func holdSilenceAfterPanic()

    /// Überträgt eine FX-Konfiguration auf den angegebenen Kanal (Delay, Reverb, Volume).
    /// Bei Implementierungen ohne eigene Effektkette (MIDIManager) ist dies ein No-Op.
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int)
}

extension AudioOutput {
    func panic(heldNotes: [NoteKey]) {
        allNotesOff()
    }

    func holdSilenceAfterPanic() {}

    func noteOn(channel: Int, note: UInt8, velocity: UInt8, strike: UInt32) {
        noteOn(channel: channel, note: note, velocity: velocity)
    }

    func noteOff(channel: Int, note: UInt8, strike: UInt32) {
        noteOff(channel: channel, note: note)
    }

    func scheduleNoteOn(channel: Int, note: UInt8, velocity: UInt8, at: PlanInstant,
                        strike: UInt32, holdSeconds: Double, replacing: UInt32) {
        if replacing != 0 { noteOff(channel: channel, note: note, strike: replacing) }
        noteOn(channel: channel, note: note, velocity: velocity, strike: strike)
    }

    func scheduleNoteOff(channel: Int, note: UInt8, at: PlanInstant, strike: UInt32) {
        noteOff(channel: channel, note: note, strike: strike)
    }
}
