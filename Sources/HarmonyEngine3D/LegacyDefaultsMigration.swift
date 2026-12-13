import Foundation

// MARK: – Einstellungen aus der Zeit vor der .app übernehmen
//
// Bis 3.13.0 lief HarmonyEngine3D als nackte SwiftPM-Datei; ihre
// Einstellungen liegen in der Domäne `HarmonyEngine3D` (Prozessname). Die
// `.app` (`scripts/make-app-bundle.sh`) speichert unter ihrer Bundle-ID. Ohne
// Übernahme startet sie mit Produkt-Standards und verliert z. B. „Interner
// Sound“ (Befund 23.11.2026: Kanalzüge ausgegraut).
//
// Vertrag: genau einmal je Ziel-Domäne (Marke), nur in einer App mit
// eigener Bundle-ID, nur `he3d.*`-Schlüssel. Ergänzt nur Schlüssel, die in
// der persistenten Ziel-Domäne fehlen — schon in der .app gespeicherte
// Werte bleiben (Codex c1b4e2b P2). Die Marke wird nach den Werten gesetzt.
// Die alte Domäne bleibt unverändert. Läuft vor jedem Zugriff auf
// `AppSettings`/`@AppStorage`, eine neue .app-Domäne ist dann noch leer.

enum LegacyDefaultsMigration {
    static let legacyDomain = "HarmonyEngine3D"
    static let doneKey = "he3d.migratedLegacyDefaults"

    /// Beim App-Start.
    static func runOnce() {
        guard let id = Bundle.main.bundleIdentifier, id != legacyDomain else { return }
        let standard = UserDefaults.standard
        migrate(legacy: standard.persistentDomain(forName: legacyDomain),
                existing: standard.persistentDomain(forName: id) ?? [:], into: standard)
    }

    /// Ergänzt die fehlenden `he3d.*`-Werte aus der alten Domäne.
    /// `existing`: persistente Ziel-Domäne (ohne registrierte Standards).
    /// Rückgabe: übernommene Schlüssel; 0 auch, wenn schon geschehen.
    @discardableResult
    static func migrate(legacy: [String: Any]?, existing: [String: Any], into target: UserDefaults) -> Int {
        guard existing[doneKey] as? Bool != true else { return 0 }
        var count = 0
        for (key, value) in legacy ?? [:] where key.hasPrefix("he3d.") && key != doneKey && existing[key] == nil {
            target.set(value, forKey: key)
            count += 1
        }
        target.set(true, forKey: doneKey)
        return count
    }
}
