import AVFoundation
import AudioToolbox

// MARK: – Testempfänger (Probe R8-3d-0): AUv3-Instrument im Prozess
//
// Gibt für jedes MIDI-Note-On genau am Ereignis-Sample einen Impuls 1.0
// aus (sonst Stille) und zeichnet Rohwerte auf (Ereigniszeit, Blockanfang).
// Kein Klang, keine Hüllkurve — der Einsatz ist das Ereignis selbst.

final class ImpulseInstrumentAU: AUAudioUnit {

    static let desc = AudioComponentDescription(componentType: kAudioUnitType_MusicDevice,
                                                componentSubType: 0x6865_696D,      // 'heim'
                                                componentManufacturer: 0x4845_3344, // 'HE3D'
                                                componentFlags: 0, componentFlagsMask: 0)
    static let registered: Void = {
        AUAudioUnit.registerSubclass(ImpulseInstrumentAU.self, as: desc, name: "HE3D: Impuls", version: 1)
    }()

    /// Rohaufzeichnung (Renderthread schreibt; Test liest nach dem Render).
    final class Log: @unchecked Sendable {
        let cap = 256
        let eventTime = UnsafeMutablePointer<Int64>.allocate(capacity: 256)
        let blockStart = UnsafeMutablePointer<Int64>.allocate(capacity: 256)
        let status = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        let data1 = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        var count = 0
        /// Lesbar: "on60", "off60", "cc123" …
        var messages: [String] {
            (0..<count).map { i in
                switch status[i] & 0xF0 {
                case 0x90: return "on\(data1[i])"
                case 0x80: return "off\(data1[i])"
                case 0xB0: return "cc\(data1[i])"
                default: return "?\(status[i])"
                }
            }
        }
    }
    let log = Log()
    /// Thread der letzten Instanziierung (Plugins mit Oberfläche beim Laden
    /// verlangen Main, Prüflauf R8-3d).
    nonisolated(unsafe) static var createdOnMain: Bool?
    /// Nur Tests: Verzögerung im Konstruktor (Fristproben).
    nonisolated(unsafe) static var initDelay: TimeInterval = 0
    /// Destruktor-Threads (true = Main), Lebensdauer-Vertrag.
    nonisolated(unsafe) static var deinitOnMain: [Bool] = []
    deinit { Self.deinitOnMain.append(Thread.isMainThread) }

    private var outBusses: AUAudioUnitBusArray!
    private let outBus: AUAudioUnitBus

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        Self.createdOnMain = Thread.isMainThread
        if Self.initDelay > 0 { Thread.sleep(forTimeInterval: Self.initDelay) }   // langsames AUv2 (synchron)
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        outBus = try AUAudioUnitBus(format: fmt)
        try super.init(componentDescription: componentDescription, options: options)
        outBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outBus])
        maximumFramesToRender = 8192
    }

    override var outputBusses: AUAudioUnitBusArray { outBusses }
    /// Nur Tests: MIDI-Block hält das Plugin stark (wie manche Fremd-Plugins).
    nonisolated(unsafe) static var midiBlockRetainsSelf = false
    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        guard let base = super.scheduleMIDIEventBlock else { return nil }
        guard Self.midiBlockRetainsSelf else { return base }
        return { [self] t, c, n, b in _ = self; base(t, c, n, b) }
    }

    /// Nur Tests: die nächsten n Zyklen mit Fehler beenden (nach dem Lesen
    /// der Ereignisse — sie gelten als empfangen, der Zyklus als gescheitert).
    final class Failures: @unchecked Sendable { var remaining = 0 }
    let failures = Failures()

    override var internalRenderBlock: AUInternalRenderBlock {
        let log = self.log
        let failures = self.failures
        return { _, ts, frames, _, out, events, _ in
            let abl = UnsafeMutableAudioBufferListPointer(out)
            for b in abl { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
            let start = Int64(ts.pointee.mSampleTime)
            var e = events
            while let ev = e {
                if ev.pointee.head.eventType == .MIDI {
                    let m = ev.pointee.MIDI
                    let t = m.eventSampleTime
                    if log.count < log.cap {
                        log.eventTime[log.count] = t; log.blockStart[log.count] = start
                        log.status[log.count] = m.data.0; log.data1[log.count] = m.data.1
                        log.count += 1
                    }
                    if m.data.0 & 0xF0 == 0x90, m.data.2 > 0 {
                        let off = Int(t - start)
                        if off >= 0 && off < Int(frames) {
                            for b in abl { b.mData?.assumingMemoryBound(to: Float.self)[off] = 1.0 }
                        }
                    }
                }
                e = UnsafePointer(ev.pointee.head.next)
            }
            if failures.remaining > 0 { failures.remaining -= 1; return kAudioUnitErr_CannotDoInCurrentContext }
            return noErr
        }
    }
}

// MARK: – Testeffekt: zeichnet nur den Thread der Instanziierung auf

final class ThreadProbeEffectAU: AUAudioUnit {
    static let desc = AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                                componentSubType: 0x6865_7468,      // 'heth'
                                                componentManufacturer: 0x4845_3344, // 'HE3D'
                                                componentFlags: 0, componentFlagsMask: 0)
    static let registered: Void = {
        AUAudioUnit.registerSubclass(ThreadProbeEffectAU.self, as: desc, name: "HE3D: Threadprobe", version: 1)
    }()
    nonisolated(unsafe) static var createdOnMain: Bool?
    nonisolated(unsafe) static var initDelay: TimeInterval = 0
    nonisolated(unsafe) static var created = 0
    nonisolated(unsafe) static var deinitOnMain: [Bool] = []
    deinit { Self.deinitOnMain.append(Thread.isMainThread) }

    private var inBusses: AUAudioUnitBusArray!
    private var outBusses: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        Self.createdOnMain = Thread.isMainThread
        Self.created += 1
        if Self.initDelay > 0 { Thread.sleep(forTimeInterval: Self.initDelay) }
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let i = try AUAudioUnitBus(format: fmt), o = try AUAudioUnitBus(format: fmt)
        try super.init(componentDescription: componentDescription, options: options)
        inBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [i])
        outBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [o])
        maximumFramesToRender = 8192
    }
    override var inputBusses: AUAudioUnitBusArray { inBusses }
    override var outputBusses: AUAudioUnitBusArray { outBusses }
    override var internalRenderBlock: AUInternalRenderBlock {
        { _, _, frames, _, out, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(out)
            for b in list { if let d = b.mData { memset(d, 0, Int(frames) * 4) } }
            return noErr
        }
    }
}
