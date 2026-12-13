import AVFoundation
import AudioToolbox
import Foundation
import HarmonyAtomics

// MARK: – Instrument-AU als Notenquelle (R8-3d)
//
// Eine Bindung = eine AU-Instanz + eigener Notenring + eigener Zeitkern
// (exakter Modus) + MIDI-Senke. Vertrag `latest_codex.md`, „Vertrag
// Quellwechsel nach Codex 075da8f“:
//   – Nur die `commandQueue` schreibt in den Ring (wie beim Synth).
//   – Der Pre-Render-Beobachter am Instrument (Bus 0) führt den Zeitkern
//     aus und übergibt die Ereignisse des laufenden Blocks per
//     `scheduleMIDIEventBlock(AUEventSampleTimeImmediate + Offset)`.
//   – Schnitt: Offs je tatsächlich gesendetem On + CC 123; quittiert im
//     Post-Render desselben Zyklus (Zustellung, nicht Befolgung).
//     Klang aus (CC 120) eigener Befehl mit eigener Quittung.
//   – Render-Tor: Eintritt zählt nur bei offenem Tor; Abbau erst bei
//     geschlossen ∧ 0 laufenden Aufrufen. Der Beobachter hält nur das Tor
//     stark; Kern und Senke erreicht er ohne ARC (`Unmanaged`), sie leben
//     in der Bindung bis nach dem Abbau.

/// Render-Tor (siehe `he_gate_*`).
final class RenderGate: @unchecked Sendable {
    private let word: UnsafeMutablePointer<Int64>
    init() { word = .allocate(capacity: 1); word.initialize(to: 0) }
    deinit { word.deallocate() }
    @inline(__always) func enter() -> Bool { he_gate_enter(word) != 0 }
    @inline(__always) func exit() { he_gate_exit(word) }
    func close() { he_gate_close(word) }
    var active: Int64 { he_gate_active(word) }
    var isClosed: Bool { he_gate_is_closed(word) != 0 }
}

/// Atomare Zelle (Befehl/Quittung).
final class AtomicCell: @unchecked Sendable {
    private let cell: UnsafeMutablePointer<Int64>
    init(_ v: Int64 = 0) { cell = .allocate(capacity: 1); cell.initialize(to: v) }
    deinit { cell.deallocate() }
    var value: Int64 { he_atomic_load_acquire(cell) }
    func store(_ v: Int64) { he_atomic_store_release(cell, v) }
}

/// Senke: Ereignisse als MIDI an das AU (Renderkontext). MIDI-Kanal 1,
/// Kabel 0 (je eigener Instanz). Keine Allokation: Bytepuffer vorab.
final class InstrumentMIDISink: ChannelNoteSink, @unchecked Sendable {   // nur Renderkontext
    private let midi: AUScheduleMIDIEventBlock
    private let bytes: UnsafeMutablePointer<UInt8>
    private let sounding: UnsafeMutablePointer<Bool>
    /// Offset im laufenden Block (vor jedem Ereignis gesetzt; vor
    /// `beginEpoch` 0, weil schon die Epochenbereinigung Offs erzeugt).
    var offset = 0
    /// Nur Tests/Diagnose: gesendete Nachrichten.
    private(set) var sent = 0
    /// Zuletzt gesendete CC-120-ID des Quellwechsels (Renderkontext).
    var soundOffSent: Int64 = 0
    /// Zuletzt ausgeführte Panic-ID (Renderkontext; am markierten Schnitt).
    var panicApplied: Int64 = 0
    /// Panic (Codex a85a7f3/96ce3dc): die Panic-ID reist im
    /// Schnitt-Wort selbst (Position + Marke, ein atomares Wort, beim
    /// Übernehmen des Ausschnitts gelesen). Ein Schnitt mit neuer Marke führt
    /// die Panic aus — nach seinen Offs, vor jedem jüngeren Ereignis. Ein
    /// späterer Schnitt ersetzt einen früheren nur zusammen mit allem davor
    /// und trägt die neueste Marke; sie quittiert die früheren mit (`≥`).
    func ringCut(position: Int64, tag: Int64) {
        allNotesOff()
        #if DEBUG
        InstrumentBinding.testHookInRingCut?()
        #endif
        if tag > panicApplied {
            panic()
            panicApplied = tag
        }
    }
    /// Seit dem letzten CC 123 kein On gesendet: ein weiterer Schnitt wäre
    /// wirkungslos (z. B. Ring-Schnitt direkt nach Panic) und entfällt.
    private var clean = false

