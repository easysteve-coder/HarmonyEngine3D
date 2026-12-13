import Foundation
import CryptoKit
import HarmonyShared
import HarmonyTime

// MARK: – Projektdokument `.he3d` (R8-UI-4, Inserts R8-3c), Format Version 2
//
// App Layer, ohne `AppSettings.shared`: reine Werte, Lesen/Prüfen/Schreiben.
// Die Übernahme ins laufende Programm macht `AppModel` (eigener Schritt).
//
// Paket = Ordner mit Endung `.he3d` (die App läuft ohne Bundle; ein
// registrierter Pakettyp folgt mit einem App-Bundle):
//   project.json     – Manifest (Format, Version, Welt, Klang, Harmonie)
//   maps/world.json  – eingebettete HarmonyMap (nur HarmonyWeb; fester Pfad)
//
// Vertrag:
//   – Im Projekt: Welt (Explore-Netz per stabiler ID, oder HarmonyWeb-Karte
//     eingebettet + Ebene), Raster und Solltempo, musikalische MIDI-Werte
//     (Velocities, Oktaven, Bass-Hold, Melodie-Tempo), Synth-Stimmtyp und
//     Kanal-Klang CH0–CH3, Harmonie- und Magnetwerte; ab v2 die Insert-
//     Racks CH0–CH3 (je Slot Komponente, Name, Version, Plugin-Zustand).
//   – Versionen: gelesen werden v1 (→ vier leere Racks) und v2, geschrieben
//     wird immer v2. Ein v1-Leser kennt die Racks nicht und würde sie beim
//     Sichern verlieren — deshalb die neue Versionsnummer.
//   – Nicht im Projekt (lokale Geräte-/App-Einstellung): Ausgang intern/MIDI,
//     MIDI-Eingang/Quelle/Makros, Sensor-CCs, Clock senden/folgen, Sprache,
//     Fenster, Darstellung, Flugsteuerung. Die App schreibt keine Pfade und
//     keine Personendaten. Plugin-Zustände sind opake Daten des Plugins
//     (binäre Property-List); sie können dessen eigene Metadaten enthalten —
//     die App fügt nichts hinzu und liest sie nicht aus.
//   – Lesen ist streng: Format, Version, jeder Wert im Laufzeitbereich, Karte
//     gültig, Ebene vorhanden und tragfähig, Explore-Netz bekannt. Sonst
//     Fehler — nichts wird halb übernommen.
//   – Schreiben ist atomar: vollständiges Geschwisterpaket, dann ersetzen;
//     ein Fehler lässt das alte Paket lesbar.

struct ProjectDocument: Equatable {

    static let format = "he3d-project"
    static let version = 3
    static let readableVersions = 1...3
    /// Grenzen der Plugin-Zustände (Dokumentfehler darüber).
    static let maxStateBytesPerSlot = 2 * 1024 * 1024
    static let maxStateBytesTotal = 8 * 1024 * 1024
    /// Obergrenze für `project.json` beim Lesen (vor dem Einlesen, in jedem
    /// Pfad: Öffnen, Fingerabdruck, Ersetzprüfung) und Schreiben: 8 MiB
    /// Zustände als Base64 (~11,2 MB) plus JSON-Rest (Codex-Planprüfung 3c).
    static let maxManifestBytes = 12 * 1024 * 1024

