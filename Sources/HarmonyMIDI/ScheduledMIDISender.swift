import Foundation
import Dispatch

// MARK: – ScheduledMIDISender (R8-2b/2c)
//
// Hält geplante MIDI-Nachrichten bis zu ihrer Hostzeit und sendet sie dann
// mit aktueller Zeit. Grund (Probe `VirtualSourceTimestampProbe`): eine
// virtuelle Quelle stellt Pakete mit Zukunftsstempel sofort zu — ob ein
// Empfänger den Stempel achtet, entscheidet er. Ein schon verteiltes Paket
// erreicht kein lokaler Notaus mehr; ein hier wartendes schon.
//
// Vertrag:
//   – Ein Lock schützt die Warteliste UND den Versand: was vor `cancelAll`
//     gesendet wurde, ist draußen; danach geht nichts Gewartetes mehr raus.
//   – Gleiche Fälligkeit: Versand in Einreihungsreihenfolge (Off vor
//     Neuanschlag bleibt erhalten).
//   – Generation: `cancelAll` erhöht sie; ein Auftrag, der mit einer älteren
//     Generation eingereicht wird (vor dem Cut geplant, danach angekommen),
//     wird abgelehnt.
//   – Ein On auf eine noch klingende Taste sendet vorher deren Off
//     (höchstens ein offenes On je Taste, auch bei verschobenem Off).
//   – Klingend-Tabelle je Kanal/Taste (unter dem Versand-Lock): welcher
//     Anschlag (Tag) dort zuletzt gesendet wurde. Ein Off mit Tag ≠ 0 geht
//     nur raus, wenn genau dieser Anschlag klingt (ein altes Off beendet nie
//     einen jüngeren Ersatzanschlag); Tag 0 = die Taste.
//   – `cancel(tag:)` entwertet alle wartenden Nachrichten eines Anschlags;
//     klingt er schon, geht sofort ein gezieltes Off raus. `cancelAll` löst
//     jede klingende Taste gezielt (auch ohne eingereihtes Off).
//   – Gruppen (z. B. Off→On eines Wechsels) werden unter einem Lock
//     eingereiht, kein fremder Auftrag dazwischen, und mit `cancel(group:)`
//     als Einheit storniert (Gruppen-ID ≠ Anschlag-ID).
//   Voraussetzung (2c): alle MIDI-Noten dieses Ausgangs laufen über diesen
//   Sender, sonst kennt die Tabelle nicht die ganze Lage.
//   – Verspätung (Senden nach der Zielzeit) je Nachricht gemessen.
// Threads: `schedule`/`cancel*` von jedem Thread; Versand auf der eigenen
// seriellen Queue. Der Sink darf nicht zurückrufen.

public final class ScheduledMIDISender: @unchecked Sendable {

    public struct Stats: Equatable, Sendable {
        public var scheduled = 0
        public var sent = 0
        public var cancelled = 0
        /// Offs, deren Anschlag nicht (mehr) klang — nicht gesendet.
        public var staleOffs = 0
        /// Offs, die wegen der Mindest-Haltedauer verschoben wurden.
        public var heldOffs = 0
        /// Offs, die der Sender vor einem Neuanschlag selbst gesendet hat.
        public var implicitOffs = 0
        /// Größte Verspätung Versand − Ziel in Sekunden.
        public var maxLateness: Double = 0
    }

    private struct Job {
        let due: UInt64
        let order: UInt64
        let tag: UInt32
        let group: UInt32
        let hold: UInt64          // nur On: Mindest-Haltedauer in Ticks
        let bytes: [UInt8]
    }

    private let sink: MIDIByteSink
    private let queue: DispatchQueue
    private let now: () -> UInt64
    private let lock = NSLock()
    private var jobs: [Job] = []          // nach (due, order) sortiert
    private var nextOrder: UInt64 = 0
    private var stats = Stats()
    private var generation: UInt64 = 0
    private struct Sounding { let tag: UInt32; let sentAt: UInt64; let hold: UInt64 }
    private var sounding: [UInt16: Sounding] = [:]   // Kanal<<8|Taste → gesendeter Anschlag
    private var timer: DispatchSourceTimer?
    private var armedFor: UInt64?

