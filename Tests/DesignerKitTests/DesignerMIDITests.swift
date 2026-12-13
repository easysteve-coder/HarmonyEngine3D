import XCTest
import HarmonyMIDI
@testable import DesignerKit

// MARK: – Designer-MIDI: Notenbesitz, Buttons, Notaus, Clock (R8-1d)
//
// Echte Aufrufwege mit Byte-Senke und manuell auslösbarem Zeitgeber
// (Codex-Plan R8-1d). Bytes als lesbare Kürzel: "on 0/60", "off 0/60",
// "cc 2/64=0", "clk", "start", "stop".

final class RecordingSink: MIDIByteSink {
    private let lock = NSLock()
    private var log: [[UInt8]] = []
    func send(_ bytes: [UInt8]) { lock.lock(); log.append(bytes); lock.unlock() }
    var messages: [String] {
        lock.lock(); defer { lock.unlock() }
        return log.map { b in
            switch b[0] {
            case 0xF8: return "clk"
            case 0xFA: return "start"
            case 0xFC: return "stop"
            default:
                let ch = Int(b[0] & 0x0F)
                switch b[0] & 0xF0 {
                case 0x90: return "on \(ch)/\(b[1])"
                case 0x80: return "off \(ch)/\(b[1])"
                case 0xB0: return "cc \(ch)/\(b[1])=\(b[2])"
                default:   return "?"
                }
            }
        }
    }
    func clear() { lock.lock(); log.removeAll(); lock.unlock() }
}

@MainActor
final class DesignerMIDITests: XCTestCase {

    private var sink: RecordingSink!
    private var pending: [() -> Void] = []
    private var midi: MIDIManager!

    override func setUp() async throws {
        sink = RecordingSink()
        pending = []
        midi = MIDIManager(sink: sink, schedule: { [unowned self] _, work in
            self.pending.append { MainActor.assumeIsolatedIfAvailable(work) }
        })
    }

    private func fireTimer(_ i: Int) { pending[i]() }

    // MARK: Akkord

    func test_channelChangeWhileChordSounds_releasesOnTheOriginalChannel() {
        midi.playChord([60, 64])
        midi.chordChannel = 1
        sink.clear()
        midi.stopCurrentChord()
        XCTAssertEqual(sink.messages, ["off 0/60", "off 0/64"])
    }

    // MARK: Akkordton

    func test_oldToneTimer_doesNotCutAYoungerStrike() {
        midi.playChordTone(60, velocity: 90)          // Anschlag 1
        midi.playChordTone(60, velocity: 90)          // Anschlag 2 (Neuanschlag)
        XCTAssertEqual(sink.messages, ["on 3/60", "off 3/60", "on 3/60"])
        sink.clear()
        fireTimer(0)                                  // Timer von Anschlag 1
        XCTAssertEqual(sink.messages, [], "Anschlag 2 klingt weiter")
        fireTimer(1)
        XCTAssertEqual(sink.messages, ["off 3/60"])
    }

    func test_toneTimerAfterPanicAndNewStrike_staysSilent() {
        midi.playChordTone(60, velocity: 90)
        midi.stopAll()
        midi.playChordTone(60, velocity: 90)
        sink.clear()
        fireTimer(0)
        XCTAssertEqual(sink.messages, [])
        fireTimer(1)
        XCTAssertEqual(sink.messages, ["off 3/60"])
    }

    // MARK: Buttons (über das ViewModel)

    func test_releaseAfterRemap_releasesTheOriginalPress() {
        MIDIManager.shared = midi
        let vm = DesignerViewModel()
        let epoch = DesignerGamepad.shared.connectionEpoch
        vm.mappingA = ButtonMapping(kind: .note, channel: 0, number: 60, value: 100)
        vm.handleButton(.a, pressed: true, epoch: epoch)
        vm.mappingA = ButtonMapping(kind: .note, channel: 1, number: 61, value: 100)
        vm.handleButton(.a, pressed: false, epoch: epoch)
        XCTAssertEqual(sink.messages, ["on 0/60", "off 0/60"])

        sink.clear()
        vm.handleButton(.a, pressed: true, epoch: epoch)
        vm.mappingA = ButtonMapping()               // auf „aus“ umgestellt
        vm.handleButton(.a, pressed: false, epoch: epoch)
        XCTAssertEqual(sink.messages, ["on 1/61", "off 1/61"], "Wechsel auf .off verschluckt kein Release")
    }

    func test_pressFromAnOldControllerEpoch_isDropped() {
        MIDIManager.shared = midi
        let vm = DesignerViewModel()
        vm.mappingA = ButtonMapping(kind: .note, channel: 0, number: 60, value: 100)
        vm.handleButton(.a, pressed: true, epoch: DesignerGamepad.shared.connectionEpoch - 1)
        XCTAssertEqual(sink.messages, [])
    }

    func test_twoButtonsOnOneKey_lastReleaseSendsTheOff() {
        midi.buttonNotePressed(.a, channel: 0, note: 60, velocity: 100, epoch: 1)
        midi.buttonNotePressed(.b, channel: 0, note: 60, velocity: 100, epoch: 1)
        midi.buttonReleased(.a, epoch: 1)
        XCTAssertEqual(sink.messages, ["on 0/60", "off 0/60", "on 0/60"])
        midi.buttonReleased(.b, epoch: 1)
        XCTAssertEqual(sink.messages.last, "off 0/60")
        XCTAssertEqual(sink.messages.count, 4)
    }

    func test_controllerUnpluggedWithHeldButton_releasesIt() {
        midi.buttonNotePressed(.l1, channel: 5, note: 40, velocity: 100, epoch: 3)
        midi.releaseButtons(endingEpoch: 3)
        XCTAssertEqual(sink.messages, ["on 5/40", "off 5/40"])
    }