    /// Manifest begrenzt lesen: höchstens `maxManifestBytes`, sonst `nil`
    /// (ohne die Datei ganz einzulesen).
    static func boundedManifest(_ url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maxManifestBytes + 1) else { return Data() }
        return data.count > maxManifestBytes ? nil : data
    }
    static let rackChannels = 4, rackSlots = 4
    /// `aufx` — nur Audioeffekte (R8-3a).
    static let effectType: UInt32 = 0x6175_6678
    /// `aumu` — Instrument als Kanalquelle (R8-3d, ab v3).
    static let instrumentType: UInt32 = 0x6175_6D75
    /// Kanäle mit wählbarer Quelle (alle vier).
    static let sourceChannels = 0..<4
    static var emptySources: [InsertSlot?] { Array(repeating: nil, count: rackChannels) }

    /// Ein belegter Insert-Slot. `state`: binäre Property-List des Plugins
    /// (`fullStateForDocument`), opak; `nil` = kein gesicherter Zustand.
    struct InsertSlot: Codable, Equatable {
        var type: UInt32
        var subType: UInt32
        var manufacturer: UInt32
        var name: String
        var version: UInt32?
        var state: Data?
    }

    static var emptyRacks: [[InsertSlot?]] {
        Array(repeating: Array(repeating: nil, count: rackSlots), count: rackChannels)
    }
    static let fileExtension = "he3d"
    static let manifestName = "project.json"
    static let mapPath = "maps/world.json"

    enum World: Equatable {
        /// Explore mit eingebautem Netz (stabile `mapID` der Netzwerkdefinition).
        case explore(networkID: String)
        /// HarmonyWeb mit eingebetteter Karte und Ebene.
        case harmonyWeb(map: HarmonyMap, layer: String)

        static func == (a: World, b: World) -> Bool {
            switch (a, b) {
            case let (.explore(x), .explore(y)): return x == y
            case let (.harmonyWeb(m1, l1), .harmonyWeb(m2, l2)):
                return l1 == l2 && (try? HarmonyMapCodec.encode(m1)) == (try? HarmonyMapCodec.encode(m2))
            default: return false
            }
        }
    }

    /// Musikalische MIDI-Werte (auch auf dem MIDI-Ausgang klangbestimmend).
    struct Performance: Equatable {
        var chordVelocity: Double = 88
        var bassVelocity: Double = 110
        var melodyVelMax: Double = 88
        var melodyTempo: Double = 1.0
        var chordOctaveShift: Int = 0
        var bassOctaveShift: Int = 0
        var bassHoldMode: Bool = false
        var grid: QuantizeGrid = .off
        var bpm: Double = 120
    }

    var world: World
    var performance = Performance()
    var voiceEngine: SynthVoiceEngine = .atmospheric
    /// CH0 Akkorde, CH1 Bass, CH2 Melodie, CH3 Akkordtöne.
    var channels: [ChannelFXConfig] = [.chordDefaults, .bassDefaults, .melodyDefaults, .chordToneDefaults]
    var harmony = HarmonyConfig()          // `networkIndex` wird nicht gespeichert (→ `world`)
    var magnet = HarmonicMagnetSettings()
    /// Insert-Racks CH0–CH3, je 4 Slots (R8-3c).
    var inserts: [[InsertSlot?]] = ProjectDocument.emptyRacks
    /// Quelle je Kanal (R8-3d, v3): `nil` = eigener Synth; sonst ein
    /// Instrument (`aumu`) mit Zustand.
    var sources: [InsertSlot?] = ProjectDocument.emptySources

    static func == (a: ProjectDocument, b: ProjectDocument) -> Bool {
        a.inserts == b.inserts && a.sources == b.sources && a.world == b.world && a.performance == b.performance && a.voiceEngine == b.voiceEngine
            && a.channels.map(Channel.init) == b.channels.map(Channel.init)
            && Harmony(a.harmony) == Harmony(b.harmony) && Magnet(a.magnet) == Magnet(b.magnet)
    }

    // MARK: – Fehler

    enum ProjectError: Error, Equatable, CustomStringConvertible {
        case notAProject                    // keine `.he3d`-Endung / kein Ordner
        case unreadable(String)
        case wrongFormat
        case unsupportedVersion(Int)
        case outOfRange(String)
        case unknownNetwork(String)
        case invalidMap(String)
        case unusableLayer(String)
        case writeFailed(String)
        case notReplaceable(String)         // Ziel ist kein ersetzbares v1-Projekt
        case targetChanged(String)          // Ziel ist nicht (mehr) das genehmigte

        var description: String {
            switch self {
            case .notAProject: return "Kein HarmonyEngine3D-Projekt (.he3d)"
            case .unreadable(let s): return "Projekt nicht lesbar: \(s)"
            case .wrongFormat: return "Unbekanntes Projektformat"
            case .unsupportedVersion(let v): return "Projektversion \(v) wird nicht unterstützt"
            case .outOfRange(let f): return "Wert außerhalb des gültigen Bereichs: \(f)"
            case .unknownNetwork(let id): return "Unbekanntes Netz: \(id)"
            case .invalidMap(let s): return "Karte ungültig: \(s)"
            case .unusableLayer(let l): return "Ebene fehlt oder ist leer: \(l)"
            case .writeFailed(let s): return "Sichern fehlgeschlagen: \(s)"
            case .targetChanged(let n): return "„\(n)“ wurde inzwischen verändert oder neu angelegt – nicht überschrieben"
            case .notReplaceable(let n): return "„\(n)“ ist kein HarmonyEngine3D-Projekt und wird nicht überschrieben"
            }
        }
    }

    // MARK: – Explore-Netze (stabile IDs)

    static func networkID(forIndex index: Int) -> String {
        let defs = NetworkParser.definitions
        let def = defs[max(0, min(index, defs.count - 1))]
        return def.mapID ?? def.filename
    }

    static func networkIndex(forID id: String) -> Int? {
        NetworkParser.definitions.first { ($0.mapID ?? $0.filename) == id }?.index
    }

    // MARK: – Lesen

    static func read(from url: URL) throws -> ProjectDocument {
        guard url.pathExtension == fileExtension else { throw ProjectError.notAProject }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw ProjectError.notAProject
        }
        // Bestandteile liegen wirklich im Paket: echte Dateien, keine Verweise
        // nach außen (Codex-Review R8-UI-4, P6).
        let manifestURL = url.appendingPathComponent(manifestName)
        guard fileType(manifestURL) == .typeRegular else { throw ProjectError.unreadable(manifestName) }
        let manifestData: Data
        guard let bounded = boundedManifest(manifestURL) else {
            throw ProjectError.unreadable("\(manifestName): fehlt oder größer als \(maxManifestBytes / 1024 / 1024) MB")
        }
        manifestData = bounded
        // Erst Kopf prüfen (Format/Version), dann den Rest dekodieren.
        guard let head = try? JSONDecoder().decode(Head.self, from: manifestData) else { throw ProjectError.wrongFormat }
        guard head.format == format else { throw ProjectError.wrongFormat }
        guard readableVersions.contains(head.version) else { throw ProjectError.unsupportedVersion(head.version) }
        let m: ManifestV1
        do { m = try JSONDecoder().decode(ManifestV1.self, from: manifestData) }
        catch { throw ProjectError.unreadable("\(manifestName): \(error)") }

        let world: World
        switch m.world.mode {
        case "explore":
            world = .explore(networkID: m.world.networkID ?? "–")
        case "harmonyWeb":
            guard let layer = m.world.layer else { throw ProjectError.unusableLayer("–") }
            let mapURL = url.appendingPathComponent(mapPath)
            guard fileType(url.appendingPathComponent("maps")) == .typeDirectory,
                  fileType(mapURL) == .typeRegular else {
                throw ProjectError.invalidMap("\(mapPath) fehlt")
            }
            let mapData: Data
            do { mapData = try Data(contentsOf: mapURL) }
            catch { throw ProjectError.invalidMap("\(mapPath) fehlt") }
            let map: HarmonyMap
            do { map = try HarmonyMapCodec.decode(from: mapData) }
            catch { throw ProjectError.invalidMap("\(error)") }
            world = .harmonyWeb(map: map, layer: layer)
        default:
            throw ProjectError.outOfRange("world.mode")
        }
        let keys = (try? JSONSerialization.jsonObject(with: manifestData)) as? [String: Any]
        return try ProjectDocument(world: world, manifest: m, hasInsertsKey: keys?.keys.contains("inserts") ?? false,
                                   hasSourcesKey: keys?.keys.contains("sources") ?? false)
    }

    /// Weltprüfung für Lesen **und** Schreiben: Explore-ID bekannt; Karte
    /// gültig, Ebene vorhanden und tragfähig. (Ob das Netz tatsächlich ladbar
    /// ist, prüft die Vorbereitung beim Öffnen, `WorldRuntime.prepare`.)
    static func validate(_ world: World) throws {
        switch world {
        case .explore(let id):
            guard networkIndex(forID: id) != nil else { throw ProjectError.unknownNetwork(id) }
        case let .harmonyWeb(map, layer):
            let validation = HarmonyMapValidator.validate(map)
            guard validation.errors.isEmpty else {
                throw ProjectError.invalidMap(validation.errors.map(\.description).joined(separator: "; "))
            }
            guard map.layers.contains(where: { $0.id == layer }), !map.activeNodeIDs(in: layer).isEmpty else {
                throw ProjectError.unusableLayer(layer)
            }
        }
    }

    /// Typ ohne Verfolgen eines Verweises am Ende (`lstat`); nil = fehlt.
    private static func fileType(_ url: URL) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
    }

    // MARK: – Schreiben (atomar)

    /// Was der Aufrufer genehmigt hat (Codex-Nachprüfung c165785, P1):
    /// `createNew` — nur an ein freies Ziel, nie über etwas, das inzwischen
    /// erschienen ist; `replace` — genau das bestätigte Paket (Fingerabdruck),
    /// ein anderes am Ziel bleibt erhalten.
    enum WriteMode: Equatable {
        case createNew
        case replace(PackageFingerprint)
    }

    /// Identität eines vorhandenen v1-Pakets: Ordnerkennung (Gerät + Inode,
    /// wandert beim Umbenennen mit) und Prüfsumme über Namen und Inhalt aller
    /// Dateien. Gleich = dasselbe, unveränderte Paket.
    struct PackageFingerprint: Equatable {
        let device: UInt64
        let inode: UInt64
        let digest: Data
    }

    /// Fingerabdruck eines ersetzbaren Pakets; `notReplaceable` sonst.
    static func fingerprint(of url: URL) throws -> PackageFingerprint {
        try checkReplaceable(url)
        let refuse = ProjectError.notReplaceable(url.lastPathComponent)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
              let device = (attrs[.systemNumber] as? NSNumber)?.uint64Value else { throw refuse }
        var hash = SHA256()
        for rel in [manifestName, mapPath] {
            let file = url.appendingPathComponent(rel)
            guard fileType(file) != nil else { continue }
            let data: Data
            if rel == manifestName {
                guard let bounded = boundedManifest(file) else { throw refuse }
                data = bounded
            } else {
                guard let full = try? Data(contentsOf: file) else { throw refuse }
                data = full
            }
            hash.update(data: Data(rel.utf8)); hash.update(data: Data([0]))
            hash.update(data: data); hash.update(data: Data([0]))
        }
        return PackageFingerprint(device: device, inode: inode, digest: Data(hash.finalize()))
    }

    /// Lesen mit Fingerabdruck desselben Stands (vorher und nachher gleich,
    /// sonst wurde das Paket während des Lesens geändert).
    static func readWithFingerprint(from url: URL) throws -> (ProjectDocument, PackageFingerprint) {
        let before = try fingerprint(of: url)
        let doc = try read(from: url)
        guard try fingerprint(of: url) == before else { throw ProjectError.unreadable("während des Lesens geändert") }
        return (doc, before)
    }

    /// Schreibt nur, was `read` wieder annimmt (dieselbe Prüfung vorab), und
    /// nur im genehmigten `mode`. Bei jedem Fehler bleibt, was am Ziel lag,
    /// unverändert erhalten. Ergebnis: Fingerabdruck des neuen Pakets (für
    /// das nächste ⌘S).
    @discardableResult
    func write(to url: URL, mode: WriteMode) throws -> PackageFingerprint {
        guard url.pathExtension == Self.fileExtension else { throw ProjectError.notAProject }
        _ = try ProjectDocument(world: world, manifest: manifest)     // Bereiche wie beim Lesen
        // Vorprüfung nur für eine frühe, klare Meldung; maßgeblich ist die
        // Prüfung nach dem Tausch.
        switch mode {
        case .createNew:
            guard Self.fileType(url) == nil else { throw ProjectError.targetChanged(url.lastPathComponent) }
        case .replace(let expected):
            guard (try? Self.fingerprint(of: url)) == expected else { throw ProjectError.targetChanged(url.lastPathComponent) }
        }
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        let temp = parent.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let written: PackageFingerprint
        do {
            try fm.createDirectory(at: temp, withIntermediateDirectories: false)
            let encoder = JSONEncoder()
            // Ohne Schrägstrich-Maskierung: Base64 der Plugin-Zustände enthält
            // viele `/` — maskiert wüchse das Manifest auf fast das Doppelte
            // (Codex 2b4a137 P2).
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let manifestData = try encoder.encode(manifest)
            guard manifestData.count <= Self.maxManifestBytes else { throw ProjectError.outOfRange("project.json (Größe)") }
            try manifestData.write(to: temp.appendingPathComponent(Self.manifestName))
            if case let .harmonyWeb(map, _) = world {
                try fm.createDirectory(at: temp.appendingPathComponent("maps"), withIntermediateDirectories: false)
                try HarmonyMapCodec.encode(map).write(to: temp.appendingPathComponent(Self.mapPath))
            }
            written = try Self.fingerprint(of: temp)                   // Inode wandert mit
        } catch {
            try? fm.removeItem(at: temp)
            if let e = error as? ProjectError, case .notReplaceable = e { throw ProjectError.writeFailed("Temp-Paket") }
            if let e = error as? ProjectError, case .outOfRange = e { throw e }
            throw ProjectError.writeFailed("\(error.localizedDescription)")
        }
        #if DEBUG
        Self.testHookBeforeSwap?(url)
        #endif
        // Aufräumen des Temp-Namens entscheiden `placeNew`/`swapIn` selbst:
        // nach einem misslungenen Rücktausch liegt dort fremder Inhalt.
        switch mode {
        case .createNew: try Self.placeNew(temp, at: url)
        case .replace(let expected): try Self.swapIn(temp, at: url, expected: expected, ours: written)
        }
        return written
    }

    #if DEBUG
    /// Nur Tests: nach dem Schreiben des Temp-Pakets, vor dem Einsetzen —
    /// dort kann ein Test das Ziel austauschen.
    nonisolated(unsafe) static var testHookBeforeSwap: ((URL) -> Void)?
    /// Nur Tests: direkt nach dem atomaren Tausch, vor der Prüfung des
    /// verdrängten Pakets (der sichtbare Pfad muss hier schon belegt sein).
    nonisolated(unsafe) static var testHookAfterSwap: ((URL) -> Void)?
    /// Nur Tests: nach dem Rücktausch, vor der Prüfung des dabei Verdrängten.
    nonisolated(unsafe) static var testHookAfterSwapBack: ((URL) -> Void)?
    #endif

    /// Neuanlage: exklusiv einsetzen; ist das Ziel belegt, nichts angefasst.
    private static func placeNew(_ temp: URL, at url: URL) throws {
        guard renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temp)              // unser Paket
            errno = code
            if errno == EEXIST { throw ProjectError.targetChanged(url.lastPathComponent) }
            throw ProjectError.writeFailed(String(cString: strerror(errno)))
        }
    }

    /// Ersetzen in **einem** sichtbaren Schritt (`RENAME_SWAP`): der Pfad ist
    /// nie leer, ein Abbruch lässt entweder das alte oder das neue Paket am
    /// Ziel (das andere unter dem versteckten Temp-Namen). Danach wird das
    /// verdrängte Paket gegen den genehmigten Fingerabdruck geprüft; weicht
    /// es ab, wird zurückgetauscht — es bleibt am Ziel, unser Paket wird
    /// verworfen. Ist das Ziel verschwunden, wird exklusiv neu angelegt
    /// (die Zustimmung galt diesem Namen; es wird nichts verdrängt).
    /// Nach dem Rücktausch wird auch das dabei Verdrängte geprüft: nur unser
    /// unverändertes Schreibpaket (`ours`) wird gelöscht; sonst bleiben beide
    /// fremden Stände liegen und die Meldung nennt den versteckten Pfad
    /// (Codex-Nachprüfung 68c2235, P1).
    private static func swapIn(_ temp: URL, at url: URL, expected: PackageFingerprint,
                               ours: PackageFingerprint) throws {
        guard renamex_np(temp.path, url.path, UInt32(RENAME_SWAP)) == 0 else {
            let code = errno
            if code == ENOENT { return try placeNew(temp, at: url) }
            try? FileManager.default.removeItem(at: temp)              // unser Paket, nichts getauscht
            if code == ENOTSUP || code == EINVAL {
                throw ProjectError.writeFailed("Volume unterstützt keinen atomaren Tausch – bitte unter neuem Namen sichern")
            }
            throw ProjectError.writeFailed(String(cString: strerror(code)))
        }
        #if DEBUG
        Self.testHookAfterSwap?(url)
        #endif
        // `temp` hält jetzt das verdrängte Paket.
        guard (try? fingerprint(of: temp)) == expected else {
            guard renamex_np(temp.path, url.path, UInt32(RENAME_SWAP)) == 0 else {
                // Nichts löschen: unter `temp` liegt das fremde Paket.
                throw ProjectError.writeFailed("Ziel geändert; vorheriger Inhalt liegt unter \(temp.lastPathComponent)")
            }
            #if DEBUG
            Self.testHookAfterSwapBack?(url)
            #endif
            guard (try? fingerprint(of: temp)) == ours else {
                throw ProjectError.writeFailed("Ziel mehrfach geändert; ein weiterer Stand liegt unter \(temp.lastPathComponent)")
            }
            try? FileManager.default.removeItem(at: temp)              // geprüft: unser Schreibpaket
            throw ProjectError.targetChanged(url.lastPathComponent)
        }
        try? FileManager.default.removeItem(at: temp)                 // geprüft: das genehmigte alte Paket
    }

    /// Ein vorhandenes Ziel darf nur ein von uns geschriebenes v1-Paket sein:
    /// echter Ordner mit genau der Form seines Weltmodus — Explore: nur
    /// `project.json`; HarmonyWeb: zusätzlich `maps/` mit nur `world.json`.
    /// Jedes Blatt eine reguläre Datei (auch eine Finder-`.DS_Store`), kein
    /// Verweis; Auflistungsfehler zählen als „nicht ersetzbar“. Sonst
    /// `notReplaceable` (Codex-Nachprüfung 916474e, P1).
    static func checkReplaceable(_ url: URL) throws {
        let fm = FileManager.default
        let refuse = ProjectError.notReplaceable(url.lastPathComponent)
        func entries(_ dir: URL) throws -> Set<String> {
            guard fileType(dir) == .typeDirectory,
                  let names = try? fm.contentsOfDirectory(atPath: dir.path) else { throw refuse }
            // `.DS_Store` darf liegen, aber nur als reguläre Datei.
            for name in names where name == ".DS_Store" {
                guard fileType(dir.appendingPathComponent(name)) == .typeRegular else { throw refuse }
            }
            return Set(names).subtracting([".DS_Store"])
        }
        let top = try entries(url)
        let manifestURL = url.appendingPathComponent(manifestName)
        guard fileType(manifestURL) == .typeRegular,
              let data = boundedManifest(manifestURL),
              let head = try? JSONDecoder().decode(Head.self, from: data),
              head.format == format, readableVersions.contains(head.version),
              let mode = (try? JSONDecoder().decode(ModeOnly.self, from: data))?.world.mode else {
            throw refuse
        }
        switch mode {
        case "explore":
            guard top == [manifestName] else { throw refuse }
        case "harmonyWeb":
            guard top == [manifestName, "maps"] else { throw refuse }
            let maps = url.appendingPathComponent("maps")
            guard try entries(maps) == ["world.json"],
                  fileType(maps.appendingPathComponent("world.json")) == .typeRegular else { throw refuse }
        default:
            throw refuse
        }
    }

    private struct ModeOnly: Decodable {
        struct W: Decodable { let mode: String }
        let world: W
    }

    // MARK: – Manifest v1 (explizite Felder)

    private struct Head: Decodable { let format: String; let version: Int }

    struct ManifestV1: Codable {
        var format: String
        var version: Int
        var appVersion: String
        var world: WorldV1
        var performance: PerformanceV1
        var voiceEngine: Int
        var channels: [Channel]
        var harmony: Harmony
        var magnet: Magnet
        /// Ab v2 Pflicht, in v1 nicht erlaubt.
        var inserts: [[InsertSlot?]]?
        /// Ab v3 Pflicht, davor nicht erlaubt.
        var sources: [InsertSlot?]?
    }

    struct WorldV1: Codable {
        var mode: String
        var networkID: String?
        var layer: String?
    }

    struct PerformanceV1: Codable {
        var chordVelocity: Double
        var bassVelocity: Double
        var melodyVelMax: Double
        var melodyTempo: Double
        var chordOctaveShift: Int
        var bassOctaveShift: Int
        var bassHoldMode: Bool
        var grid: String
        var bpm: Double
    }

    struct Channel: Codable, Equatable {
        var delay1Time, delay1Feedback, delay1Mix, delay1Pan: Float
        var delay2Time, delay2Feedback, delay2Mix, delay2Pan: Float
        var delay3Time, delay3Feedback, delay3Mix, delay3Pan: Float
        var reverbPreset: Int
        var reverbMix, channelVolume: Float
        var attack, decay, sustain, release: Float
        var filterCutoff, filterResonance: Float
        var waveform: Int
        var pan: Float
        var unisonVoices: Int
        var unisonDetune, unisonSpread: Float

        init(_ c: ChannelFXConfig) {
            delay1Time = c.delay1Time; delay1Feedback = c.delay1Feedback; delay1Mix = c.delay1Mix; delay1Pan = c.delay1Pan
            delay2Time = c.delay2Time; delay2Feedback = c.delay2Feedback; delay2Mix = c.delay2Mix; delay2Pan = c.delay2Pan
            delay3Time = c.delay3Time; delay3Feedback = c.delay3Feedback; delay3Mix = c.delay3Mix; delay3Pan = c.delay3Pan
            reverbPreset = c.reverbPreset; reverbMix = c.reverbMix; channelVolume = c.channelVolume
            attack = c.attack; decay = c.decay; sustain = c.sustain; release = c.release
            filterCutoff = c.filterCutoff; filterResonance = c.filterResonance
            waveform = Int(c.waveform.rawValue); pan = c.pan
            unisonVoices = c.unisonVoices; unisonDetune = c.unisonDetune; unisonSpread = c.unisonSpread
        }

        /// Prüft jeden Wert gegen den Bereich der Regler; `name` für die Meldung.
        func config(_ name: String) throws -> ChannelFXConfig {
            func r(_ v: Float, _ range: ClosedRange<Float>, _ f: String) throws -> Float {
                guard v.isFinite, range.contains(v) else { throw ProjectError.outOfRange("\(name).\(f)") }
                return v
            }
            guard (0...11).contains(reverbPreset) else { throw ProjectError.outOfRange("\(name).reverbPreset") }
            guard (1...3).contains(unisonVoices) else { throw ProjectError.outOfRange("\(name).unisonVoices") }
            guard let wave = UInt8(exactly: waveform).flatMap(Waveform.init(rawValue:)) else {
                throw ProjectError.outOfRange("\(name).waveform")
            }
            return ChannelFXConfig(
                delay1Time: try r(delay1Time, 0.001...2, "delay1Time"), delay1Feedback: try r(delay1Feedback, 0...1, "delay1Feedback"),
                delay1Mix: try r(delay1Mix, 0...1, "delay1Mix"), delay1Pan: try r(delay1Pan, -1...1, "delay1Pan"),
                delay2Time: try r(delay2Time, 0.001...2, "delay2Time"), delay2Feedback: try r(delay2Feedback, 0...1, "delay2Feedback"),
                delay2Mix: try r(delay2Mix, 0...1, "delay2Mix"), delay2Pan: try r(delay2Pan, -1...1, "delay2Pan"),
                delay3Time: try r(delay3Time, 0.001...2, "delay3Time"), delay3Feedback: try r(delay3Feedback, 0...1, "delay3Feedback"),
                delay3Mix: try r(delay3Mix, 0...1, "delay3Mix"), delay3Pan: try r(delay3Pan, -1...1, "delay3Pan"),
                reverbPreset: reverbPreset, reverbMix: try r(reverbMix, 0...1, "reverbMix"),
                channelVolume: try r(channelVolume, 0...1, "channelVolume"),
                attack: try r(attack, 0...1, "attack"), decay: try r(decay, 0.001...2, "decay"),
                sustain: try r(sustain, 0...1, "sustain"), release: try r(release, 0.1...4, "release"),
                filterCutoff: try r(filterCutoff, 0...1, "filterCutoff"),
                filterResonance: try r(filterResonance, 0...1, "filterResonance"),
                waveform: wave, pan: try r(pan, -1...1, "pan"),
                unisonVoices: unisonVoices, unisonDetune: try r(unisonDetune, 0...20, "unisonDetune"),
                unisonSpread: try r(unisonSpread, 0...1, "unisonSpread")
            )
        }
    }

    struct Harmony: Codable, Equatable {
        var chordTrigger, portalTrigger, cloudTrigger: Double
        var chordDensity, portalDensity, cloudDensity: Double
        var keyCenter: Int
        var voiceLeadingEnabled: Bool
        var energyLevel: Double
        var enableMaj7, enableM7, enableDom7, enableM7b5, enableDim7: Bool
        var enableMaj9, enable9, enableSus4, enable6, enableM9: Bool

        init(_ h: HarmonyConfig) {
            chordTrigger = h.chordTrigger; portalTrigger = h.portalTrigger; cloudTrigger = h.cloudTrigger
            chordDensity = h.chordDensity; portalDensity = h.portalDensity; cloudDensity = h.cloudDensity
            keyCenter = h.keyCenter; voiceLeadingEnabled = h.voiceLeadingEnabled; energyLevel = h.energyLevel
            enableMaj7 = h.enableMaj7; enableM7 = h.enableM7; enableDom7 = h.enableDom7
            enableM7b5 = h.enableM7b5; enableDim7 = h.enableDim7; enableMaj9 = h.enableMaj9
            enable9 = h.enable9; enableSus4 = h.enableSus4; enable6 = h.enable6; enableM9 = h.enableM9
        }

        func config() throws -> HarmonyConfig {
            func r(_ v: Double, _ range: ClosedRange<Double>, _ f: String) throws -> Double {
                guard v.isFinite, range.contains(v) else { throw ProjectError.outOfRange("harmony.\(f)") }
                return v
            }
            var h = HarmonyConfig()
            h.chordTrigger = try r(chordTrigger, 30...250, "chordTrigger")
            h.portalTrigger = try r(portalTrigger, 30...250, "portalTrigger")
            h.cloudTrigger = try r(cloudTrigger, 50...300, "cloudTrigger")
            h.chordDensity = try r(chordDensity, 10...100, "chordDensity")
            h.portalDensity = try r(portalDensity, 0...80, "portalDensity")
            h.cloudDensity = try r(cloudDensity, 0...80, "cloudDensity")
            guard (-1...11).contains(keyCenter) else { throw ProjectError.outOfRange("harmony.keyCenter") }
            h.keyCenter = keyCenter
            h.voiceLeadingEnabled = voiceLeadingEnabled
            h.energyLevel = try r(energyLevel, 0...1, "energyLevel")
            h.enableMaj7 = enableMaj7; h.enableM7 = enableM7; h.enableDom7 = enableDom7
            h.enableM7b5 = enableM7b5; h.enableDim7 = enableDim7; h.enableMaj9 = enableMaj9
            h.enable9 = enable9; h.enableSus4 = enableSus4; h.enable6 = enable6; h.enableM9 = enableM9
            return h
        }
    }

    struct Magnet: Codable, Equatable {
        var isEnabled: Bool
        var intensity: Double
        var rangeScale: Double

        init(_ m: HarmonicMagnetSettings) { isEnabled = m.isEnabled; intensity = m.intensity; rangeScale = m.rangeScale }

        func settings() throws -> HarmonicMagnetSettings {
            guard intensity.isFinite, (0...1).contains(intensity) else { throw ProjectError.outOfRange("magnet.intensity") }
            guard rangeScale.isFinite, (0.25...4).contains(rangeScale) else { throw ProjectError.outOfRange("magnet.rangeScale") }
            var m = HarmonicMagnetSettings()
            m.isEnabled = isEnabled; m.intensity = intensity; m.rangeScale = rangeScale
            return m
        }
    }

    // MARK: – Abbildung Dokument ↔ Manifest

    var manifest: ManifestV1 {
        let w: WorldV1
        switch world {
        case .explore(let id): w = WorldV1(mode: "explore", networkID: id, layer: nil)
        case .harmonyWeb(_, let layer): w = WorldV1(mode: "harmonyWeb", networkID: nil, layer: layer)
        }
        let p = performance
        return ManifestV1(
            format: Self.format, version: Self.version,
            appVersion: Self.appVersion,
            world: w,
            performance: PerformanceV1(chordVelocity: p.chordVelocity, bassVelocity: p.bassVelocity,
                                       melodyVelMax: p.melodyVelMax, melodyTempo: p.melodyTempo,
                                       chordOctaveShift: p.chordOctaveShift, bassOctaveShift: p.bassOctaveShift,
                                       bassHoldMode: p.bassHoldMode, grid: p.grid.rawValue, bpm: p.bpm),
            voiceEngine: voiceEngine.rawValue,
            channels: channels.map(Channel.init),
            harmony: Harmony(harmony),
            magnet: Magnet(magnet),
            inserts: inserts,
            sources: sources
        )
    }

    private init(world: World, manifest m: ManifestV1, hasInsertsKey: Bool = false, hasSourcesKey: Bool = false) throws {
        try Self.validate(world)
        self.world = world
        let p = m.performance
        func r(_ v: Double, _ range: ClosedRange<Double>, _ f: String) throws -> Double {
            guard v.isFinite, range.contains(v) else { throw ProjectError.outOfRange("performance.\(f)") }
            return v
        }
        var perf = Performance()
        perf.chordVelocity = try r(p.chordVelocity, 1...127, "chordVelocity")
        perf.bassVelocity = try r(p.bassVelocity, 1...127, "bassVelocity")
        perf.melodyVelMax = try r(p.melodyVelMax, 20...127, "melodyVelMax")
        perf.melodyTempo = try r(p.melodyTempo, 0.25...4, "melodyTempo")
        guard (-2...2).contains(p.chordOctaveShift) else { throw ProjectError.outOfRange("performance.chordOctaveShift") }
        guard (-2...2).contains(p.bassOctaveShift) else { throw ProjectError.outOfRange("performance.bassOctaveShift") }
        perf.chordOctaveShift = p.chordOctaveShift
        perf.bassOctaveShift = p.bassOctaveShift
        perf.bassHoldMode = p.bassHoldMode
        guard let grid = QuantizeGrid(rawValue: p.grid) else { throw ProjectError.outOfRange("performance.grid") }
        perf.grid = grid
        perf.bpm = try r(p.bpm, 40...240, "bpm")
        performance = perf
        guard let engine = SynthVoiceEngine(rawValue: m.voiceEngine) else { throw ProjectError.outOfRange("voiceEngine") }
        voiceEngine = engine
        guard m.channels.count == 4 else { throw ProjectError.outOfRange("channels") }
        channels = try m.channels.enumerated().map { try $0.element.config("channels[\($0.offset)]") }
        harmony = try m.harmony.config()
        magnet = try m.magnet.settings()
        switch m.version {
        case 1:
            // Auch `"inserts": null` ist in v1 ein Fehler (Feldanwesenheit).
            guard m.inserts == nil, !hasInsertsKey else { throw ProjectError.outOfRange("inserts (v1)") }
            inserts = Self.emptyRacks                                  // Migration: leere Racks
        default:
            guard let racks = m.inserts else { throw ProjectError.outOfRange("inserts") }
            inserts = racks
        }
        switch m.version {
        case 1, 2:
            guard m.sources == nil, !hasSourcesKey else { throw ProjectError.outOfRange("sources (v\(m.version))") }
            sources = Self.emptySources                                // Migration: eigener Synth
        default:
            guard let src = m.sources else { throw ProjectError.outOfRange("sources") }
            sources = src
        }
        try Self.validate(inserts, sources: sources)
    }

    /// Racks prüfen (Lesen und Schreiben): genau 4×4, nur `aufx`, Name,
    /// Zustand als Property-List-Dictionary innerhalb der Grenzen. Ob das
    /// Plugin installiert ist, ist lokal — kein Dokumentfehler (R8-3c).
    static func validate(_ racks: [[InsertSlot?]]) throws {
        try validate(racks, sources: emptySources)
    }

    /// Racks und Quellen gemeinsam (ein Zustandsbudget, R8-3d).
    static func validate(_ racks: [[InsertSlot?]], sources: [InsertSlot?]) throws {
        guard racks.count == rackChannels else { throw ProjectError.outOfRange("inserts") }
        guard sources.count == rackChannels else { throw ProjectError.outOfRange("sources") }
        var total = 0
        for (c, source) in sources.enumerated() {
            guard let source else { continue }
            let f = "sources[\(c)]"
            guard sourceChannels.contains(c) else { throw ProjectError.outOfRange(f) }
            guard source.type == instrumentType else { throw ProjectError.outOfRange("\(f).type") }
            total += try checkSlot(source, f)
        }
        for (c, rack) in racks.enumerated() {
            guard rack.count == rackSlots else { throw ProjectError.outOfRange("inserts[\(c)]") }
            for (i, slot) in rack.enumerated() {
                guard let slot else { continue }
                let f = "inserts[\(c)][\(i)]"
                guard slot.type == effectType else { throw ProjectError.outOfRange("\(f).type") }
                total += try checkSlot(slot, f)
            }
        }
        guard total <= maxStateBytesTotal else { throw ProjectError.outOfRange("inserts (Zustände gesamt)") }
    }

    /// Name und Zustand eines Slots; liefert die Zustandsgröße.
    private static func checkSlot(_ slot: InsertSlot, _ f: String) throws -> Int {
        guard !slot.name.isEmpty, slot.name.count <= 256 else { throw ProjectError.outOfRange("\(f).name") }
        guard let state = slot.state else { return 0 }
        guard state.count <= maxStateBytesPerSlot else { throw ProjectError.outOfRange("\(f).state (Größe)") }
        var plistFormat = PropertyListSerialization.PropertyListFormat.xml
        guard (try? PropertyListSerialization.propertyList(from: state, options: [], format: &plistFormat))
                is [String: Any], plistFormat == .binary else { throw ProjectError.outOfRange("\(f).state") }
        return state.count
    }

    init(world: World) { self.world = world }

    /// App-Version (nur Information, keine Prüfung).
    static var appVersion: String { HarmonyEngine3D.appVersion }
}

// MARK: – Zuletzt geöffnet (lokale App-Einstellung, nicht im Projekt)

enum RecentProjects {
    static let key = "he3d.recentProjects"
    static let limit = 10

    /// Vorne einfügen, Duplikate entfernen, auf `limit` kürzen.
    static func add(_ url: URL, defaults: UserDefaults = .standard) {
        var paths = (defaults.stringArray(forKey: key) ?? []).filter { $0 != url.path }
        paths.insert(url.path, at: 0)
        defaults.set(Array(paths.prefix(limit)), forKey: key)
    }

    /// Nur noch vorhandene Projekte (fehlende werden ausgeblendet).
    static func list(defaults: UserDefaults = .standard) -> [URL] {
        (defaults.stringArray(forKey: key) ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }
}