    private static let ticksPerSecond: Double = {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    /// `now` nur für Tests austauschbar (Standard: `mach_absolute_time`).
    public init(sink: MIDIByteSink, label: String = "he3d.midi.scheduled",
                now: @escaping () -> UInt64 = { mach_absolute_time() }) {
        self.sink = sink
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
        self.now = now
    }

    deinit { timer?.cancel() }

    public var statistics: Stats { lock.lock(); defer { lock.unlock() }; return stats }
    /// Reservierte Kennung für Transportbefehle (MIDI-Clock): eigene
    /// Lebensdauer — `cancelAll` (Noten-Notaus) lässt sie stehen,
    /// `stopTransport` entwertet sie.
    public static let transportTag: UInt32 = .max

    /// Transport stoppen: wartende Clock-/Start-Aufträge unter dem Lock
    /// entwerten, dann `stop` (z. B. FC) sofort als letzten Befehl senden.
    public func stopTransport(_ stop: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        _ = removeJobs { $0.tag == Self.transportTag }
        sink.send(stop)
        stats.sent += 1
    }

    public var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return jobs.count }

    /// Aktuelle Generation (für Planer, die vor dem Einreichen planen).
    public var currentGeneration: UInt64 { lock.lock(); defer { lock.unlock() }; return generation }

    /// Reiht eine Nachricht für Hostzeit `due` (Mach-Ticks) ein. `false`:
    /// abgelehnt, weil seit `generation` ein Cut kam.
    @discardableResult
    /// `hold` (Ticks, nur für ein On): ein früheres Off desselben Anschlags
    /// geht erst Sendezeit + `hold` raus (Mindestdauer ab ausgeführtem On).
    public func schedule(_ bytes: [UInt8], at due: UInt64, tag: UInt32 = 0, hold: UInt64 = 0,
                         generation expected: UInt64? = nil) -> Bool {
        scheduleGroup([(bytes, tag)], at: due, group: 0, hold: hold, generation: expected)
    }

    /// Mehrere Nachrichten mit gleichem Ziel als Gruppe, in dieser Reihenfolge.
    @discardableResult
    public func scheduleGroup(_ messages: [(bytes: [UInt8], tag: UInt32)], at due: UInt64,
                              group: UInt32 = 0, hold: UInt64 = 0,
                              generation expected: UInt64? = nil) -> Bool {
        lock.lock()
        if let expected, expected != generation { lock.unlock(); return false }
        var i = jobs.count
        while i > 0 && jobs[i - 1].due > due { i -= 1 }
        for m in messages {
            jobs.insert(Job(due: due, order: nextOrder, tag: m.tag, group: group, hold: hold, bytes: m.bytes), at: i)
            nextOrder += 1
            i += 1
            stats.scheduled += 1
        }
        let first = jobs.first?.due
        lock.unlock()
        if let first { arm(for: first) }
        return true
    }

    /// Verwirft alle wartenden Nachrichten mit diesem Anschlag-Tag; klingt
    /// der Anschlag schon, geht sofort ein gezieltes Off raus.
    @discardableResult
    public func cancel(tag: UInt32) -> Int {
        lock.lock(); defer { lock.unlock() }
        let removed = removeJobs { $0.tag == tag }
        let t = now()
        for (key, k) in sounding where k.tag == tag { sendOffLocked(key: key, now: t) }
        return removed
    }

    /// Verwirft eine wartende Gruppe als Einheit (z. B. ein ersetzter Wechsel).
    @discardableResult
    public func cancel(group: UInt32) -> Int {
        guard group != 0 else { return 0 }
        lock.lock(); defer { lock.unlock() }
        return removeJobs { $0.group == group }
    }

    /// Sofort senden, synchron auf dem Aufrufer-Thread, unter demselben Lock
    /// wie der geplante Versand (Klingend-Tabelle bleibt vollständig).
    /// Gleiche Regeln: ein Off mit fremdem Tag geht nicht raus.
    @discardableResult
    public func sendNow(_ bytes: [UInt8], tag: UInt32 = 0) -> Bool {
        lock.lock()
        let t = now()
        // Off eines Anschlags, dessen On noch wartet (z. B. langer Rückstand):
        // dahinter einreihen statt verwerfen (Codex 6e8fe6c).
        if tag != 0, Self.isNoteOff(bytes),
           let on = jobs.last(where: { $0.tag == tag && Self.isNoteOn($0.bytes) }) {
            insertLocked(Job(due: on.due, order: nextOrder, tag: tag, group: 0, hold: 0, bytes: bytes))
            nextOrder += 1
            lock.unlock()
            return false
        }
        let sent = sendLocked(Job(due: t, order: 0, tag: tag, group: 0, hold: 0, bytes: bytes), now: t)
        let first = jobs.first?.due
        lock.unlock()
        // Ein wegen Mindestdauer verschobenes Off braucht einen Wecker.
        if let first { arm(for: first) }
        return sent
    }

