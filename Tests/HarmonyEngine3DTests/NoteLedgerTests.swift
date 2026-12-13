import XCTest
@testable import HarmonyEngine3D
import HarmonyShared

// MARK: – Tests: Notenbuch mit Quellenidentität, Panic-Schnitt (R8-0b)
//
// Der Ausgang wird als MIDI-Empfänger modelliert, der je Note-On eine EIGENE
// Stimme vergibt und je Note-Off genau eine beendet (MIDI 1.0, Anhang A-4).
// Ein Modell „Menge klingender Tasten“ ließe die Regression „zwei On, ein Off“
// durch — dieses nicht.

/// Empfängermodell: offene Stimmen je Taste, thread-sicher.
private final class VoiceCountingOutput: AudioOutput {

    enum Call: Equatable {
        case on(Int, UInt8), off(Int, UInt8), allOff, panic([NoteKey])
    }

    private let lock = NSLock()
    private var voices: [NoteKey: Int] = [:]
    private var log: [Call] = []
    private var maxVoices = 0

    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return log }
    var openVoices: [NoteKey: Int] {
        lock.lock(); defer { lock.unlock() }
        return voices.filter { $0.value > 0 }
    }
    /// Höchste Zahl gleichzeitig offener Stimmen auf EINER Taste.
    var maxVoicesPerKey: Int { lock.lock(); defer { lock.unlock() }; return maxVoices }

    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {
        lock.lock(); defer { lock.unlock() }
        let key = NoteKey(channel: channel, note: note)
        voices[key, default: 0] += 1
        maxVoices = max(maxVoices, voices[key]!)
        log.append(.on(channel, note))
    }

    func noteOff(channel: Int, note: UInt8) {
        lock.lock(); defer { lock.unlock() }
        let key = NoteKey(channel: channel, note: note)
        if let n = voices[key], n > 0 { voices[key] = n - 1 }
        log.append(.off(channel, note))
    }

    func allNotesOff(channel: Int) {
        lock.lock(); defer { lock.unlock() }
        for key in voices.keys where key.channel == channel { voices[key] = 0 }
    }

    func allNotesOff() {
        lock.lock(); defer { lock.unlock() }
        voices.removeAll()
        log.append(.allOff)
    }

    /// Wie ein Empfänger ohne CC 123: nur die gezielten Offs zählen.
    var panicSendsTargetedOffs = false

    func panic(heldNotes: [NoteKey]) {
        lock.lock()
        log.append(.panic(heldNotes))
        lock.unlock()
        if panicSendsTargetedOffs {
            for key in heldNotes { noteOff(channel: key.channel, note: key.note) }
        } else {
            allNotesOff()
        }
    }

    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

private let C4 = NoteKey(channel: 0, note: 60)

final class NoteLedgerTests: XCTestCase {

    // MARK: – Zwei Quellen, gleiche Taste

