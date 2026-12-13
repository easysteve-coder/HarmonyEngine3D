import Foundation

// MARK: – Projekt-Übernahme (R8-3c)
//
// Ablauf beim Öffnen/Neu, ohne AppSettings (die Werte bringt der Aufrufer
// über `stage` mit):
//   1. Racks losgelöst vorbereiten (alte Welt läuft weiter); nur die jüngste
//      Anforderung (Generation) kommt weiter, überholte werden freigegeben.
//   2. Stufe: alte Welt still, Panic + Startsperre als ein Schnitt, Werte,
//      neue Welt bauen — nicht aktiv.
//   3. Steuerseite: Racks übernehmen (nach den Knotenwerten). Projekt-
//      semantik der Kette: nie eine alte Kette als Ergebnis.
//   4. Quellen des Dokuments herstellen (R8-3d; Instrument laden, Wechsel
//      hinter bestätigter Stille; Rückfall auf den Synth bei Ladefehler).
//   5. Erst danach: Planer auf Panic-Stand, Sperre lösen, aktivieren,
//      veröffentlichen.
// Ohne Bestätigung gibt nichts frei: der Wächter meldet nur (Codex 9cb306b
// P1). Bis dahin bleiben Sperre, Bedienung und Sichern zu; die späte
// Bestätigung schließt normal ab. Hängt die Steuerseite dauerhaft, bleibt
// das Instrument stumm (mit Meldung) statt durch eine ungeprüfte Kette zu
// spielen.

/// Steuerseite für die Rack-Übernahme (Produktion: `AudioEngine`).
protocol ProjectRackHost: AnyObject {
    func prepareRacks(_ specs: [[InsertChain.InsertSpec?]], deadline: TimeInterval,
                      completion: @escaping (AudioEngine.PreparedRacks) -> Void)
    func commitRacks(_ racks: AudioEngine.PreparedRacks, completion: @escaping ([InsertChain.Result?]) -> Void)
}

extension AudioEngine: ProjectRackHost {}

final class ProjectCommitFlow {

    private let ledger: NoteLedger
    private let planner: ScenePlanner
    private weak var host: ProjectRackHost?
    private let hasHost: Bool
    private weak var strips: ChannelStripModel?

    /// Jede Anforderung zählt hoch; nur die aktuelle darf übernehmen.
    private(set) var generation = 0
    /// Stufe → Graph-Bestätigung → Aktivierung läuft.
    private(set) var inFlight = false
    /// Angenommen, Racks werden noch vorbereitet (Codex 0173821 P2): auch
    /// dann kein Quellwechsel — sonst verschwände die Öffnung still.
    private(set) var preparing = false
    /// Vorbereitung oder Übernahme läuft (für den Quellwechsel-Ausschluss).
    var isBusy: Bool { inFlight || preparing }
    /// Nach dieser Dauer ohne Bestätigung: Meldung (keine Freigabe).
    var stallTimeout: TimeInterval = 20
    /// Wächter hat angeschlagen (Anzeige; Main).
    var onStalled: (() -> Void)?
    /// Nach jeder bestätigten Übernahme (Main).
    var onCommitted: (() -> Void)?
    /// Läuft ein Quellwechsel? (Main; R8-3d) — dann keine Übernahme.
    var sourceBusy: () -> Bool = { false }
    /// Quellen des Dokuments herstellen (R8-3d), nach den Racks und vor der
    /// Freigabe — der erste Ton der neuen Welt kommt aus der richtigen
    /// Quelle. Ohne Schritt bleiben Quellen Dokumentdaten.
    var applySources: ((_ sources: [ProjectDocument.InsertSlot?], _ done: @escaping () -> Void) -> Void)?

    init(ledger: NoteLedger, planner: ScenePlanner, host: ProjectRackHost?, strips: ChannelStripModel?) {
        self.ledger = ledger
        self.planner = planner
        self.host = host
        self.hasHost = host != nil
        self.strips = strips
    }

    /// Übernahme anfordern. `stage(panic)`: alte Welt still, `panic()`
    /// genau einmal, Werte übernehmen, neue Welt bauen (nicht aktivieren).
    /// `activate`: neue Welt aktiv. `publish`: Projekt-URL & Co. `false`:
    /// eine Übernahme läuft schon (nichts geändert).
    @discardableResult
    func begin(racks: [[ProjectDocument.InsertSlot?]],
               sources: [ProjectDocument.InsertSlot?] = ProjectDocument.emptySources,
               stage: @escaping (_ panic: () -> Void) -> WorldRuntime,
               activate: @escaping (WorldRuntime) -> Void,
               publish: @escaping () -> Void) -> Bool {
        precondition(Thread.isMainThread)
        guard !inFlight, !sourceBusy() else { return false }
        generation += 1
        let g = generation
        guard hasHost, let host else {
            // Ohne Audio-Host (MIDI-Ausgang): synchron, Racks bleiben
            // Dokumentdaten. Auch hier Panic + Sperre: CoreMIDI-Rückrufe
            // dürfen zwischen Panic und Aktivierung nichts anschlagen
            // (Codex 87bc683 P2).
            let new = stage(ledger.panicAndBlockStarts)
            strips?.setRacks(racks)
            applySources?(sources) {}                                    // ohne Host: nur Dokumentdaten (synchron)
            planner.syncAfterPanic()
            ledger.unblockStarts()
            activate(new)
            publish()
            onCommitted?()
            return true
        }
        preparing = true
        host.prepareRacks(ChannelStripModel.projectSpecs(racks), deadline: 5) { [weak self] prepared in
            guard let self, g == self.generation, !self.inFlight else {
                prepared.discard()                                       // überholt (ein neueres Öffnen meldet)
                return
            }
            self.preparing = false
            self.perform(g, racks: racks, sources: sources, prepared: prepared, stage: stage, activate: activate,
                         publish: publish)
        }
        return true
    }

    private func perform(_ g: Int, racks: [[ProjectDocument.InsertSlot?]], sources: [ProjectDocument.InsertSlot?],
                         prepared: AudioEngine.PreparedRacks,
                         stage: (_ panic: () -> Void) -> WorldRuntime,
                         activate: @escaping (WorldRuntime) -> Void, publish: @escaping () -> Void) {
        guard let host else { return prepared.discard() }
        inFlight = true
        let new = stage(ledger.panicAndBlockStarts)
        strips?.beginProjectCommit(racks)
        host.commitRacks(prepared) { [weak self] results in
            guard let self, self.inFlight, g == self.generation else { return }
            self.strips?.finishProjectCommit(results)
            let release = { [weak self] in
                guard let self, self.inFlight, g == self.generation else { return }
                self.planner.syncAfterPanic()                            // Sperre noch zu
                self.ledger.unblockStarts()
                self.strips?.endProjectCommit()
                activate(new)
                publish()
                self.inFlight = false
                self.onCommitted?()
            }
            if let applySources = self.applySources { applySources(sources, release) } else { release() }
        }
        let watchdog = Handoff { [weak self] in                         // läuft nur auf Main
            guard let self, self.inFlight, g == self.generation else { return }
            print("[Project] Keine Graph-Bestätigung nach \(Int(self.stallTimeout)) s – wartet weiter (Starts gesperrt)")
            self.strips?.markCommitStalled()
            self.onStalled?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + stallTimeout) { watchdog.value() }
    }
}
