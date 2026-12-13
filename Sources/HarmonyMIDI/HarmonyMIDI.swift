import CoreMIDI
import Foundation

// MARK: – HarmonyMIDI (R8-1d)
//
// Gemeinsamer MIDI-Ausgang für App und DesignerKit: virtuelle Quelle und
// Nachrichtenkodierung. Notenbesitz bleibt beim Aufrufer — die App führt ihn
// im `NoteLedger` (Reihenfolge unter dessen Lock), der Designer in seinem
// Main-Actor-Notenbuch; Lebenszyklen und Aufrufer unterscheiden sich
// (Codex-Plan R8-1d).

/// Ziel für rohe MIDI-Bytes. Produktiv: `VirtualMIDISource`; Tests: Aufzeichnung.
public protocol MIDIByteSink: AnyObject {
    func send(_ bytes: [UInt8])
}

/// Virtuelle CoreMIDI-Quelle. Client und Quelle werden in `init` angelegt
/// und leben so lange wie die Instanz (produktiv: Singleton bis Prozessende).
/// `send` ist von jedem Thread aufrufbar (`MIDIReceived` ist threadsicher;
/// Paketspeicher je Aufruf). Die Reihenfolge konkurrierender Aufrufer legt
/// der Aufrufer fest, nicht diese Klasse.
public final class VirtualMIDISource: MIDIByteSink {
    private var client: MIDIClientRef = 0
    private var source: MIDIEndpointRef = 0

    /// Fehlgeschlagene Sendungen (Paketaufbau oder `MIDIReceived`). Unter
    /// Lock: `send` läuft auf Main und auf der Clock-Queue (kein Renderpfad).
    private let failureLock = NSLock()
    private var failures = 0
    public var failedSends: Int { failureLock.lock(); defer { failureLock.unlock() }; return failures }

    public init(clientName: String, sourceName: String) {
        let clientErr = MIDIClientCreate(clientName as CFString, nil, nil, &client)
        guard clientErr == noErr else {
            print("⚠️  MIDI Client '\(clientName)' nicht erstellt: \(clientErr)")
            return
        }
        let sourceErr = MIDISourceCreate(client, sourceName as CFString, &source)
        guard sourceErr == noErr else {
            print("⚠️  MIDI-Quelle '\(sourceName)' nicht erstellt: \(sourceErr)")
            source = 0
            return
        }
        print("🎵 MIDI Virtual Source bereit: '\(sourceName)'")
    }

    public var isAvailable: Bool { source != 0 }

    /// Eine Nachricht (1–3 Bytes). Zeitstempel = jetzt (`mach_absolute_time`):
    /// bei `MIDIReceived` ist der Zeitstempel der Empfangszeitpunkt aus Sicht
    /// der Clients, nicht wie bei `MIDISend` ein Planungszeitpunkt.
    public func send(_ bytes: [UInt8]) {
        guard source != 0, (1...3).contains(bytes.count) else { return }
        // Typisierter Speicher in voller Größe des Swift-Typs; diese Größe ist
        // auch die Kapazität für MIDIPacketListAdd. (MIDIPacketListAdd meldet
        // Platzmangel in C mit NULL; Swift importiert den Rückgabewert
        // nicht-optional — ein Paket mit ≤ 3 Bytes passt immer.)
        var packetList = MIDIPacketList()
        let status: OSStatus = withUnsafeMutablePointer(to: &packetList) { list in
            let first = MIDIPacketListInit(list)
            _ = bytes.withUnsafeBufferPointer { b in
                MIDIPacketListAdd(list, MemoryLayout<MIDIPacketList>.size, first,
                                  mach_absolute_time(), b.count, b.baseAddress!)
            }
            return MIDIReceived(source, list)
        }
        guard status == noErr else {
            failureLock.lock(); failures += 1; failureLock.unlock()
            return
        }
    }
}

// MARK: – Nachrichten

public enum MIDIMessage {
    public static func noteOn(channel: Int, note: UInt8, velocity: UInt8) -> [UInt8] {
        [0x90 | UInt8(channel & 0x0F), note & 0x7F, velocity & 0x7F]
    }
    public static func noteOff(channel: Int, note: UInt8) -> [UInt8] {
        [0x80 | UInt8(channel & 0x0F), note & 0x7F, 0]
    }
    public static func controlChange(channel: Int, cc: Int, value: Int) -> [UInt8] {
        [0xB0 | UInt8(channel & 0x0F), UInt8(cc & 0x7F), UInt8(max(0, min(127, value)))]
    }
    public static func allNotesOff(channel: Int) -> [UInt8] { controlChange(channel: channel, cc: 123, value: 0) }
    public static let clockTick: [UInt8] = [0xF8]
    public static let start: [UInt8] = [0xFA]
    public static let stop: [UInt8] = [0xFC]

    /// Sensoren dürfen nur Controller 0–119 senden; 120–127 sind
    /// Kanalmodus-Nachrichten (u. a. All Notes Off), die ein Empfänger
    /// ausführen würde, während das Notenbuch die Noten weiter als gehalten
    /// führt (R8-0b).
    public static func isSendableSensorCC(_ cc: Int) -> Bool { (0..<120).contains(cc) }
}
