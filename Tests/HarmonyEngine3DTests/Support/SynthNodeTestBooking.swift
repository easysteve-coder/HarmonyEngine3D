@testable import HarmonyEngine3D

// Nur Tests: geplante Ereignisse direkt am Synth, Lücken-Generation sofort
// gelesen (Produktion liest sie beim Buchen, vor dem Versand — AudioEngine).
extension SynthNode {
    func noteOn(note: UInt8, velocity: UInt8, due: Int64, epoch: Int64, strike: UInt32, hold: UInt32 = 0,
                replaces: UInt32 = 0) {
        noteOn(note: note, velocity: velocity, due: due, epoch: epoch, strike: strike, hold: hold,
               replaces: replaces, gap: currentGap)
    }

    func noteOff(note: UInt8, due: Int64, epoch: Int64, strike: UInt32) {
        noteOff(note: note, due: due, epoch: epoch, strike: strike, gap: currentGap)
    }
}
