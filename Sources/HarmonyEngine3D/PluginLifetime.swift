import AVFoundation
import Foundation

// MARK: – Lebensdauer von Plugin-Instanzen gehört Main (R8-3d)
//
// Befund Prüflauf 22.11.2026: Cardinal Synth baut im Destruktor seine
// Oberfläche ab (`removeFromSuperview`). Fällt die letzte Referenz auf den
// Knoten abseits von Main (Steuerseite, Befehls-Queue, Timer), bricht AppKit
// ab. Vertrag (Codex, Architektur-Einschätzung 22.11.):
//
// - `PluginRegistry` (nur Main) besitzt je Instanz den nativen Knoten und
//   native Beigaben (MIDI-Block) stark.
// - `PluginHandle` reist mit allen Host-Haltern (Instrument-Bindung,
//   Insert-Slots und -Kandidaten, Ladeergebnisse, Bedienfeld-Ziele) und hält
//   den Knoten selbst NICHT stark. Sein letzter ARC-Release stellt die
//   Entfernung des Eintrags auf Main zu — dort fällt die letzte Referenz.
// - Niemand speichert den rohen Knoten oder eine native Beigabe außerhalb
//   des Handles. Lokale Kopien leben nur, solange ein Halter den Handle
//   trägt; wo der Audiograph den Knoten hält, behält der Auftrag bzw. Slot
//   den Handle bis nach dem Abhängen.
// - Finale Ressourcenfreigabe (`deallocateRenderResources`) beim Entfernen
//   auf Main.
// - Wer einen Knoten abhängt, hält dabei einen Handle — bis nach dem Ende
//   aller eigenen nativen Referenzen (lokale Kopien, `attachedNodes`,
//   Autoreleasepool). So machen es Quellwechsel und Insert-Kette. Ein
//   künftiger Abbau der ganzen Engine (gibt es heute nicht; die Engine lebt
//   bis zum App-Ende) muss dieselbe Reihenfolge für alle aktiven Knoten
//   einhalten.
// - Fällt der letzte Handle trotzdem bei angehängtem Knoten, parkt das
//   Register den Eintrag, bis der Knoten abgehängt ist. Das ist eine
//   Notbremse, kein Beweis: Main sieht nur „nicht mehr angehängt“, nicht,
//   ob der abhängende Auftrag noch eine eigene Referenz hält (Codex
//   e7c554f).
//
// Grenze: Bei asynchronen Plugin-Rückrufen (AUv3 außerhalb des Prozesses)
// hält das System selbst den Knoten bis zur Rückkehr seines Rückrufs auf
// dessen Thread; das liegt außerhalb dieses Vertrags.

/// Register der lebenden Plugin-Instanzen (nur Main).
enum PluginRegistry {
    final class Entry {
        let node: AVAudioUnit
        var extras: [AnyObject] = []
        init(node: AVAudioUnit) { self.node = node }
    }
    nonisolated(unsafe) private static var entries: [UInt64: Entry] = [:]
    nonisolated(unsafe) private static var nextID: UInt64 = 0
    /// Ohne Handle, aber noch angehängt: warten auf das Abhängen (Main).
    nonisolated(unsafe) private static var parked = Set<UInt64>()

    fileprivate static func add(_ node: AVAudioUnit) -> (UInt64, Unmanaged<Entry>) {
        precondition(Thread.isMainThread, "Plugin-Register nur auf Main")
        nextID += 1
        let e = Entry(node: node)
        entries[nextID] = e
        return (nextID, Unmanaged.passUnretained(e))
    }

    fileprivate static func remove(_ id: UInt64) {
        precondition(Thread.isMainThread)
        // Prüfung vor dem Entfernen (Codex 69a2950): noch angehängt heißt, die
        // Engine hält und zieht den Knoten womöglich noch. Dann bleibt der
        // Eintrag (samt Beigaben) geparkt, bis der Knoten abgehängt ist;
        // Freigabe danach auf Main. Notbremse, keine Garantie: eine eigene
        // Referenz des abhängenden Auftrags sieht Main nicht (Dateikopf).
        // Hängt er bis zum App-Ende, endet er mit dem Prozess.
        guard let e = entries[id] else { return }
        if e.node.engine != nil {
            #if DEBUG
            if parked.insert(id).inserted { removedWhileAttachedForTest += 1 }
            #else
            parked.insert(id)
            #endif
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) { remove(id) }
            return
        }
        parked.remove(id)
        entries.removeValue(forKey: id)
        #if DEBUG
        removedForTest += 1
        #endif
        let au = e.node.auAudioUnit
        if au.renderResourcesAllocated { au.deallocateRenderResources() }
    }

    /// Geparkte Einträge (Tests; Main).
    static var parkedCountForTest: Int { precondition(Thread.isMainThread); return parked.count }
    /// Lebende Einträge (Tests; Main).
    static var countForTest: Int { precondition(Thread.isMainThread); return entries.count }
    /// Lebende Einträge einer Komponente (Tests; Main).
    static func countForTest(subType: OSType) -> Int {
        precondition(Thread.isMainThread)
        return entries.values.filter { $0.node.audioComponentDescription.componentSubType == subType }.count
    }
    #if DEBUG
    nonisolated(unsafe) static var removedForTest = 0
    nonisolated(unsafe) static var removedWhileAttachedForTest = 0
    #endif
}

/// Gemeinsamer Lebensdauer-Handle einer Plugin-Instanz. Auf Main anlegen;
/// danach von jedem Thread haltbar. Zugriff auf den Knoten nur, solange der
/// Handle gehalten wird.
final class PluginHandle: @unchecked Sendable {   // `entry` unveränderlich; lebt, solange der Handle lebt
    let id: UInt64
    private let entry: Unmanaged<PluginRegistry.Entry>

    init(_ node: AVAudioUnit) {
        (id, entry) = PluginRegistry.add(node)
    }

    /// Nativer Knoten (nicht außerhalb des Handles speichern).
    var node: AVAudioUnit { entry.takeUnretainedValue().node }

    /// Native Beigabe an den Eintrag binden (lebt bis zur Entfernung auf
    /// Main), z. B. den MIDI-Block. Nur auf Main, vor der Weitergabe.
    func keep(_ object: AnyObject) {
        precondition(Thread.isMainThread)
        entry.takeUnretainedValue().extras.append(object)
    }

    deinit {
        let id = self.id
        if Thread.isMainThread { PluginRegistry.remove(id) }
        else { DispatchQueue.main.async { PluginRegistry.remove(id) } }
    }
}
