import XCTest
import CoreMIDI
@testable import HarmonyMIDI

// MARK: – Probe: Zukunftsstempel an der virtuellen Quelle (R8-2b, Codex-Plan §3)
//
// Frage: Hält CoreMIDI ein über `MIDIReceived` verteiltes Paket mit
// Zeitstempel in der Zukunft bis zu diesem Zeitpunkt zurück, oder stellt es
// sofort zu (und der Empfänger entscheidet)? Gemessen am eigenen Loopback-
// Empfänger dieses Prozesses — das Verhalten anderer Empfänger (MainStage,
// Logic) ist damit nicht belegt. Nur mit HE3D_LIVE_MIDI=1.

final class VirtualSourceTimestampProbe: XCTestCase {

    private final class Arrivals: @unchecked Sendable {
        let lock = NSLock()
        var items: [(stamp: UInt64, arrival: UInt64, note: UInt8)] = []
    }

    private func seconds(_ ticks: Int64) -> Double {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return Double(ticks) * Double(info.numer) / Double(info.denom) * 1e-9
    }

    private func ticks(_ s: Double) -> UInt64 {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return UInt64(s * 1e9 * Double(info.denom) / Double(info.numer))
    }

    func test_futureTimestamp_loopback() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["HE3D_LIVE_MIDI"] == "1")
        var client: MIDIClientRef = 0, source: MIDIEndpointRef = 0, port: MIDIPortRef = 0
        XCTAssertEqual(MIDIClientCreate("HE3D-Probe" as CFString, nil, nil, &client), noErr)
        XCTAssertEqual(MIDISourceCreate(client, "HE3D-Probe-Quelle" as CFString, &source), noErr)
        let arrivals = Arrivals()
        XCTAssertEqual(MIDIInputPortCreateWithProtocol(client, "in" as CFString, ._1_0, &port) { list, _ in
            let now = mach_absolute_time()
            for packet in list.unsafeSequence() {
                let word = packet.pointee.words.0
                arrivals.lock.lock()
                arrivals.items.append((packet.pointee.timeStamp, now, UInt8((word >> 8) & 0x7F)))
                arrivals.lock.unlock()
            }
        }, noErr)
        XCTAssertEqual(MIDIPortConnectSource(port, source, nil), noErr)
        Thread.sleep(forTimeInterval: 0.2)

        // Drei Pakete: jetzt, +100 ms, +300 ms.
        let t0 = mach_absolute_time()
        let leads = [0.0, 0.1, 0.3]
        for (i, lead) in leads.enumerated() {
            var list = MIDIPacketList()
            let bytes: [UInt8] = [0x90, UInt8(60 + i), 100]
            let status = withUnsafeMutablePointer(to: &list) { l -> OSStatus in
                let p = MIDIPacketListInit(l)
                _ = bytes.withUnsafeBufferPointer { MIDIPacketListAdd(l, MemoryLayout<MIDIPacketList>.size, p, t0 + ticks(lead), 3, $0.baseAddress!) }
                return MIDIReceived(source, l)
            }
            XCTAssertEqual(status, noErr, "Senden \(i)")
        }
        Thread.sleep(forTimeInterval: 0.6)
        arrivals.lock.lock(); let items = arrivals.items; arrivals.lock.unlock()
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.map(\.note).sorted(), [60, 61, 62], "genau eine Ankunft je Note")
        for a in items {
            let i = Int(a.note) - 60
            guard leads.indices.contains(i) else { XCTFail("fremde Note \(a.note)"); continue }
            let stamp = seconds(Int64(bitPattern: a.stamp &- t0)), arrival = seconds(Int64(bitPattern: a.arrival &- t0))
            print(String(format: "[MIDIProbe] Note %d: Stempel %+.1f ms · Ankunft %+.1f ms (rel. Senden)",
                         a.note, stamp * 1000, arrival * 1000))
            XCTAssertEqual(stamp, leads[i], accuracy: 0.001, "Stempel reist unverändert mit")
            if leads[i] > 0 {
                // Befund, der die Architektur trägt: CoreMIDI hält nicht zurück.
                // Wird dieser Test rot, hält das System inzwischen zurück — dann
                // die Sender-Entscheidung neu prüfen.
                XCTAssertLessThan(arrival, leads[i] - 0.05, "Ankunft vor der Zielzeit")
            }
        }
        MIDIPortDispose(port); MIDIEndpointDispose(source); MIDIClientDispose(client)
    }
}