    init(midi: @escaping AUScheduleMIDIEventBlock) {
        self.midi = midi
        bytes = .allocate(capacity: 3); bytes.initialize(repeating: 0, count: 3)
        sounding = .allocate(capacity: 128); sounding.initialize(repeating: false, count: 128)
    }
    deinit { bytes.deallocate(); sounding.deallocate() }

    @inline(__always) private func send(_ status: UInt8, _ d1: UInt8, _ d2: UInt8) {
        bytes[0] = status; bytes[1] = d1; bytes[2] = d2
        midi(AUEventSampleTimeImmediate + AUEventSampleTime(offset), 0, 3, bytes)
        sent += 1
    }

    func apply(_ e: NoteEvent) {
        let n = Int(e.note & 0x7F)
        switch e.kind {
        case .noteOn:
            send(0x90, UInt8(n), max(1, e.velocity & 0x7F))
            sounding[n] = true
            clean = false
        case .noteOff:
            guard sounding[n] else { return }      // nur tatsächlich gesendete Ons lösen
            send(0x80, UInt8(n), 0)
            sounding[n] = false
        case .allOff:
            allNotesOff()
        case .paramUpdate:
            break                                  // Synth-Parameter: nicht für das AU
        }
    }

    /// Schnitt: Off je klingender Taste, dann CC 123 (All Notes Off).
    func allNotesOff() {
        if clean { return }
        for n in 0..<128 where sounding[n] {
            send(0x80, UInt8(n), 0)
            sounding[n] = false
        }
        send(0xB0, 123, 0)
        clean = true
    }

    /// Panic: Offs, CC 123, CC 120 — als eine Folge an einer Stelle.
    /// Folgt der Panic direkt auf den Ring-Schnitt, sind die Offs schon
    /// gesendet (`clean`) — dann nur noch CC 120 an derselben Stelle.
    func panic() {
        allNotesOff()
        soundOff()
    }

    /// Klang aus (CC 120) — erst hinter bestätigter Stille oder bei Panic.
    func soundOff() { send(0xB0, 120, 0) }

    var soundingCount: Int { (0..<128).reduce(0) { $0 + (sounding[$1] ? 1 : 0) } }
}

/// Eine Instrument-Bindung (Lebenszyklus auf der Steuerseite, Noten über
/// die `commandQueue`, Render über den Beobachter).
final class InstrumentBinding: @unchecked Sendable {

    /// Lebensdauer der Instanz (Main-Register, `PluginLifetime.swift`).
    let plugin: PluginHandle
    /// Nativer Knoten — nur über den Handle, nie außerhalb speichern.
    var unit: AVAudioUnit { plugin.node }
    let gate = RenderGate()
    private let queue = NoteEventQueue()
    private let core: ChannelNoteScheduler
    /// Senke samt MIDI-Block gehört dem Register-Eintrag (native Beigabe,
    /// endet auf Main); gültig, solange `plugin` lebt.
    private unowned(unsafe) let sink: InstrumentMIDISink
    private let gapOut = RenderSampleProbe()
    let epochProbe = RenderSampleProbe()
    // Befehle (commandQueue schreibt) und Quittungen (Post-Render schreibt).
    private let cutIssued = AtomicCell(), cutAcked = AtomicCell()
    private let soundOffIssued = AtomicCell(), soundOffAcked = AtomicCell()
    /// Panic-Quittung (Render, nach fehlerfreiem Zyklus).
    private let panicAcked = AtomicCell()
    /// 1 nach einem fehlerhaften Zyklus mit Befehlen (Codex 0173821 P1):
    /// zugestellt ist dann ungewiss, deshalb quittiert diese Bindung nie
    /// mehr — der Kanal wird stumm gehalten bzw. die Bindung ersetzt.
    private let faultCell = AtomicCell()
    private var token: Int?
    private var nextCut: Int64 = 0, nextSoundOff: Int64 = 0, nextPanic: Int64 = 0   // nur commandQueue