    /// Codex-Review R8-1d: ein spätes Release und ein später Abzug aus der
    /// alten Epoche dürfen den Press des neuen Controllers nicht beenden.
    func test_lateReleaseOrUnplugFromOldEpoch_keepsTheNewPress() {
        midi.buttonNotePressed(.a, channel: 1, note: 61, velocity: 100, epoch: 2)
        midi.buttonReleased(.a, epoch: 1)
        midi.releaseButtons(endingEpoch: 1)
        XCTAssertEqual(sink.messages, ["on 1/61"])
        midi.buttonReleased(.a, epoch: 2)
        XCTAssertEqual(sink.messages, ["on 1/61", "off 1/61"])
    }

    // MARK: Notaus

    func test_panic_releasesPedalsThenHeldKeysThenCC123OnAllChannels() {
        midi.playChord([60])
        midi.playChordTone(67, velocity: 90)
        midi.buttonNotePressed(.x, channel: 2, note: 50, velocity: 100, epoch: 1)
        midi.sendCC(channel: 2, cc: 64, value: 127)   // Sustain vom Designer
        sink.clear()
        midi.stopAll()
        let expected = ["cc 2/64=0", "off 0/60", "off 2/50", "off 3/67"] + (0..<16).map { "cc \($0)/123=0" }
        XCTAssertEqual(sink.messages, expected)
        sink.clear()
        fireTimer(0)
        midi.buttonReleased(.x, epoch: 1)
        midi.stopCurrentChord()
        XCTAssertEqual(sink.messages, [], "alte Löser nach dem Notaus stumm")
    }

    /// Codex-Review R8-1d: ein bewusst gesendeter Kanalmodus-CC löst die
    /// Tasten des Kanals vorher gezielt (Empfänger, die CC 123 ignorieren).
    func test_deliberateChannelModeCC_releasesThatChannelsKeysFirst() {
        midi.playChord([60, 64])
        midi.playChordTone(67, velocity: 90)          // anderer Kanal (3) bleibt
        sink.clear()
        midi.sendCC(channel: 0, cc: 123, value: 0)
        XCTAssertEqual(sink.messages, ["off 0/60", "off 0/64", "cc 0/123=0"])
        sink.clear()
        midi.stopCurrentChord()
        XCTAssertEqual(sink.messages, [], "schon gelöst")
        XCTAssertEqual(midi.notes.heldKeys.map(\.channel), [3])
    }

    /// Codex-Review R8-1d: nach CC 121 bleibt ein gesetztes Pedal für den
    /// Notaus vorgemerkt (Empfänger können CC 121 ignorieren).
    func test_resetAllControllers_keepsPedalForPanic() {
        midi.sendCC(channel: 4, cc: 64, value: 127)
        midi.sendCC(channel: 4, cc: 121, value: 0)
        sink.clear()
        midi.stopAll()
        XCTAssertEqual(sink.messages.first, "cc 4/64=0")
    }

    // MARK: Beenden

    func test_shutdown_blocksInputAndReleasesEverything() {
        midi.playChord([60])
        midi.shutdown()
        sink.clear()
        midi.playChord([62])
        midi.playChordTone(64, velocity: 90)
        midi.buttonNotePressed(.a, channel: 0, note: 1, velocity: 1, epoch: 1)
        XCTAssertEqual(sink.messages, [])
    }

    // MARK: Clock

    /// Codex-Review R8-1d: Tempowechsel bei laufender Clock sendet FC → FA;
    /// ein Tick der alten Generation nach dem Neustart und jeder Tick nach
    /// dem Stop bleibt stumm (kontrolliert zugestellt, nicht per Schlaf).
    func test_clock_restartStopsFirstAndOldTicksStaySilent() {
        midi.startClock(bpm: 1)                       // langsamer Timer: keine Ticks im Test
        let g1 = midi.clock.currentGeneration
        midi.startClock(bpm: 1)                       // Tempowechsel
        let g2 = midi.clock.currentGeneration
        midi.clock.deliverTickForTest(generation: g1)
        midi.clock.deliverTickForTest(generation: g2)
        midi.stopClock()
        midi.clock.deliverTickForTest(generation: g2)
        let m = sink.messages
        // Der Timer startet mit Frist „jetzt“: je Generation evtl. ein echter
        // Tick. Geprüft wird die Reihenfolge der Transportbytes und dass nach
        // FC kein Tick mehr kommt.
        XCTAssertEqual(m.filter { $0 != "clk" }, ["start", "stop", "start", "stop"])
        XCTAssertEqual(m.last, "stop")
        XCTAssertNotEqual(g1, g2)
    }

    func test_clock_tickOfCurrentGeneration_isSent() {
        midi.startClock(bpm: 1)                       // Intervall 2,5 s
        let g = midi.clock.currentGeneration
        // Der echte Timer tickt sofort einmal (Frist „jetzt“) — abwarten,
        // sonst landet dieser Tick nach `clear()` und der Zähler wackelt.
        Thread.sleep(forTimeInterval: 0.1)
        sink.clear()
        midi.clock.deliverTickForTest(generation: g)
        midi.clock.deliverTickForTest(generation: g - 1)
        XCTAssertEqual(sink.messages.filter { $0 == "clk" }.count, 1)
        midi.stopClock()
    }
}

extension MainActor {
    /// Testhilfe: Arbeit läuft im Test ohnehin auf Main.
    @MainActor static func assumeIsolatedIfAvailable(_ work: @MainActor () -> Void) { work() }
}