    /// Notaus: alles Wartende verwerfen, Generation erhöhen, jede klingende
    /// Taste gezielt lösen — dazu `releasing` (Kanal, Taste), z. B. was das
    /// Notenbuch noch führt; jede Taste genau ein Off, aufsteigend sortiert.
    /// Danach geht nichts Gewartetes mehr raus.
    @discardableResult
    public func cancelAll(releasing extra: [(channel: Int, note: UInt8)] = []) -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = removeJobs { $0.tag != Self.transportTag }      // Transport hat eigene Lebensdauer
        let t = now()
        var keys = Set(sounding.keys)
        for e in extra { keys.insert(UInt16(e.channel & 0x0F) << 8 | UInt16(e.note & 0x7F)) }
        for key in keys.sorted() { sendOffLocked(key: key, now: t) }
        generation &+= 1
        return n
    }

    /// Nur unter dem Lock.
    private func removeJobs(_ match: (Job) -> Bool) -> Int {
        let before = jobs.count
        jobs.removeAll(where: match)
        let n = before - jobs.count
        stats.cancelled += n
        return n
    }

    private static func key(_ b: [UInt8]) -> UInt16 { UInt16(b[0] & 0x0F) << 8 | UInt16(b[1] & 0x7F) }

    private static func isNoteOff(_ b: [UInt8]) -> Bool {
        guard b.count == 3 else { return false }
        return b[0] & 0xF0 == 0x80 || (b[0] & 0xF0 == 0x90 && b[2] == 0)
    }

    private static func isNoteOn(_ b: [UInt8]) -> Bool {
        b.count == 3 && b[0] & 0xF0 == 0x90 && b[2] > 0
    }

    /// Nur unter dem Lock: gezieltes Off für eine klingende Taste.
    private func sendOffLocked(key: UInt16, now t: UInt64) {
        sounding[key] = nil
        sink.send([0x80 | UInt8(key >> 8), UInt8(key & 0x7F), 0])
        stats.sent += 1
    }

    /// Nur unter dem Lock. `false`: nicht gesendet, sondern verschoben
    /// (Mindestdauer) oder verworfen (fremdes Off).
    @discardableResult
    private func sendLocked(_ job: Job, now t: UInt64) -> Bool {
        if Self.isNoteOff(job.bytes) {
            let k = Self.key(job.bytes)
            if job.tag != 0 && sounding[k]?.tag != job.tag { stats.staleOffs += 1; return false }
            if job.tag != 0, let s = sounding[k], s.hold > 0, t < s.sentAt + s.hold {
                stats.heldOffs += 1
                insertLocked(Job(due: s.sentAt + s.hold, order: nextOrder, tag: job.tag, group: 0, hold: 0, bytes: job.bytes))
                nextOrder += 1
                return false
            }
            sounding[k] = nil
        } else if Self.isNoteOn(job.bytes) {
            let k = Self.key(job.bytes)
            // Höchstens ein offenes On je Taste: klingt sie noch (z. B. Off
            // wegen Mindestdauer verschoben), erst schließen; dessen
            // späteres Off ist dann veraltet.
            if sounding[k] != nil { stats.implicitOffs += 1; sendOffLocked(key: k, now: t) }
            sounding[k] = Sounding(tag: job.tag, sentAt: t, hold: job.hold)
        }
        sink.send(job.bytes)
        stats.sent += 1
        if t > job.due {
            stats.maxLateness = max(stats.maxLateness, Double(t - job.due) / Self.ticksPerSecond)
        }
        return true
    }

    /// Nur unter dem Lock: nach (Ziel, Reihenfolge) einsortieren.
    private func insertLocked(_ job: Job) {
        var i = jobs.count
        while i > 0 && jobs[i - 1].due > job.due { i -= 1 }
        jobs.insert(job, at: i)
    }

    /// Tests: einen Durchlauf auf der Queue erzwingen (mit eingesetztem `now`).
    public func sendDueForTest() { queue.sync { sendDue() } }

    /// Sendet alles bis `now()` Fällige (unter dem Lock). Nur auf der Queue.
    private func sendDue() {
        lock.lock()
        while let first = jobs.first, first.due <= now() {
            jobs.removeFirst()
            sendLocked(first, now: now())          // Verspätung je Nachricht
        }
        let next = jobs.first?.due
        lock.unlock()
        armedFor = nil
        if let next { arm(for: next) }
    }

    private func arm(for due: UInt64) {
        queue.async { [self] in
            if let a = armedFor, a <= due { return }      // früherer Wecker steht schon
            armedFor = due
            if timer == nil {
                let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
                t.setEventHandler { [weak self] in self?.sendDue() }
                t.resume()
                timer = t
            }
            let current = now()
            let delay = due > current ? Double(due - current) / Self.ticksPerSecond : 0
            timer?.schedule(deadline: .now() + delay, leeway: .nanoseconds(0))
        }
    }
}
