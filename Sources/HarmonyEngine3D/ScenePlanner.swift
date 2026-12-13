import Foundation
import HarmonyTime

// MARK: – ScenePlanner (R8-2c)
//
// Setzt die Szenen-Noten auf CH0 (Akkorde) und CH1 (Bass) auf das Raster.
// Raster `off`: reiner Durchreicher zum Notenbuch im Aufrufer-Thread — das
// heutige Verhalten, unverändert.
//
// Mit Raster:
//   – Die Szene meldet nur Absichten (an/aus); der Planer führt je Kanal den
//     gewünschten Zustand (`desired`) und den geplanten/klingenden
//     (`committed`, mit Zielzeitpunkt).
//   – Ein Taktgeber (`tick`, alle 5 ms auf eigener Queue) bildet daraus
//     Aufträge. *Wechsel* (es kommen Töne hinzu oder werden neu
//     angeschlagen): erst kurz vor dem nächsten Rasterpunkt (`lookahead`)
//     als ein Schnitt im Notenbuch — altes Off und neues On am selben Ziel.
//     Was bis dahin mehrfach wechselte (A→B→C), ergibt nur den letzten Stand.
//     *Verlassen* (nur Töne fallen weg und seit `leaveGrace` kommt nichts
//     hinzu — die Szene meldet einen Wechsel als Off und On in getrennten
//     Aufrufen): sofort; ein noch nicht begonnener Ton zu seinem Ziel.
//     Gebucht wird höchstens `lookahead` vor dem frühesten erreichbaren
//     Sample. Ein gebuchtes Ziel wird nicht nachträglich ersetzt: was nach
//     der Buchung kommt, gilt für den nächsten Rasterpunkt.
//   – Neuanschlag geht vor Mindestdauer: schlägt eine andere Quelle (oder
//     der nächste Wechsel) dieselbe Taste an, endet der Anschlag dort.
//   – Ausschalten / Uhrverlust: noch nicht gebuchte Absichten sofort;
//     schon gebuchte Termine (≤ Vorlauf entfernt) bleiben gültig, ihre
//     Mindestdauer gilt.
//   – Kurzer Durchflug (an und wieder aus vor dem Rasterpunkt, nichts
//     danach): klingt am Rasterpunkt mit der Mindestdauer
//     `max(1/16 Note, minHold)` — die Ausführenden (Synth, MIDI-Sender)
//     sichern sie ab dem tatsächlich ausgeführten On. Wurde er durch einen
//     anderen Akkord ersetzt, entfällt er.
//   – Ohne gültige Uhr: sofort (gezählt).
//   – Neue Epoche (Zeitbruch): Geplantes der alten Zeitbasis verwirft der
//     Synth; der Planer bucht alles weiter Gewünschte neu (Neuanschlag am
//     nächsten Rasterpunkt), das Buch schließt die alten Anschläge.
//   – Panic: der Planer sieht `panicCount` des Notenbuchs und vergisst alles
//     davor Gewünschte; JEDE Buchung (auch sofort) trägt den Stand und wird
//     vom Buch unter dessen Lock abgelehnt, wenn inzwischen ein Panic kam.
//   – Raster aus: Ausstehendes sofort ausführen, danach Durchreicher.
//   – Transport: BPM-Wert, Beat 0 beim Einschalten (bzw. beim ersten Takt
//     einer neuen Epoche). Tempowechsel ab dem frühesten erreichbaren Sample
//     ohne Sprung der Beatposition (`TempoMap.setTempo`); Raster- und
//     Taktwechsel behalten die Beatachse.
//
// Threads: `noteOn/noteOff` aus dem Szenen-Thread, `tick` auf der eigenen
// Queue, `setConfig` von Main — alles unter `lock`. Lock-Reihenfolge:
// Planer → Notenbuch → Ausgang (das Buch ruft nie zurück).
// CH2 (Melodie) und CH3 gehen weiter direkt ans Buch.

/// Empfänger der MIDI-Clock des Transports (Echtzeit-Bytes 0xFA/0xF8/0xFC
/// zur Hostzeit). Wird unter dem Planer-Lock gerufen; darf nicht zurückrufen.
protocol TransportClockOut: AnyObject {
    func transportClock(_ byte: UInt8, atHostTicks: UInt64)
    /// Wartendes entwerten, Stopp als letzten Transportbefehl senden.
    func transportStop()
}

