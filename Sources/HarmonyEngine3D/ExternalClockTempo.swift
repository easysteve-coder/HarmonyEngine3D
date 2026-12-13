import Foundation
import HarmonyTime

// MARK: – ExternalClockTempo (R8-2)
//
// Tempo aus einer eingehenden MIDI-Clock (24 Impulse je Viertel) für den
// Rasterplaner. Der CoreMIDI-Thread meldet Echtzeit-Bytes mit Hostzeit
// (`receive`), der Planer fragt im Takt `bpm(nowSeconds:)` ab.
//
//   – Tempo gilt, solange die Clock nicht verloren ist (`ClockFollower`:
//     zwei Beats ohne Impuls) — auch ohne vorheriges Start (viele Geräte
//     senden Clock im Stillstand weiter).
//   – Eine Quelle: der Schätzer bindet sich an die erste Quelle (Weg +
//     Verbindungsmarke) und wechselt erst, wenn deren Clock verloren ist
//     (dann Neubeginn). Zwei gleichzeitige Clocks mischen sich so nie.
//   – Stopp (FC) und Verlust: das eigene Tempo gilt wieder; das Raster
//     läuft weiter (das Instrument spielt weiter, festgelegt 22.11.).
//   – Gerundet auf 0,1 BPM: Messrauschen erzeugt so keine Tempowechsel je
//     Takt des Planers.
//   – Phase: nach einem Start ist der erste Impuls Beat 0 (MIDI 1.0).
//     Veröffentlicht wird sie erst zusammen mit der ersten belastbaren
//     Tempo-Schätzung (Beat 0 bleibt auf dem ersten Impuls verankert), damit
//     die Karte ab Beat 0 nie mit lokalem Tempo läuft. Generation: der
//     Planer übernimmt jeden Start genau einmal. Stopp, Quellenwechsel und
//     eine Lücke (Verlust) löschen die Phase; nur ein neues Start setzt sie. Continue ändert die Phase
//     nicht (Song Position wird nicht ausgewertet).
//
// Threads: `receive` (CoreMIDI) und `bpm` (Planer-Queue) unter `lock`;
// ruft nichts anderes auf.

/// Quelle für externes Tempo und externe Phase (Planer).
/// Tempo und Startphase aus einem Schnitt: `phase` nur, solange die Clock
/// läuft und ein belastbares Tempo hat (Stopp/Verlust entwertet auch eine
/// noch nicht übernommene Phase).
struct ExternalClockState: Equatable {
    var bpm: Double?
    var phaseGeneration: Int?
    var phaseHostSeconds: Double?
}

protocol ExternalTempoSource: AnyObject {
    func state(nowSeconds: Double) -> ExternalClockState
}

final class ExternalClockTempo: ExternalTempoSource, @unchecked Sendable {
    private let lock = NSLock()
    private var follower = ClockFollower()
    private var awaitingFirstTick = false
    private var pendingBeatZero: Double?
    private var phaseCounter = 0          // läuft über Entwertungen hinweg weiter
    private var startPhase: (generation: Int, hostSeconds: Double)?
    private var source: UInt64?
    private var running = true

    func receive(_ status: UInt8, atHostSeconds t: Double, source src: UInt64 = 0) {
        lock.lock(); defer { lock.unlock() }
        if source != src {
            guard source == nil || follower.isLost(at: t) else { return }   // fremde Clock: ignorieren
            source = src
            follower = ClockFollower()
            awaitingFirstTick = false
            pendingBeatZero = nil
            startPhase = nil                     // Phase gehört zur alten Quelle
            running = true                       // neue Quelle: läuft, bis sie FC sendet
        }
        switch status {
        case 0xF8:
            // Lücke: alter Start gilt nicht mehr — veröffentlicht oder nur
            // vorgemerkt. Ein frisches FA (awaitingFirstTick) bleibt gültig.
            if follower.isLost(at: t) { startPhase = nil; pendingBeatZero = nil }
            follower.tick(at: t)
            if awaitingFirstTick {
                awaitingFirstTick = false
                pendingBeatZero = t
            }
            if let zero = pendingBeatZero, follower.bpm != nil {
                pendingBeatZero = nil
                phaseCounter += 1
                startPhase = (phaseCounter, zero)
            }
        case 0xFA:
            follower.start(at: t)
            awaitingFirstTick = true
            pendingBeatZero = nil
            running = true
        case 0xFB: follower.continuePlayback(at: t); running = true
        case 0xFC:
            follower.stop(at: t); running = false
            awaitingFirstTick = false; pendingBeatZero = nil
            startPhase = nil                     // Continue verankert nicht neu
        default:   break
        }
    }

    func state(nowSeconds: Double) -> ExternalClockState {
        lock.lock(); defer { lock.unlock() }
        guard let b = bpmLocked(nowSeconds) else { return ExternalClockState() }
        return ExternalClockState(bpm: b, phaseGeneration: startPhase?.generation,
                                  phaseHostSeconds: startPhase?.hostSeconds)
    }

    /// Einzelabfragen (Tests, Anzeige) — der Planer nutzt `state`.
    func phase() -> (generation: Int, hostSeconds: Double)? {
        lock.lock(); defer { lock.unlock() }
        return startPhase
    }

    func bpm(nowSeconds: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return bpmLocked(nowSeconds)
    }

    private func bpmLocked(_ nowSeconds: Double) -> Double? {
        guard running, !follower.isLost(at: nowSeconds), let b = follower.bpm else { return nil }
        return (b * 10).rounded() / 10
    }
}
