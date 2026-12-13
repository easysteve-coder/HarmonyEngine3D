import Foundation

// MARK: – LockedValue
//
// Kleinste Übergabe eines Werts zwischen Threads: ein Schreiber legt eine
// fertige Kopie ab, Leser holen sie unter demselben Lock (R8-0a). Gedacht für
// Wertkopien (Structs, Arrays), nicht für geteilte Referenzen. Nicht im
// Audio-Render-Pfad verwenden (dort gilt: kein Lock).

final class LockedValue<Value>: @unchecked Sendable {
    // @unchecked Sendable: `value` wird ausschließlich unter `lock` berührt.
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) { value = initial }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    /// Ändert den Wert in einem Schritt unter dem Lock.
    func mutate(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&value)
        lock.unlock()
    }
}