    /// `nil`, wenn das AU keinen MIDI-Eingang anbietet. Auf Main.
    convenience init?(unit: AVAudioUnit, clock: AudioClockPublisher?, sampleRate: Double) {
        self.init(plugin: PluginHandle(unit), clock: clock, sampleRate: sampleRate)
    }

    /// `nil`, wenn das AU keinen MIDI-Eingang anbietet. Auf Main (bindet die
    /// Senke an den Register-Eintrag).
    init?(plugin: PluginHandle, clock: AudioClockPublisher?, sampleRate: Double) {
        guard let midi = plugin.node.auAudioUnit.scheduleMIDIEventBlock else { return nil }
        self.plugin = plugin
        let sink = InstrumentMIDISink(midi: midi)
        plugin.keep(sink)
        self.sink = sink
        core = ChannelNoteScheduler(queue: queue, schedule: EventSchedule(), strikes: StrikeTable(),
                                    clock: clock, publishesClock: false, sampleRate: sampleRate,
                                    gapOut: gapOut, epochOut: epochProbe,
                                    maxSubBlocks: SynthNode.maxSubBlocksPerCallback,
                                    coarseStep: SynthNode.coarseStepAfterLimit, exact: true)
    }

    /// Fehlerhafter Renderzyklus nach Befehlen: keine Quittungen mehr.
    var isFaulted: Bool { faultCell.value != 0 }

    /// Beobachter anmelden (Steuerseite, vor dem Verbinden).
    func install() {
        precondition(token == nil)
        let gate = self.gate
        let core = Unmanaged.passUnretained(self.core)
        let sink = Unmanaged.passUnretained(self.sink)
        let cutIssued = Unmanaged.passUnretained(self.cutIssued)
        let cutAcked = Unmanaged.passUnretained(self.cutAcked)
        let offIssued = Unmanaged.passUnretained(self.soundOffIssued)
        let offAcked = Unmanaged.passUnretained(self.soundOffAcked)
        let fault = Unmanaged.passUnretained(self.faultCell)
        let panicAcked = Unmanaged.passUnretained(self.panicAcked)
        let seen = RenderSeen()                    // nur Renderkontext, vom Beobachter gehalten
        token = unit.auAudioUnit.token(byAddingRenderObserver: { flags, ts, frames, bus in
            guard bus == 0 else { return }
            if flags.contains(.unitRenderAction_PreRender) {
                #if DEBUG
                InstrumentBinding.testHookBeforeEnter?()
                #endif
                guard gate.enter() else { return }
                #if DEBUG
                InstrumentBinding.testHookAfterEnter?()
                #endif
                let c = core.takeUnretainedValue(), s = sink.takeUnretainedValue()
                // Befehlsstand VOR dem Ausschnitt lesen: wer die ID sieht,
                // hat den Schnitt (davor gesetzt) im Ausschnitt.
                seen.cut = cutIssued.takeUnretainedValue().value
                #if DEBUG
                InstrumentBinding.testHookBeforeDrain?()
                #endif
                s.offset = 0
                let t = ts.pointee
                let sample: Int64? = t.mFlags.contains(.sampleTimeValid) ? Int64(t.mSampleTime) : nil
                let host: UInt64? = t.mFlags.contains(.hostTimeValid) ? t.mHostTime : nil
                c.beginEpoch(sampleTime: sample, hostTime: host, frameCount: Int(frames), sink: s)
                // Neue Zeitbasis: klingende Stimmen schneiden (Codex 075da8f P2).
                if c.brokeTime && s.soundingCount > 0 { s.allNotesOff() }
                c.drain(sink: s)                           // Panic im Ring bzw. am Schnitt: in Reihenfolge
                seen.panic = s.panicApplied
                // CC 120 ohne Schnitt (Quellwechsel, hinter bestätigter Stille).
                let off = offIssued.takeUnretainedValue().value
                if off > s.soundOffSent { s.soundOff(); s.soundOffSent = off }
                seen.soundOff = s.soundOffSent
                var cursor = 0
                while let k = c.nextStop(cursor: cursor) {
                    cursor = k
                    s.offset = k
                    c.applyDue(at: k, sink: s)
                }
                seen.pending = true
                gate.exit()
            } else if flags.contains(.unitRenderAction_PostRender) {
                guard gate.enter() else { return }
                // Nur ein erfolgreicher Zyklus quittiert — und nur, solange
                // kein Zyklus mit Befehlen gescheitert ist (dessen Offs/CCs
                // sind als gesendet verbucht, aber nicht sicher zugestellt).
                if seen.pending {
                    let f = fault.takeUnretainedValue()
                    if flags.contains(.unitRenderAction_PostRenderError) {
                        f.store(1)
                    } else if f.value == 0 {
                        cutAcked.takeUnretainedValue().store(seen.cut)
                        offAcked.takeUnretainedValue().store(seen.soundOff)
                        panicAcked.takeUnretainedValue().store(seen.panic)
                    }
                }
                seen.pending = false
                gate.exit()
            }
        })
    }

