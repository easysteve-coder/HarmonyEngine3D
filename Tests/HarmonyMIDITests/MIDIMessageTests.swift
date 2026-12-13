import XCTest
@testable import HarmonyMIDI

final class MIDIMessageTests: XCTestCase {
    func test_encoding_lengthsAndStatusBytes() {
        XCTAssertEqual(MIDIMessage.noteOn(channel: 2, note: 60, velocity: 100), [0x92, 60, 100])
        XCTAssertEqual(MIDIMessage.noteOff(channel: 15, note: 61), [0x8F, 61, 0])
        XCTAssertEqual(MIDIMessage.controlChange(channel: 1, cc: 64, value: 200), [0xB1, 64, 127])
        XCTAssertEqual(MIDIMessage.allNotesOff(channel: 3), [0xB3, 123, 0])
        XCTAssertEqual(MIDIMessage.clockTick, [0xF8])
        XCTAssertEqual(MIDIMessage.start, [0xFA])
        XCTAssertEqual(MIDIMessage.stop, [0xFC])
        XCTAssertEqual(MIDIMessage.noteOn(channel: 17, note: 200, velocity: 255), [0x91, 72, 127], "maskiert")
    }

    func test_sensorCCRange() {
        XCTAssertTrue(MIDIMessage.isSendableSensorCC(0))
        XCTAssertTrue(MIDIMessage.isSendableSensorCC(119))
        for cc in 120...127 { XCTAssertFalse(MIDIMessage.isSendableSensorCC(cc)) }
    }
}
