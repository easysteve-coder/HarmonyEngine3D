import Foundation
import simd
import HarmonyShared

// MARK: – RenderCommand
//
// Atomarer Wert-Typ für Render-relevante Änderungen, die Main-/UI-/Combine-
// Code an den Renderthread übergibt (Runde 025 / E-05). Ersetzt lose
// Pending-Bool-/Tuple-Gruppen in HarmonyScene.swift (vormals pendingReload,
// pendingLightingUpdate, pendingNetwork/pendingNetworkIsCurated/
// pendingNetworkFilename, pendingEdgeRebuild, pendingVisibility,
// pendingCameraReset) — jeder Command trägt seinen vollständigen Wert
// selbst, statt sich auf mehrere getrennt gesetzte Felder zu verlassen, die
// theoretisch "zerrissen" (inkonsistent) gelesen werden könnten. Reine
// Trigger ohne Nutzdaten (reload/lightingUpdate/edgeRebuild/
// visibilityRebuild) bleiben payload-lose Cases — sie hatten nie ein
// Mehrfeld-Inkonsistenzproblem, nur ein Thread-Safety-Problem, das die
// gelockte RenderCommandQueue unten löst.

enum RenderCommand {
    /// `index`: Netz der Definitionsliste, das die Szene danach als gezeigt
    /// bestätigt; `nil` = Ersatz/unbekannt (nicht speicherbar).
    case switchNetwork(ChordNetwork, isCurated: Bool, filename: String, index: Int? = nil)
    case reload
    case lightingUpdate
    case edgeRebuild
    case visibilityRebuild
    case cameraReset(simd_float3)
    /// L1/R1 am Controller: Melodie-Preset um `delta` weiter (R8-0a). Kommt
    /// von Main; `interactionRuntime` gehört allein dem Render-Thread.
    case melodyPresetStep(Int)
}

// MARK: – RenderCommandQueue
//
// Kleine, lockgeschützte FIFO-Inbox für RenderCommand-Werte. enqueue(_:) ist
// von jedem Thread sicher aufrufbar — sowohl von Main-Thread-Combine-Sinks
// als auch von Render-Thread-internen Kaskaden (z. B. reloadAllChunks() löst
// .visibilityRebuild aus). drain() liefert alle seit dem letzten Aufruf
// angesammelten Commands FIFO-geordnet und leert die Queue atomar in einem
// Schritt — "vollständig oder gar nicht" statt einzelner, für sich genommen
// unsynchronisierter Flag-Lese-/Schreibzugriffe.

final class RenderCommandQueue {
    private var commands: [RenderCommand] = []
    private let lock = NSLock()

    func enqueue(_ command: RenderCommand) {
        lock.lock()
        commands.append(command)
        lock.unlock()
    }

    func drain() -> [RenderCommand] {
        lock.lock()
        let drained = commands
        commands.removeAll()
        lock.unlock()
        return drained
    }
}

// MARK: – RenderCommandPhase / RenderCommandSchedule
//
// R8-0a (Codex-Befund 21.11.2026): Früher drainte jede der drei Frame-Phasen
// die gemeinsame Main-Inbox und stellte nicht fällige Befehle HINTEN wieder
// ein. Ein zwischen Drain und Wiedereinstellen von Main eingereihter Befehl
// überholte so einen älteren (L1/R1 oder zwei Netzwechsel vertauscht).
//
// Jetzt gilt:
//   - Die Inbox (`RenderCommandQueue`) wird genau einmal pro Frame in
//     `HarmonyScene.beginFrame()` abgeholt — VOR dem Lesen der
//     Einstellungskopie, damit jeder abgeholte Befehl mit einer Kopie läuft,
//     die mindestens so neu ist wie seine Einreihung.
//   - Innerhalb des Frames arbeitet die Szene nur mit dieser render-lokalen,
//     geordneten Liste. Nicht fällige Befehle behalten ihren Platz, Befehle
//     aus Kaskaden (z. B. reload → visibilityRebuild) kommen hinten dazu.

enum RenderCommandPhase { case top, postChunks, end }

extension RenderCommand {
    /// Phase, in der der Befehl angewendet wird (Begründung bei drainRenderCommands).
    var phase: RenderCommandPhase {
        switch self {
        case .switchNetwork, .reload, .lightingUpdate, .cameraReset, .melodyPresetStep: return .top
        case .edgeRebuild:       return .postChunks
        case .visibilityRebuild: return .end
        }
    }
}

/// Render-lokale, geordnete Befehlsliste eines Frames. Nicht thread-sicher —
/// gehört allein dem Render-Thread (bzw. dem Aufbau vor dem ersten Frame).
struct RenderCommandSchedule {
    private(set) var pending: [RenderCommand] = []

    mutating func admit(_ commands: [RenderCommand]) {
        pending.append(contentsOf: commands)
    }

    /// Entnimmt alle für `phase` fälligen Befehle in Reihenfolge; die übrigen
    /// behalten ihre relative Reihenfolge und ihren Platz vor später
    /// zugelassenen Befehlen.
    mutating func take(phase: RenderCommandPhase) -> [RenderCommand] {
        var due: [RenderCommand] = []
        var rest: [RenderCommand] = []
        for command in pending {
            if command.phase == phase { due.append(command) } else { rest.append(command) }
        }
        pending = rest
        return due
    }
}