final class ScenePlanner: @unchecked Sendable {

    struct Config: Equatable, Sendable {
        var grid: QuantizeGrid = .off
        var bpm: Double = 120
        var meter = Meter()
        /// Wechsel werden höchstens so lange vor dem frühesten erreichbaren
        /// Sample (Blockanfang + 2 Blöcke) gebucht.
        var lookaheadSeconds: Double = 0.012
        /// So lange nach einem Off ohne neues On gilt es als Verlassen.
        var leaveGraceSeconds: Double = 0.025
        var minHoldSeconds: Double = 0.12
    }

    struct Stats: Equatable, Sendable {
        var commits = 0
        var flythroughs = 0
        var leavings = 0
        var immediateFallbacks = 0
        var rejectedAfterPanic = 0
        var skippedClockPulses = 0
    }

    static let quantizedChannels: Set<Int> = [0, 1]

    private struct Lane {
        var desired: [UInt8: UInt8] = [:]          // Ton → Velocity
        var committed: [UInt8: PlanInstant?] = [:] // Ton → Ziel (nil: sofort begonnen)
        var touched: Set<UInt8> = []               // On-Absichten seit dem letzten Auftrag
        var lastActivation: [(note: UInt8, velocity: UInt8)] = []
        var dirty = false
        var lastOffNanos: UInt64 = 0
        /// Zuletzt gebuchtes Ziel; ein gebuchtes Ziel wird nicht nachträglich
        /// ersetzt — Späteres gilt für den nächsten Rasterpunkt.
        var lastBooked: PlanInstant?
    }