    #if DEBUG
    /// Nur Tests: halten einen Pre-Render vor bzw. nach dem Toreintritt an.
    nonisolated(unsafe) static var testHookBeforeEnter: (() -> Void)?
    nonisolated(unsafe) static var testHookAfterEnter: (() -> Void)?
    /// Nur Tests: unmittelbar vor dem Ausschnitt (Codex a4a5241/2ca1dce).
    nonisolated(unsafe) static var testHookBeforeDrain: (() -> Void)?
    #endif

    private final class RenderSeen: @unchecked Sendable {   // nur Renderkontext
        var cut: Int64 = 0
        var soundOff: Int64 = 0
        var panic: Int64 = 0
        var pending = false
    }

    // MARK: Befehle (nur commandQueue)

    /// Schnitt anfordern; liefert die ID für `isAcked(cut:)`.
    @discardableResult
    func requestCut() -> Int64 {
        nextCut += 1
        queue.requestCut()                         // Position zuerst …
        cutIssued.store(nextCut)                   // … dann die ID (Release)
        return nextCut
    }

    @discardableResult
    func requestSoundOff() -> Int64 {
        nextSoundOff += 1
        soundOffIssued.store(nextSoundOff)
        return nextSoundOff
    }

    /// Panic (nur commandQueue): ein markierter Ring-Schnitt — Position und
    /// Panic-ID in einem Schnitt-Wort, neue Version (Codex 96ce3dc: ein Weg
    /// für jeden Panic, kein Ringplatz). Die Senke führt die Panic am Schnitt
    /// aus, nach dessen Offs und vor jedem jüngeren Ereignis. Die Marke ist
    /// monoton und wird von jedem folgenden Schnitt getragen: ersetzt ein
    /// späterer (auch weicher, z. B. Off bei vollem Ring) den Schnitt, bevor
    /// der Render ihn übernimmt, trägt er dieselbe offene ID weiter.
    @discardableResult
    func requestPanic() -> Int64 {
        nextPanic += 1
        let id = nextPanic
        if !queue.canAcceptOneMore { panicFallbacksForTest += 1 }
        #if DEBUG
        InstrumentBinding.testHookOnFallbackChosen?()
        #endif
        queue.cutTag = id                             // Marke: dieser und jeder spätere Schnitt trägt sie
        #if DEBUG
        InstrumentBinding.testHookBeforeFallbackCut?()
        #endif
        queue.requestCut()                            // Position + ID in einem Wort, neue Version
        return id
    }

