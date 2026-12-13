import XCTest
import HarmonyMIDI
@testable import HarmonyEngine3D

// MARK: – App-MIDIManager auf HarmonyMIDI (R8-1d)
//
// Vertrag unverändert: zustandslose Bytes, Panic-Reihenfolge Hold-Reset →
// gezielte Offs → CC 123 auf vier Kanälen, Sensor-CC-Sperre.

private final class ByteLog: MIDIByteSink {
    var log: [[UInt8]] = []
    func send(_ bytes: [UInt8]) { log.append(bytes) }
}

final class MIDIManagerBytesTests: XCTestCase {

    func test_noteAndCCBytes() {
        let sink = ByteLog()
        let midi = MIDIManager(sink: sink)
        midi.noteOn(channel: 1, note: 40, velocity: 99)
        midi.noteOff(channel: 1, note: 40)
        midi.sendCC(channel: 2, cc: 7, value: 64)
        midi.sendCC(channel: 2, cc: 123, value: 0)     // Sensor darf das nicht
        XCTAssertEqual(sink.log, [[0x91, 40, 99], [0x81, 40, 0], [0xB2, 7, 64]])
    }

    func test_panicOrder_holdResetThenTargetedOffsThenCC123() {
        let sink = ByteLog()
        let midi = MIDIManager(sink: sink)
        midi.panic(heldNotes: [NoteKey(channel: 0, note: 60), NoteKey(channel: 2, note: 72)])
        var expected: [[UInt8]] = []
        for ch in 0..<4 { for cc: UInt8 in [64, 66, 69] { expected.append([0xB0 | UInt8(ch), cc, 0]) } }
        expected += [[0x80, 60, 0], [0x82, 72, 0]]
        for ch in 0..<4 { expected.append([0xB0 | UInt8(ch), 123, 0]) }
        XCTAssertEqual(sink.log, expected)
    }
}
