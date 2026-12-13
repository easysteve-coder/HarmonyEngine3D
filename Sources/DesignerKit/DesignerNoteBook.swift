import Foundation
import HarmonyMIDI

// MARK: – DesignerNoteBook (R8-1d)
//
// Wer hält welche Taste (Kanal, Note) im Designer — Akkord, Akkordton (je
// Anschlag eine ID) oder ein Button. Nur Main-Actor: Zustandswechsel und
// Bytes laufen in derselben Reihenfolge (Codex-Plan R8-1d, Befund 1).
//
// Regeln (wie das Notenbuch der App):
//   – höchstens ein offenes On je Taste;
//   – Neuanschlag einer belegten Taste: erst Off, dann On (Empfänger mit
//     Stimmenstapel geben damit frei);
//   – Off erst, wenn der letzte Besitzer loslässt;
//   – Loslassen eines Besitzers, der die Taste nicht hält, ist stumm.
// Zusätzlich: vom Designer gesetzte Haltepedale (CC 64/66/69) und die
// Wirkung bewusst gesendeter Kanalmodus-CCs (120, 121, 123–127).

@MainActor
final class DesignerNoteBook {

    struct Key: Hashable, Comparable {
        let channel: Int
        let note: UInt8
        init(channel: Int, note: Int) {
            self.channel = channel & 0x0F
            self.note = UInt8(max(0, min(127, note)))
        }
        static func < (a: Key, b: Key) -> Bool { (a.channel, a.note) < (b.channel, b.note) }
    }

    enum ButtonID: Hashable, CaseIterable { case a, b, x, l1, r1 }

    enum Owner: Hashable {
        case chord
        case chordTone(strike: Int)
        case button(ButtonID)
    }

    private let sink: MIDIByteSink
    private var owners: [Key: Set<Owner>] = [:]
    /// Je Kanal die gesetzten Haltepedale (CC-Nummer).
    private var pedals: [Int: Set<Int>] = [:]

    init(sink: MIDIByteSink) { self.sink = sink }

    func noteOn(_ key: Key, owner: Owner, velocity: UInt8) {
        if let current = owners[key], !current.isEmpty {
            sink.send(MIDIMessage.noteOff(channel: key.channel, note: key.note))
        }
        owners[key, default: []].insert(owner)
        sink.send(MIDIMessage.noteOn(channel: key.channel, note: key.note, velocity: max(1, velocity)))
    }

    func noteOff(_ key: Key, owner: Owner) {
        guard var current = owners[key], current.remove(owner) != nil else { return }
        if current.isEmpty {
            owners[key] = nil
            sink.send(MIDIMessage.noteOff(channel: key.channel, note: key.note))
        } else {
            owners[key] = current
        }
    }

    /// Bewusst gesendeter CC (Button-Mapping): senden und Wirkung führen.
    /// Kanalmodus (120, 123–127): erst die gehaltenen Tasten des Kanals
    /// gezielt lösen (für Empfänger, die den Kanalmodus ignorieren), dann den
    /// CC senden. CC 121 (Reset All Controllers): die Pedale bleiben für den
    /// Notaus vorgemerkt — ein Empfänger kann CC 121 ignorieren.
    func controlChange(channel: Int, cc: Int, value: Int) {
        let ch = channel & 0x0F
        if [120, 123, 124, 125, 126, 127].contains(cc) {
            for key in owners.keys.sorted() where key.channel == ch {
                sink.send(MIDIMessage.noteOff(channel: key.channel, note: key.note))
                owners[key] = nil
            }
        }
        sink.send(MIDIMessage.controlChange(channel: ch, cc: cc, value: value))
        if [64, 66, 69].contains(cc) {
            if value >= 64 { pedals[ch, default: []].insert(cc) } else { pedals[ch]?.remove(cc) }
        }
    }

    /// Notaus: gesetzte Haltepedale lösen, dann gezielte Offs (sortiert),
    /// dann CC 123 auf allen 16 Kanälen.
    func panic() {
        for ch in pedals.keys.sorted() {
            for cc in pedals[ch]!.sorted() { sink.send(MIDIMessage.controlChange(channel: ch, cc: cc, value: 0)) }
        }
        pedals.removeAll()
        for key in owners.keys.sorted() { sink.send(MIDIMessage.noteOff(channel: key.channel, note: key.note)) }
        owners.removeAll()
        for ch in 0..<16 { sink.send(MIDIMessage.allNotesOff(channel: ch)) }
    }

    var heldKeys: [Key] { owners.keys.sorted() }
    func owners(of key: Key) -> Set<Owner> { owners[key] ?? [] }
}