    func testSecondSourceRetriggersBalancedAndFirstOffIsWithheld() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)
        let scene = ledger.port(for: .scene)
        let midi  = NoteOwner(.midiExternalSource, lane: 0)

        scene.noteOn(channel: 0, note: 60, velocity: 100)
        ledger.noteOn(midi, channel: 0, note: 60, velocity: 90)
        XCTAssertEqual(out.openVoices[C4], 1, "Neuanschlag: Off→On, nie zwei offene Stimmen")

        scene.noteOff(channel: 0, note: 60)
        XCTAssertEqual(out.openVoices[C4], 1, "Off der Szene darf die MIDI-Note nicht beenden")
        XCTAssertEqual(ledger.owners(holding: C4), [midi])

        ledger.noteOff(midi, channel: 0, note: 60)
        XCTAssertTrue(out.openVoices.isEmpty)
        XCTAssertEqual(out.calls, [.on(0, 60), .off(0, 60), .on(0, 60), .off(0, 60)])
        XCTAssertEqual(out.maxVoicesPerKey, 1)
    }

    func testSameOwnerRetriggerNeedsOneOff() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)
        let pad = ledger.port(for: .gamepad)

        pad.noteOn(channel: 3, note: 64, velocity: 100)
        pad.noteOn(channel: 3, note: 64, velocity: 100)
        pad.noteOff(channel: 3, note: 64)

        XCTAssertTrue(out.openVoices.isEmpty)
        XCTAssertTrue(ledger.heldKeys.isEmpty)
        XCTAssertEqual(out.maxVoicesPerKey, 1)
    }

    func testOffOfANonHolderIsForwardedOnlyWhenNobodyHolds() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)

        ledger.noteOff(NoteOwner(.scene), channel: 0, note: 60)
        XCTAssertEqual(out.calls, [.off(0, 60)], "niemand hält: harmloses Off geht raus")

        ledger.noteOn(NoteOwner(.midiVirtualDestination), channel: 0, note: 60, velocity: 80)
        ledger.noteOff(NoteOwner(.scene), channel: 0, note: 60)
        XCTAssertEqual(out.openVoices[C4], 1, "fremdes Off trifft keine gehaltene Note")
    }

    func testReleaseAllOfASourceLeavesOtherOwnersAlone() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)
        ledger.noteOn(NoteOwner(.midiExternalSource, lane: 0), channel: 0, note: 60, velocity: 80)
        ledger.noteOn(NoteOwner(.midiExternalSource, lane: 5), channel: 0, note: 62, velocity: 80)
        ledger.noteOn(NoteOwner(.scene), channel: 0, note: 60, velocity: 80)

        XCTAssertEqual(ledger.releaseAll(source: .midiExternalSource), 2)

        XCTAssertEqual(ledger.heldKeys, [C4])
        XCTAssertEqual(out.openVoices, [C4: 1])
    }

    // MARK: – Panic

    func testNoteOnBeforePanicIsCutAfterPanicIsBooked() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)
        let scene = ledger.port(for: .scene)
        let midi  = NoteOwner(.midiExternalSource)

        scene.noteOn(channel: 0, notes: [60, 64, 67], velocity: 100)
        ledger.panic()
        XCTAssertEqual(out.calls.suffix(2), [.panic([NoteKey(channel: 0, note: 60),
                                                     NoteKey(channel: 0, note: 64),
                                                     NoteKey(channel: 0, note: 67)]),
                                             .allOff])
        XCTAssertTrue(out.openVoices.isEmpty)
        XCTAssertTrue(ledger.heldKeys.isEmpty)

        // Nach dem Schnitt: neue MIDI-Note wird gebucht …
        ledger.noteOn(midi, channel: 0, note: 60, velocity: 90)
        // … und das verspätete Off des alten Szenen-Akkords trifft sie nicht.
        scene.noteOff(channel: 0, notes: [60, 64, 67])
        XCTAssertEqual(out.openVoices, [C4: 1])

        ledger.noteOff(midi, channel: 0, note: 60)
        XCTAssertTrue(out.openVoices.isEmpty)
        XCTAssertEqual(ledger.panicCount, 1)
    }

    /// Empfänger ohne CC 123: die gezielten Offs aus `panic(heldNotes:)`
    /// reichen, weil je Taste höchstens ein On offen ist.
    func testPanicHeldNotesSufficeForAReceiverIgnoringAllNotesOff() {
        let out = VoiceCountingOutput()
        out.panicSendsTargetedOffs = true
        let ledger = NoteLedger(output: out)
        ledger.noteOn(NoteOwner(.scene), channel: 0, note: 60, velocity: 100)
        ledger.noteOn(NoteOwner(.midiVirtualDestination, lane: 2), channel: 0, note: 60, velocity: 100)
        ledger.noteOn(NoteOwner(.gamepad), channel: 3, note: 72, velocity: 100)

        ledger.panic()

        XCTAssertTrue(out.openVoices.isEmpty)
    }

    /// Standardweg (interner Synth): Panic ist ein All-Off, keine Flut
    /// gezielter Offs, die den Ring füllen und das All-Off verdrängen könnte.
    func testDefaultBackendPanicIsASingleAllNotesOff() {
        final class Plain: AudioOutput {
            var events: [String] = []
            func noteOn(channel: Int, note: UInt8, velocity: UInt8) { events.append("on") }
            func noteOff(channel: Int, note: UInt8) { events.append("off") }
            func allNotesOff(channel: Int) { events.append("allOff\(channel)") }
            func allNotesOff() { events.append("allOff") }
            func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
        }
        let out = Plain()
        let ledger = NoteLedger(output: out)
        for n in UInt8(40)..<UInt8(120) {
            ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: n, velocity: 90)
        }
        let before = out.events.count
        ledger.panic()
        XCTAssertEqual(Array(out.events[before...]), ["allOff"])
    }

    func testShutdownCutsAndThenRejectsNewNotes() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)
        ledger.noteOn(NoteOwner(.scene), channel: 1, note: 36, velocity: 100)

        ledger.shutdown()
        ledger.noteOn(NoteOwner(.midiExternalSource), channel: 0, note: 60, velocity: 100)
        ledger.port(for: .scene).noteOn(channel: 0, notes: [60, 64], velocity: 100)

        XCTAssertTrue(out.openVoices.isEmpty)
        XCTAssertTrue(ledger.heldKeys.isEmpty)
        XCTAssertEqual(ledger.rejectedAfterShutdownCount, 3)
    }

    // MARK: – Nebenläufigkeit

    /// Ein Akkord ist ein Schnitt: Panic sieht ihn ganz oder gar nicht.
    func testPanicNeverSplitsAChord() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)
        let scene = ledger.port(for: .scene)
        let chord: [UInt8] = [60, 64, 67]
        let done = DispatchSemaphore(value: 0)

        let player = Thread {
            for _ in 0..<3000 {
                scene.noteOn(channel: 0, notes: chord, velocity: 100)
                scene.noteOff(channel: 0, notes: chord)
            }
            done.signal()
        }
        player.start()
        for _ in 0..<400 { ledger.panic() }
        done.wait()

        for case let .panic(keys) in out.calls {
            let notes = Set(keys.filter { $0.channel == 0 }.map(\.note))
            XCTAssertTrue(notes.isEmpty || notes == Set(chord),
                          "Panic hat einen halben Akkord gesehen: \(notes.sorted())")
        }
    }

    /// Szene, Gamepad, beide MIDI-Wege und Panic gleichzeitig. Danach gilt:
    /// offene Stimmen am Empfänger == gehaltene Tasten im Buch, nie mehr als
    /// eine Stimme je Taste; nach dem Lösen aller Quellen klingt nichts.
    func testConcurrentSourcesAndPanicLeaveNoHangingVoice() {
        let out = VoiceCountingOutput()
        let ledger = NoteLedger(output: out)
        let owners = [NoteOwner(.scene), NoteOwner(.gamepad),
                      NoteOwner(.midiVirtualDestination, lane: 0),
                      NoteOwner(.midiVirtualDestination, lane: 9),
                      NoteOwner(.midiExternalSource, lane: 0)]
        let group = DispatchGroup()

        for (i, owner) in owners.enumerated() {
            group.enter()
            Thread {
                var rng = SeededRNG(seed: UInt64(i + 1))
                for _ in 0..<4000 {
                    let note = UInt8(60 + Int(rng.next() % 4))
                    if rng.next() % 2 == 0 {
                        ledger.noteOn(owner, channel: 0, note: note, velocity: 100)
                    } else {
                        ledger.noteOff(owner, channel: 0, note: note)
                    }
                }
                group.leave()
            }.start()
        }
        group.enter()
        Thread {
            for _ in 0..<200 { ledger.panic(); Thread.sleep(forTimeInterval: 0.0002) }
            group.leave()
        }.start()
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)

        XCTAssertEqual(Set(out.openVoices.keys), ledger.heldKeys)
        XCTAssertTrue(out.openVoices.values.allSatisfy { $0 == 1 })
        XCTAssertEqual(out.maxVoicesPerKey, 1)

        for source in NoteSource.allCases { ledger.releaseAll(source: source) }
        XCTAssertTrue(out.openVoices.isEmpty, "hängend: \(out.openVoices)")
        XCTAssertTrue(ledger.heldKeys.isEmpty)
    }

    // MARK: – Sensor-CCs

    func testSensorCCsNeverSendChannelModeMessages() {
        XCTAssertTrue(MIDIManager.isSendableSensorCC(0))
        XCTAssertTrue(MIDIManager.isSendableSensorCC(119))
        for cc in 120...127 { XCTAssertFalse(MIDIManager.isSendableSensorCC(cc), "CC \(cc)") }
        XCTAssertFalse(MIDIManager.isSendableSensorCC(-1))
        XCTAssertFalse(MIDIManager.isSendableSensorCC(128))
    }
}
