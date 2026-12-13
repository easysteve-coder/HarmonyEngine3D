import XCTest
import CoreMIDI
@testable import HarmonyEngine3D
import HarmonyTime

// MARK: – Echte CoreMIDI-Strecke für „Clock folgen“ (R8-2)
//
// Bildet den MIDI-Testsender (`../MIDI Sender`) nach: virtuelle Quelle,
// Start (FA) und 24-ppq-Clock (F8) mit Hostzeit-Stempeln wie dessen
// GeneratorEngine. Empfang über den echten `MIDIInputManager` (Fremdquelle,
// UMP-Dekodierung, Marke, Router-Schnitt) in den echten `ExternalClockTempo`.
//
// Legt systemweit sichtbare Endpunkte an, daher nur mit
// `HE3D_COREMIDI_PROBE=1` (nicht in der normalen Suite).

final class CoreMIDIClockProbeTests: XCTestCase {

    private final class Received: @unchecked Sendable {
        let lock = NSLock()
        var events: [(UInt8, UInt64)] = []
        func add(_ s: UInt8, _ t: UInt64) { lock.lock(); events.append((s, t)); lock.unlock() }
        var snapshot: [(UInt8, UInt64)] { lock.lock(); defer { lock.unlock() }; return events }
    }

    func test_externalClockOverCoreMIDI_tempoPhaseStop() throws {
        guard ProcessInfo.processInfo.environment["HE3D_COREMIDI_PROBE"] == "1" else {
            throw XCTSkip("CoreMIDI-Probe: HE3D_COREMIDI_PROBE=1 setzen")
        }
        // Sender (wie MIDI Sender: virtuelle Quelle).
        var client = MIDIClientRef(), source = MIDIEndpointRef()
        XCTAssertEqual(MIDIClientCreateWithBlock("HE3D Clock Probe" as CFString, &client, nil), noErr)
        XCTAssertEqual(MIDISourceCreateWithProtocol(client, "HE3D Clock Probe" as CFString, ._1_0, &source), noErr)
        defer { MIDIEndpointDispose(source); MIDIClientDispose(client) }
        var uid: MIDIUniqueID = 0
        MIDIObjectGetIntegerProperty(source, kMIDIPropertyUniqueID, &uid)

        func destinationsNamedLikeApp() -> Int {
            (0..<MIDIGetNumberOfDestinations()).filter { i in
                var name: Unmanaged<CFString>?
                MIDIObjectGetStringProperty(MIDIGetDestination(i), kMIDIPropertyName, &name)
                return (name?.takeRetainedValue() as String?) == MIDIEndpointNames.virtualDestination
            }.count
        }
        let destinationsBefore = destinationsNamedLikeApp()

        // Empfänger: echter Eingang + echter Schätzer.
        let ext = ExternalClockTempo()
        let rx = Received()
        let input = MIDIInputManager(ledger: NoteLedger(output: NullOutput()))
        input.onRealtime = { status, ticks, src in
            rx.add(status, ticks)
            ext.receive(status, atHostSeconds: HostTime.seconds(fromTicks: ticks), source: src)
        }
        var cfg = MIDIInputConfig()
        cfg.selectedSourceUniqueID = uid
        cfg.selectedSourceName = "HE3D Clock Probe"
        input.start(config: cfg)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))          // Verbindung aufbauen

        // Senden in Echtzeit: FA, dann F8 bei 100 BPM, jeweils mit Hostzeit.
        func send(_ status: UInt8, at ticks: UInt64) {
            var list = MIDIEventList()
            let packet = MIDIEventListInit(&list, ._1_0)
            var word = UInt32(0x10) << 24 | UInt32(status) << 16
            MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, ticks, 1, &word)
            MIDIReceivedEventList(source, &list)
        }
        let bpm = 100.0
        let interval = 60.0 / (bpm * 24)
        let t0 = HostTime.seconds(fromTicks: HostTime.now()) + 0.05
        let startTicks = HostTime.ticks(fromSeconds: t0)
        mach_wait_until(startTicks); send(0xFA, at: startTicks)
        let firstTick = t0 + 0.01
        for i in 0..<72 {                                                // 3 Beats
            let at = HostTime.ticks(fromSeconds: firstTick + Double(i) * interval)
            mach_wait_until(at); send(0xF8, at: at)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let now = HostTime.seconds(fromTicks: HostTime.now())
        let state = ext.state(nowSeconds: now)

        let got = rx.snapshot
        XCTAssertEqual(got.first?.0, 0xFA, "Start kommt an")
        XCTAssertEqual(got.filter { $0.0 == 0xF8 }.count, 72, "alle Clock-Impulse kommen an")
        XCTAssertEqual(state.bpm ?? 0, bpm, accuracy: 0.15, "Tempo der fremden Clock")
        XCTAssertEqual(state.phaseHostSeconds ?? 0, firstTick, accuracy: 1e-4, "Beat 0 = erster F8 nach Start")

        let stop = HostTime.now(); send(0xFC, at: stop)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(ext.state(nowSeconds: HostTime.seconds(fromTicks: HostTime.now())), ExternalClockState(),
                       "Stopp: eigenes Tempo, keine Phase")
        XCTAssertEqual(destinationsNamedLikeApp(), destinationsBefore + 1)
        input.shutdown()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(destinationsNamedLikeApp(), destinationsBefore, "Empfänger vollständig abgebaut")
        XCTAssertFalse(input.isVirtualDestinationReady)
    }
}

private final class NullOutput: AudioOutput {
    func noteOn(channel: Int, note: UInt8, velocity: UInt8) {}
    func noteOff(channel: Int, note: UInt8) {}
    func allNotesOff(channel: Int) {}
    func allNotesOff() {}
    func applyFXConfig(_ cfg: ChannelFXConfig, channel: Int) {}
}

/// Codex 7e31929: eine nach `shutdown` noch eingereihte Konfiguration
/// (Setup-Meldung, Einstellung) öffnet keinen Weg mehr. Ohne CoreMIDI.
final class MIDIInputShutdownTests: XCTestCase {
    func test_applyAfterShutdown_keepsPathsClosed() {
        let input = MIDIInputManager(ledger: NoteLedger(output: NullOutput()))
        input.shutdown()
        XCTAssertEqual(input.router.currentToken(for: .virtualDestination), 0)
        input.apply(config: MIDIInputConfig())                      // eingeschaltet
        XCTAssertEqual(input.router.currentToken(for: .virtualDestination), 0, "bleibt zu")
    }
}