    private let lock = NSLock()
    private let ledger: NoteLedger
    private let owner = NoteOwner(.scene)
    private var clock: PlanClock?
    private var config = Config()
    private var lanes: [Int: Lane] = [0: Lane(), 1: Lane()]
    private var origin: (sample: Int64, epoch: Int64)?
    /// Tempokarte relativ zum Ursprung; ein Tempowechsel setzt ab dem
    /// frühesten erreichbaren Sample an — Beatposition stetig (R8-2).
    private var tempoMap: TempoMap?
    private var appliedBPM: Double = 0
    /// MIDI-Clock (R8-2): 24 Impulse je Viertel, geplant bis zum Vorlauf.
    private weak var clockOut: TransportClockOut?
    /// Externe Clock (folgen): Tempo, solange gültig; jeder externe Start
    /// setzt Beat 0 (Phase). nil = eigenes Tempo.
    private weak var external: ExternalTempoSource?
    private var appliedPhase = 0
    private let hostNowSeconds: () -> Double
    private var nextClockPulse: Int64 = 0          // Index in 1/24 Beat seit Ursprung
    private var clockRunning = false
    private var lastClockSample: Int64 = .min
    private var transportShutDown = false
    /// Größte gesehene Blockgröße der Uhr (Fenster und Clock-Horizont).
    private var maxStep: Int64 = 0
    /// Bis so spät wird ein Clock-Puls mindestens noch nachgereicht.
    static let clockCatchUpSeconds = 0.05
    private var epochSeen: Int64?
    private var panicMark: Int
    private var stats = Stats()
    private let queue = DispatchQueue(label: "he3d.scene.planner", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private let runsTimer: Bool
    private let uptime: () -> UInt64

    /// `runsTimer = false`: Tests rufen `tick()` selbst; `uptime` (ns) nur
    /// für Tests austauschbar.
    init(ledger: NoteLedger, clock: PlanClock?, runsTimer: Bool = true,
         uptime: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         hostNowSeconds: @escaping () -> Double = { HostTime.seconds(fromTicks: HostTime.now()) }) {
        self.hostNowSeconds = hostNowSeconds
        self.ledger = ledger
        self.clock = clock
        self.runsTimer = runsTimer
        self.uptime = uptime
        panicMark = ledger.panicCount
    }

    deinit { timer?.cancel() }

    var statistics: Stats { lock.lock(); defer { lock.unlock() }; return stats }
    var currentConfig: Config { lock.lock(); defer { lock.unlock() }; return config }

    /// Einer externen Clock folgen (nil = aus). Ohne gültige Clock gilt
    /// das eingestellte Tempo. Ein schon zurückliegender Start wird nicht
    /// nachträglich übernommen, erst der nächste.
    func setExternalTempo(_ source: ExternalTempoSource?) {
        lock.lock(); defer { lock.unlock() }
        external = source
        appliedPhase = source?.state(nowSeconds: hostNowSeconds()).phaseGeneration ?? 0
    }

    /// MIDI-Clock senden (nil = aus). Beginnt mit Start am nächsten Beat 0
    /// bzw. läuft mit dem Transport weiter.
    func setClockOut(_ out: TransportClockOut?) {
        lock.lock(); defer { lock.unlock() }
        if out == nil, clockRunning { stopClockLocked() }
        clockOut = transportShutDown ? nil : out
    }

    /// Uhrentausch zählt als Zeitbruch (Neubuchung, neuer Ursprung).
    func setClock(_ c: PlanClock?) {
        lock.lock(); defer { lock.unlock() }
        clock = c
        origin = nil
        epochSeen = nil
        for ch in lanes.keys { lanes[ch]!.lastBooked = nil }    // neue Uhr: alte Ziele gelten nicht
        maxStep = 0
        rebookAfterTimeBreakLocked()
    }

    func setConfig(_ c: Config) {
        lock.lock()
        let wasOn = config.grid != .off
        if wasOn && c.grid == .off { flushImmediateLocked() }
        // Einschalten: frischer Stand. Vorher direkt Gehaltenes löst noteOff
        // weiter direkt (nicht über den Planer angeschlagen).
        // Einschalten: was die Szene schon hält, übernimmt der Planer als
        // begonnen — der nächste Wechsel wird dann als Ganzes geplant.
        if !wasOn && c.grid != .off {
            // Bestand und Panic-Stand aus demselben Schnitt des Buchs.
            let held = ledger.heldKeysAndPanicCount(owner)
            panicMark = held.panics
            for ch in lanes.keys {
                var lane = Lane()
                for key in held.keys where key.channel == ch {
                    lane.committed[key.note] = .some(nil)
                    lane.desired[key.note] = 100
                }
                lanes[ch] = lane
            }
        }
        // Ursprung nur beim Einschalten neu (Beat 0); Tempo-, Raster- und
        // Taktwechsel laufen auf derselben Beatachse weiter.
        if !wasOn && c.grid != .off { origin = nil }
        if wasOn && c.grid == .off && clockRunning { stopClockLocked() }
        config = c
        let isOn = c.grid != .off
        lock.unlock()
        if runsTimer && isOn != wasOn { isOn ? startTimer() : stopTimer() }
    }

    // MARK: Absichten der Szene

    func noteOn(channel: Int, notes: [UInt8], velocity: UInt8) {
        lock.lock(); defer { lock.unlock() }
        guard quantizes(channel) else {
            ledger.change(owner, channel: channel, releasing: [], starting: notes.map { ($0, velocity) }, at: nil)
            return
        }
        syncPanicLocked()
        var lane = lanes[channel]!
        for n in notes { lane.desired[n] = velocity; lane.touched.insert(n) }
        lane.lastActivation = notes.map { ($0, velocity) }
        lane.dirty = true
        lanes[channel] = lane
    }

    func noteOff(channel: Int, notes: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        guard quantizes(channel) else {
            ledger.change(owner, channel: channel, releasing: notes, starting: [], at: nil)
            return
        }
        syncPanicLocked()
        var lane = lanes[channel]!
        for n in notes {
            if lane.desired.removeValue(forKey: n) != nil {
                lane.dirty = true
                lane.lastOffNanos = uptime()
            } else if lane.committed[n] == nil {
                // Nie über den Planer angeschlagen (z. B. vor dem Einschalten
                // des Rasters): direkt lösen — harmlos, wenn nichts gehalten.
                ledger.change(owner, channel: channel, releasing: [n], starting: [], at: nil,
                              expectedPanics: panicMark)
            }
        }
        lanes[channel] = lane
    }

    // MARK: Taktgeber

    func tick() {
        lock.lock(); defer { lock.unlock() }
        guard config.grid != .off else { return }
        syncPanicLocked()
        guard let now = clock?.now() else {
            if lanes.values.contains(where: { $0.dirty }) { stats.immediateFallbacks += 1 }
            flushImmediateLocked()
            return
        }
        if let e = epochSeen, e != now.epoch { rebookAfterTimeBreakLocked() }
        epochSeen = now.epoch
        maxStep = max(maxStep, now.step)
        // Tempo und Phase der externen Clock aus EINEM Schnitt (Codex 05d544e).
        let ext = external?.state(nowSeconds: hostNowSeconds())
        let bpm = min(TempoMap.bpmRange.upperBound,
                      max(TempoMap.bpmRange.lowerBound, ext?.bpm ?? config.bpm))
        // Externer Start: Beat 0 = erster Impuls danach (über die Hostbrücke).
        if let gen = ext?.phaseGeneration, let host = ext?.phaseHostSeconds,
           gen != appliedPhase, let bridge = now.bridge {
            appliedPhase = gen
            origin = (bridge.sample(atHostSeconds: host), now.epoch)
            tempoMap = TempoMap(sampleRate: now.sampleRate, bpm: bpm)
            appliedBPM = bpm
            nextClockPulse = 0
            lastClockSample = .min
            if clockRunning { stopClockLocked() }
            for ch in lanes.keys { lanes[ch]!.lastBooked = nil }
        }
        if origin == nil || origin!.epoch != now.epoch {
            origin = (now.earliest, now.epoch)
            tempoMap = TempoMap(sampleRate: now.sampleRate, bpm: bpm)
            appliedBPM = bpm
            nextClockPulse = 0
            lastClockSample = .min
            if clockRunning { stopClockLocked() }
        } else if bpm != appliedBPM {
            // Hinter alles schon Verbindliche legen (gebuchte Ziele, geplante
            // Clock-Pulse): deren musikalische Position bleibt, kein Rasterpunkt
            // wird doppelt belegt (Codex 7c7c7f8).
            var at = now.earliest
            for lane in lanes.values { if let b = lane.lastBooked, b.epoch == now.epoch { at = max(at, b.sample) } }
            if lastClockSample != .min { at = max(at, lastClockSample) }
            tempoMap?.setTempo(bpm, atSample: at - origin!.sample)
            appliedBPM = bpm
        }
        let target = targetLocked(now)
        scheduleClockLocked(now)
        let hold = max(60 / max(bpm, 1) * 0.25, config.minHoldSeconds)
        // Fenster = Vorlauf + Sprung der Uhr je Abfrage (Blockgröße), sonst
        // überspringt eine blockweise Uhr Rasterpunkte (Codex 6e8fe6c).
        let window = Int64(config.lookaheadSeconds * now.sampleRate) + max(now.step, maxStep)
        for ch in Self.quantizedChannels.sorted() {
            var lane = lanes[ch]!
            process(&lane, channel: ch, now: now, target: target, window: window, hold: hold)
            lanes[ch] = lane
        }
    }

    /// Quellwechsel (R8-3d): das Notenbuch hat den Kanal gelöst — Gebuchtes
    /// vergessen, Absicht behalten; sobald der Kanal frei ist, bucht der
    /// nächste Schritt die aktuelle Absicht neu (auf der neuen Quelle).
    /// Globaler Panic-Stand bleibt unberührt (andere Lane läuft weiter).
    func channelReleased(_ channel: Int) {
        lock.lock(); defer { lock.unlock() }
        guard var lane = lanes[channel] else { return }
        lane.committed.removeAll()
        lane.lastBooked = nil
        lane.dirty = true
        lanes[channel] = lane
    }

    /// Auf den Panic-Stand des Notenbuchs bringen (Projekt-Commit: unter
    /// geschlossener Startsperre, vor der Freigabe, R8-3c).
    func syncAfterPanic() {
        lock.lock(); defer { lock.unlock() }
        syncPanicLocked()
    }

    // MARK: Intern (nur unter lock)

    private func quantizes(_ channel: Int) -> Bool {
        config.grid != .off && Self.quantizedChannels.contains(channel)
    }

    private func syncPanicLocked() {
        let p = ledger.panicCount
        guard p != panicMark else { return }
        panicMark = p
        for ch in lanes.keys { lanes[ch] = Lane() }
    }

    /// Clock-Impulse bis zum Vorlauf planen: Start (0xFA) vor dem ersten
    /// Impuls am Ursprung, danach 0xF8 je 1/24 Beat entlang der Tempokarte.
    /// Ohne Hostbrücke (Offline) nichts.
    private func scheduleClockLocked(_ now: PlanNow) {
        guard let out = clockOut, let map = tempoMap, let o = origin?.sample, now.bridge != nil else { return }
        // Wie das Buchungsfenster: Vorlauf + Blocksprung der Uhr, sonst fallen
        // bei großen Blöcken Pulse durch (Codex 48c01db).
        // Größter gesehener Block zählt (wechselnde Blockgrößen).
        let horizon = now.earliest + Int64(config.lookaheadSeconds * now.sampleRate) + max(now.step, maxStep) - o
        // Nie Historie nachholen: liegt der nächste Puls mehr als die
        // Toleranz vor dem frühesten erreichbaren Sample (später Start,
        // Tick-Pause), auf den ersten erreichbaren Puls springen. Innerhalb
        // der Toleranz (unvorhergesehener Blocksprung) wird er verspätet
        // gesendet statt ausgelassen — ein Puls fehlt nie, er wackelt höchstens.
        // `earliest` springt je Abfrage höchstens um zwei Blöcke (Ende des
        // laufenden + Länge des neuen), daher mindestens 2 · größter Block.
        // Nur für eine schon laufende Clock: ein neuer Sendelauf beginnt am
        // ersten erreichbaren Puls (sonst gingen FA und alte F8 gebündelt
        // raus). Verspätete Pulse einer laufenden Clock gehen gebündelt raus
        // (der Sender stempelt beim Senden) — bewusst: die Pulszahl und damit
        // die Position beim Empfänger bleibt richtig, nur der Abstand wackelt.
        let tolerance = clockRunning
            ? max(Int64(Self.clockCatchUpSeconds * now.sampleRate), 2 * max(now.step, maxStep)) : 0
        let reachable = Int64((map.beat(atSample: now.earliest - tolerance - o) * 24 - 1e-9).rounded(.up))
        if nextClockPulse < reachable {
            if clockRunning { stats.skippedClockPulses += Int(reachable - nextClockPulse) }
            nextClockPulse = max(0, reachable)
        }
        while true {
            let s = Int64(map.sample(atBeat: Double(nextClockPulse) / 24).rounded())
            guard s <= horizon else { break }
            let ticks = now.instant(atSample: o + s).hostTicks
            if !clockRunning {
                out.transportClock(0xFA, atHostTicks: ticks)
                clockRunning = true
            }
            out.transportClock(0xF8, atHostTicks: ticks)
            lastClockSample = o + s
            nextClockPulse += 1
        }
    }

    private func stopClockLocked() {
        clockRunning = false
        clockOut?.transportStop()
    }

    /// App-Ende: Transport stoppen (Clock-Empfänger halten an).
    func shutdownTransport() {
        lock.lock(); defer { lock.unlock() }
        if clockRunning { stopClockLocked() }
        clockOut = nil
        transportShutDown = true                 // endgültig: kein späterer Tick startet neu
    }

    private func targetLocked(_ now: PlanNow) -> Int64 {
        let o = origin!.sample
        return o + Quantizer.target(earliest: now.earliest - o, grid: config.grid, meter: config.meter, map: tempoMap!)
    }

    private func process(_ lane: inout Lane, channel: Int, now: PlanNow, target: Int64,
                         window: Int64, hold: Double) {
        let additions = lane.desired.keys.filter { lane.committed[$0] == nil }
        let retrigger = lane.touched.filter { lane.desired[$0] != nil && lane.committed[$0] != nil }

        // Verlassen: nur Töne fallen weg und die Gnadenfrist ist um — sofort
        // (bzw. zum eigenen Ziel, nie davor).
        let graceOver = uptime() &- lane.lastOffNanos >= UInt64(config.leaveGraceSeconds * 1e9)
        if additions.isEmpty && retrigger.isEmpty && graceOver {
            for n in lane.committed.keys.sorted() where lane.desired[n] == nil {
                var at: PlanInstant? = nil
                if let a = lane.committed[n]!, !now.hasStarted(a) { at = a }
                ledger.change(owner, channel: channel, releasing: [n], starting: [], at: at,
                              holdSeconds: hold, expectedPanics: panicMark)
                lane.committed.removeValue(forKey: n)
                stats.leavings += 1
            }
        }

        guard lane.dirty, target - now.earliest <= window else { return }
        if let b = lane.lastBooked, b.epoch == now.epoch, target <= b.sample { return }   // Ziel schon gebucht
        // Ohne neue Töne (nur Lösen oder Durchflug) erst nach der Gnadenfrist —
        // vielleicht folgt das On des Wechsels noch.
        if additions.isEmpty && retrigger.isEmpty && !graceOver { return }

        // Wechsel am Rasterpunkt.
        let starting = (additions + retrigger).sorted()
        let releasing = (lane.committed.keys.filter { lane.desired[$0] == nil } + retrigger).sorted()
        var fly: [(note: UInt8, velocity: UInt8)] = []
        if starting.isEmpty {
            fly = lane.lastActivation.filter { lane.desired[$0.note] == nil && lane.committed[$0.note] == nil }
        }
        defer {
            lane.touched.removeAll()
            lane.lastActivation.removeAll()
            lane.dirty = false
        }
        guard !(starting.isEmpty && fly.isEmpty && releasing.isEmpty) else { return }
        let at = now.instant(atSample: target)
        let ok = ledger.change(owner, channel: channel, releasing: releasing,
                                        starting: starting.map { ($0, lane.desired[$0]!) } + fly,
                                        releasingAfter: fly.map(\.note),
                                        at: at, holdSeconds: hold, expectedPanics: panicMark)
        guard ok else {
            stats.rejectedAfterPanic += 1
            return
        }
        for n in releasing { lane.committed.removeValue(forKey: n) }
        for n in starting { lane.committed[n] = .some(at) }
        lane.lastBooked = at
        stats.commits += 1
        if !fly.isEmpty { stats.flythroughs += 1 }
    }

    /// Ohne Uhr bzw. beim Ausschalten: Ausstehendes sofort — ein Schnitt je
    /// Kanal, vom Buch abgelehnt, wenn seit dem Abgleich ein Panic kam.
    private func flushImmediateLocked() {
        syncPanicLocked()
        for ch in Self.quantizedChannels.sorted() {
            var lane = lanes[ch]!
            let retrigger = lane.touched.filter { lane.desired[$0] != nil && lane.committed[$0] != nil }
            let releasing = (lane.committed.keys.filter { lane.desired[$0] == nil } + retrigger).sorted()
            let starting = (lane.desired.keys.filter { lane.committed[$0] == nil } + retrigger).sorted()
            if !(releasing.isEmpty && starting.isEmpty) {
                let ok = ledger.change(owner, channel: ch, releasing: releasing,
                                       starting: starting.map { ($0, lane.desired[$0]!) },
                                       at: nil, expectedPanics: panicMark)
                if ok {
                    for n in releasing { lane.committed.removeValue(forKey: n) }
                    for n in starting { lane.committed[n] = .some(nil) }
                } else {
                    stats.rejectedAfterPanic += 1
                }
            }
            lane.touched.removeAll()
            lane.lastActivation.removeAll()
            lane.dirty = false
            lanes[ch] = lane
        }
        syncPanicLocked()
    }

    /// Zeitbruch: alles weiter Gewünschte am nächsten Rasterpunkt neu
    /// anschlagen (der Synth hat Geplantes der alten Epoche verworfen).
    private func rebookAfterTimeBreakLocked() {
        for ch in Self.quantizedChannels.sorted() {
            var lane = lanes[ch]!
            for n in lane.committed.keys where lane.desired[n] != nil {
                lane.touched.insert(n)
                lane.committed[n] = .some(nil)
                lane.dirty = true
            }
            lanes[ch] = lane
        }
    }

    private func startTimer() {
        queue.async { [self] in
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .microseconds(500))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    private func stopTimer() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }
}
