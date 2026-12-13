import XCTest
@testable import HarmonyEngine3D
import HarmonyMIDI

// MARK: – Tests: Anschlag-IDs im Notenbuch (R8-2c)
//
// Jedes On bekommt eine neue ID, jedes Off trägt die ID des offenen Ons —
// Voraussetzung dafür, dass ein Off nie einen jüngeren (auch geplanten)
// Anschlag trifft.

private final class StrikeLog: AudioOutput {
    enum Call: Equatable { case on(UInt8, UInt32), off(UInt8, UInt32) }
    var calls: [Call] = []
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) { XCTFail("ohne ID") }
    func noteOff(channel: Int, note: UInt8) { XCTFail("ohne ID") }
    func noteOn(channel: Int, note: UInt8, velocity: UInt8, strike: UInt32) { calls.append(.on(note, strike)) }
    func noteOff(channel: Int, note: UInt8, strike: UInt32) { calls.append(.off(note, strike)) }
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

final class NoteLedgerStrikeTests: XCTestCase {

    func test_everyOn_getsNewId_andEveryOff_closesExactlyIt() {
        let out = StrikeLog(), ledger = NoteLedger(output: out)
        let scene = NoteOwner(.scene), midi = NoteOwner(.midiExternalSource)
        ledger.noteOn(scene, channel: 0, note: 60, velocity: 100)       // On #1
        ledger.noteOn(midi, channel: 0, note: 60, velocity: 100)        // Neuanschlag: Off #1, On #2
        ledger.noteOff(scene, channel: 0, note: 60)                     // MIDI hält noch: nichts
        ledger.noteOff(midi, channel: 0, note: 60)                      // Off #2
        ledger.noteOff(midi, channel: 0, note: 60)                      // niemand hält: Off mit ID 0
        XCTAssertEqual(out.calls, [.on(60, 1), .off(60, 1), .on(60, 2), .off(60, 2), .off(60, 0)])
    }

    func test_panic_forgetsIds_nextOnIsNew() {
        let out = StrikeLog(), ledger = NoteLedger(output: out)
        ledger.noteOn(NoteOwner(.scene), channel: 0, note: 60, velocity: 100)
        ledger.panic()
        ledger.noteOff(NoteOwner(.scene), channel: 0, note: 60)          // verspätet: niemand hält
        ledger.noteOn(NoteOwner(.scene), channel: 0, note: 60, velocity: 100)
        XCTAssertEqual(out.calls, [.on(60, 1), .off(60, 0), .on(60, 2)])
    }

    /// Produktweg MIDI: Notenbuch → MIDIManager → Sender. Bytes unverändert
    /// gegenüber heute (Off, On, Off).
    func test_midiPath_bytesUnchanged_forRestrikeAndRelease() {
        final class Bytes: MIDIByteSink, @unchecked Sendable {
            var all: [[UInt8]] = []
            func send(_ bytes: [UInt8]) { all.append(bytes) }
        }
        let sink = Bytes(), midi = MIDIManager(sink: sink), ledger = NoteLedger(output: midi)
        ledger.noteOn(NoteOwner(.scene), channel: 1, note: 40, velocity: 90)
        ledger.noteOn(NoteOwner(.midiVirtualDestination), channel: 1, note: 40, velocity: 80)
        ledger.releaseAll(source: .scene)
        ledger.releaseAll(source: .midiVirtualDestination)
        XCTAssertEqual(sink.all, [[0x91, 40, 90], [0x81, 40, 0], [0x91, 40, 80], [0x81, 40, 0]])
    }
}
