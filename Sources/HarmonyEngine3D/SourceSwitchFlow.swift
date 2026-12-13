import Foundation

// MARK: – Quellwechsel-Ablauf auf Main (R8-3d)
//
// Vertrag `latest_codex.md` („Vertrag Quellwechsel nach Codex 075da8f“):
//   1. Kanal im Notenbuch sperren und alle Besitzer des Kanals lösen (ein
//      Schnitt; Offs an die noch gültige Quelle); Planer-Lane des Kanals
//      vergisst Gebuchtes, behält die Absicht.
//   2. Engine: Route ohne Quelle, Schnitt/Stille mit Quittung, Umbau hinter
//      bestätigter Stille, Route auf die neue Quelle; bei Rückkehr zum Synth
//      die Klangparameter vor der ersten Note.
//   3. Erst dann Kanal freigeben, Planer-Lane erneut anstoßen (aktuelle
//      Szenenabsicht klingt auf der neuen Quelle an), CH3 neu auswerten.
// Externe MIDI-Noten werden gelöst, nicht übernommen (neu anschlagen).
// Je Kanal höchstens ein Wechsel; nicht während einer Projekt-Übernahme
// (und umgekehrt, siehe `ProjectCommitFlow`).

/// Engine-Seite des Wechsels (Produktion: `AudioEngine`).
protocol SourceSwitchHost: AnyObject {
    func switchSource(channel: Int, to choice: AudioEngine.SourceChoice,
                      completion: @escaping (InsertChain.Result?) -> Void)
    /// Kanal stumm halten bis zum nächsten Quellwechsel; `done` auf Main,
    /// wenn die Rampe zu ist (angefordert auf der Steuerseite).
    func muteChannel(_ channel: Int, done: @escaping () -> Void)
}

extension AudioEngine: SourceSwitchHost {}

final class SourceSwitchFlow {

    private let ledger: NoteLedger
    private let planner: ScenePlanner
    private weak var host: SourceSwitchHost?
    /// Kanäle mit laufendem Wechsel (Main).
    private(set) var inFlight = Set<Int>()
    /// Projekt-Übernahme läuft? (Main; gesetzt von der App)
    var projectBusy: () -> Bool = { false }
    /// CH3 neu auswerten (Gamepad-Stick), nach der Freigabe (Main).
    var restartChordTone: () -> Void = {}

    init(ledger: NoteLedger, planner: ScenePlanner, host: SourceSwitchHost?) {
        self.ledger = ledger
        self.planner = planner
        self.host = host
    }

    var anyInFlight: Bool { !inFlight.isEmpty }

    /// `false`: nicht begonnen (Wechsel auf diesem Kanal läuft, Projekt-
    /// Übernahme läuft oder kein Host). `completion` auf Main nach der
    /// Freigabe, mit dem verbundenen Stand (nil = überholt/kein Kanalzug).
    @discardableResult
    func switchSource(channel c: Int, to choice: AudioEngine.SourceChoice,
                      completion: @escaping (InsertChain.Result?) -> Void = { _ in }) -> Bool {
        precondition(Thread.isMainThread)
        guard let host, !inFlight.contains(c), !projectBusy() else { return false }
        inFlight.insert(c)
        ledger.blockChannelAndRelease(c)
        planner.channelReleased(c)
        host.switchSource(channel: c, to: choice) { [weak self] result in
            guard let self else { return }
            self.ledger.unblockChannel(c)
            self.planner.channelReleased(c)                              // Absicht neu buchen
            self.inFlight.remove(c)
            if c == 3 { self.restartChordTone() }
            completion(result)
        }
        return true
    }
}