    #if DEBUG
    /// Nur Tests: Panic zwischen Setzen der Marke und dem Schnitt.
    nonisolated(unsafe) static var testHookBeforeFallbackCut: (() -> Void)?
    /// Nur Tests: im Ring-Schnitt nach den Offs, vor der Ersatz-Auswertung (Codex cf6cfb2).
    nonisolated(unsafe) static var testHookInRingCut: (() -> Void)?
    /// Nur Tests: Panic angefordert, noch nichts veröffentlicht (Codex 345cd93).
    nonisolated(unsafe) static var testHookOnFallbackChosen: (() -> Void)?
    #endif

    /// Zuletzt angeforderte Panic-ID (nur auf der commandQueue lesen).
    var latestPanic: Int64 { nextPanic }

    #if DEBUG
    /// Nur Tests: zuletzt angeforderte Panic-ID (auf der commandQueue lesen).
    var latestPanicForTest: Int64 { nextPanic }
    #endif

    /// Nur Tests: Panics, die bei vollem Ring angefordert wurden.
    private(set) var panicFallbacksForTest = 0

    func isAcked(panic id: Int64) -> Bool { panicAcked.value >= id }
    func isAcked(cut id: Int64) -> Bool { cutAcked.value >= id }
    func isAcked(soundOff id: Int64) -> Bool { soundOffAcked.value >= id }

    // Noten wie `SynthNode` (Ring; nur commandQueue).
    func noteOn(note: UInt8, velocity: UInt8, strike: UInt32) {
        queue.push(NoteEvent(kind: .noteOn, note: note, velocity: velocity, strike: strike))
    }
    func noteOff(note: UInt8, strike: UInt32) {
        queue.push(NoteEvent(kind: .noteOff, note: note, velocity: 0, strike: strike))
    }
    func noteOn(note: UInt8, velocity: UInt8, due: Int64, epoch: Int64, strike: UInt32, hold: UInt32 = 0,
                replaces: UInt32 = 0, gap: UInt32) {
        queue.push(NoteEvent(kind: .noteOn, note: note, velocity: velocity, due: due, epoch: epoch,
                             strike: strike, hold: hold, replaces: replaces, gap: gap))
    }
    func noteOff(note: UInt8, due: Int64, epoch: Int64, strike: UInt32, gap: UInt32) {
        queue.push(NoteEvent(kind: .noteOff, note: note, velocity: 0, due: due, epoch: epoch, strike: strike, gap: gap))
    }
    var currentGap: UInt32 { UInt32(truncatingIfNeeded: gapOut.value ?? 0) }

    // MARK: Abbau (Steuerseite)

    /// Tor schließen; `done` auf `queue`, sobald kein Aufruf mehr im
    /// geschützten Bereich ist (asynchron beobachtet). Den Beobachter NICHT
    /// hier entfernen: `removeRenderObserver` wartet (Probe R8-3d) auf einen
    /// gerade laufenden Beobachteraufruf — auch auf einen, der noch vor dem
    /// Tor steht. Deshalb erst `removeObserver()`, wenn der Knoten nicht mehr
    /// gezogen wird (abgehängt). Kern und Senke leben mit der Bindung; das
    /// Tor lebt im Beobachter weiter.
    func close(on queue: DispatchQueue, done: @escaping () -> Void) {
        gate.close()
        let gate = self.gate
        let handoff = Handoff(done)
        @Sendable func poll() {
            if gate.active == 0 { return handoff.value() }
            queue.asyncAfter(deadline: .now() + .milliseconds(1)) { poll() }
        }
        poll()
    }

    /// Beobachter entfernen (Steuerseite, nach dem Abhängen des Knotens).
    func removeObserver() {
        if let token { unit.auAudioUnit.removeRenderObserver(token) }
        token = nil
    }

    /// Nur Tests: Senkenzustand (nach dem Render lesen).
    var sentForTest: Int { sink.sent }
    var soundingForTest: Int { sink.soundingCount }
}

