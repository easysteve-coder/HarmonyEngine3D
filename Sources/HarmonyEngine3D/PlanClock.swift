import Foundation
import HarmonyTime

// MARK: – PlanClock (R8-2c)
//
// Planungszeit für den Rasterpfad. Ein Zeitpunkt (`PlanInstant`) trägt
// Sample und Epoche (interner Synth) und die zugehörige Hostzeit (MIDI-
// Sender); jeder Ausgang nimmt, was er braucht.
//
//   – Intern: Sampleuhr des Audio-Renders (`AudioClockPublisher`). `current`
//     = Anfang des zuletzt begonnenen Blocks; `earliest` = ein Block nach dem
//     nächsten Blockanfang (Puffer für den Weg über `commandQueue` und Ring).
//   – MIDI ohne internen Synth: Hostuhr mit festem Anker beim Start, 48 kHz,
//     Epoche 1 (`HostPlanClock`).
//   – `now()` = nil: keine gültige Uhr (Engine steht, Anker veraltet) — der
//     Planer spielt dann sofort.

struct PlanInstant: Equatable, Sendable {
    let sample: Int64
    let epoch: Int64
    /// Mach-Hostzeit des Samples; 0 = unbekannt (sofort).
    let hostTicks: UInt64
}

struct PlanNow: Equatable, Sendable {
    /// Ungefähr „jetzt“ auf der Sampleachse (Anfang des laufenden Blocks).
    let current: Int64
    /// Frühestes Sample, das ein jetzt eingereichter Termin sicher erreicht.
    let earliest: Int64
    let epoch: Int64
    let sampleRate: Double
    let bridge: HostSampleClock?
    /// Um so viele Samples kann `earliest` zwischen zwei Abfragen springen
    /// (Blockgröße der Sampleuhr; Hostuhr: 0). Das Buchungsfenster des
    /// Planers muss mindestens so breit sein, sonst rutscht ein Rasterpunkt
    /// durch.
    var step: Int64 = 0

    func instant(atSample s: Int64) -> PlanInstant {
        PlanInstant(sample: s, epoch: epoch,
                    hostTicks: bridge.map { HostTime.ticks(fromSeconds: $0.hostSeconds(atSample: s)) } ?? 0)
    }

    /// Hat der Termin begonnen? Andere Epoche zählt als begonnen (verfallen).
    func hasStarted(_ at: PlanInstant) -> Bool {
        at.epoch != epoch || at.sample <= current
    }
}

protocol PlanClock: AnyObject, Sendable {
    func now() -> PlanNow?
}

/// Sampleuhr des internen Synths.
final class InternalPlanClock: PlanClock, @unchecked Sendable {
    private let publisher: AudioClockPublisher
    private let requireFresh: Bool

    /// `requireFresh = false` nur für Offline-Tests (keine Hostzeit).
    init(publisher: AudioClockPublisher, requireFresh: Bool = true) {
        self.publisher = publisher
        self.requireFresh = requireFresh
    }

    func now() -> PlanNow? {
        guard let s = requireFresh ? publisher.current() : publisher.snapshot() else { return nil }
        return PlanNow(current: s.sampleTime, earliest: s.nextBlockStart + Int64(s.frameCount),
                       epoch: s.epoch, sampleRate: s.sampleRate, bridge: s.hostSampleClock,
                       step: Int64(s.frameCount))
    }
}

/// Hostuhr für den MIDI-Ausgang (kein Audio-Render).
final class HostPlanClock: PlanClock, @unchecked Sendable {
    static let sampleRate: Double = 48_000
    private let bridge: HostSampleClock
    private let ticks: () -> UInt64
    private let leadSamples: Int64

    init(now ticks: @escaping () -> UInt64 = { mach_absolute_time() }, leadSeconds: Double = 0.002) {
        self.ticks = ticks
        bridge = HostSampleClock(anchorSample: 0, anchorHostSeconds: HostTime.seconds(fromTicks: ticks()),
                                 sampleRate: Self.sampleRate)
        leadSamples = Int64(leadSeconds * Self.sampleRate)
    }

    func now() -> PlanNow? {
        let s = bridge.sample(atHostSeconds: HostTime.seconds(fromTicks: ticks()))
        return PlanNow(current: s, earliest: s + leadSamples, epoch: 1, sampleRate: Self.sampleRate, bridge: bridge)
    }
}
