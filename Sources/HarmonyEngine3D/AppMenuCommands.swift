import SwiftUI
import AppKit
import UniformTypeIdentifiers
import HarmonyShared
import HarmonyTime

// MARK: – Menüleiste (R8-UI-1)
//
// App Layer: die macOS-Menüleiste. Sie ersetzt keine Panels, sondern macht
// Laden und Fensteraufruf erreichbar, ohne die eine Seite weiter zu füllen.
//
//   Welt     – Tonales Netzwerk (Explore, wirkt sofort)
//              Weltmodus und HarmonyWeb-Karte (wirken sofort, R8-UI-3)
//              Karte importieren…, Importordner im Finder
//   Klang    – Alle Noten aus (Panic, ⌘.)
//   Fenster  – Einstellungen (⌘,) und Mixer (⌥⌘M) als eigene Fenster
//              (`ToolWindows`, AppKit, macOS 12), Steuerungsübersicht (⌘/).
//              Weitere Fenster folgen (Konzept `docs/WINDOWS_CONCEPT.md`).
//
// Kein SceneKit; Zustand nur über `AppSettings` (Main) und den
// `FlightController` (Panel-Schalter). Texte über `AppLanguage.text`, weil
// die Menüleiste keine SwiftUI-Locale-Umgebung erbt.

struct AppMenuCommands: Commands {
    let flightController: FlightController
    let stopAll: () -> Void
    let worldStatus: WorldStatus
    let reloadWorld: () -> Void
    let model: AppModel

    var body: some Commands {
        // Ablage: Projekte (R8-UI-4).
        CommandGroup(replacing: .newItem) {
            ProjectMenuContent(model: model)
        }
        CommandGroup(replacing: .saveItem) {
            Button(AppLanguage.text("menu.file.save")) { ProjectMenuContent.save(model, asNew: false) }
                .keyboardShortcut("s", modifiers: .command)
            Button(AppLanguage.text("menu.file.saveas")) { ProjectMenuContent.save(model, asNew: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
        }

        CommandGroup(replacing: .appSettings) {
            Button(AppLanguage.text("menu.window.settings")) { ToolWindows.shared.show(.settings) }
                .keyboardShortcut(",", modifiers: .command)
        }

        CommandMenu(AppLanguage.text("menu.world")) {
            WorldMenuContent(settings: AppSettings.shared, world: worldStatus, reloadWorld: reloadWorld)
        }

        CommandMenu(AppLanguage.text("menu.sound")) {
            Button(AppLanguage.text("menu.sound.panic")) { stopAll() }
                .keyboardShortcut(".", modifiers: .command)
            Divider()
            GridMenuContent(settings: AppSettings.shared)
        }

        CommandGroup(before: .windowList) {
            Button(AppLanguage.text("menu.window.mixer")) { ToolWindows.shared.show(.mixer) }
                .keyboardShortcut("m", modifiers: [.command, .option])
            Button(AppLanguage.text("menu.window.strips")) { ToolWindows.shared.show(.channelStrips) }
                .keyboardShortcut("k", modifiers: [.command, .option])
            Button(AppLanguage.text("menu.window.controls")) { flightController.showControlsOverlay.toggle() }
                .keyboardShortcut("/", modifiers: .command)
            Divider()
        }
    }
}

/// Raster für Akkorde und Bass (R8-2c).
private struct GridMenuContent: View {
    @ObservedObject var settings: AppSettings
    var body: some View {
        Picker(AppLanguage.text("menu.sound.grid"), selection: $settings.midi.quantizeGrid) {
            ForEach(QuantizeGrid.allCases, id: \.self) { g in
                Text(AppLanguage.text("settings.grid.\(g.rawValue)")).tag(g)
            }
        }
    }
}

/// Inhalt des Welt-Menüs; beobachtet die Einstellungen für die Häkchen.
private struct WorldMenuContent: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var world: WorldStatus
    let reloadWorld: () -> Void

    var body: some View {
        let explore = settings.worldSelection.mode == .explore

        // Tonales Netzwerk — live, nur im Explore-Modus wirksam.
        Picker(AppLanguage.text("menu.world.network"), selection: $settings.harmony.networkIndex) {
            ForEach(NetworkParser.definitions, id: \.index) { def in
                Text("\(def.emoji)  \(def.name)").tag(def.index)
            }
        }
        .disabled(!explore)

        Divider()

        Text(AppLanguage.text("menu.world.mode.hint"))
        choice(AppLanguage.text("menu.world.mode.explore"), on: explore) {
            settings.worldSelection.mode = .explore
        }
        Menu(AppLanguage.text("menu.world.harmonyweb")) {
            ForEach(HarmonyWebMapCatalog.allCases) { map in
                let on = !explore && settings.worldSelection.externalMapFileName == nil
                    && !settings.worldSelection.usesProjectMap && settings.worldSelection.harmonyWebMap == map
                choice(map.displayName, on: on) {
                    select { $0.mode = .harmonyWeb; $0.harmonyWebMap = map; $0.externalMapFileName = nil; $0.usesProjectMap = false }
                }
            }
            let imported = RuntimeMapImportStore.listImportedMaps()
            if !imported.isEmpty {
                Divider()
                ForEach(imported) { entry in
                    let on = !explore && !settings.worldSelection.usesProjectMap
                        && settings.worldSelection.externalMapFileName == entry.fileName
                    choice(entry.displayName, on: on) {
                        select { $0.mode = .harmonyWeb; $0.externalMapFileName = entry.fileName; $0.usesProjectMap = false }
                    }
                    .disabled(!entry.isLoadable)
                }
            }
        }

        // Ebene der geladenen Karte (live, R8-UI-3).
        if world.layerChoiceAvailable(for: AppModel.worldRequest(for: settings.worldSelection,
                                                                 projectMap: world.request.projectMap)) {
            Menu(AppLanguage.text("menu.world.layer")) {
                let shown = world.request
                ForEach(world.info.availableLayers, id: \.self) { layer in
                    choice(layer, on: world.info.layer == layer) {
                        // Beim Schreiben erneut prüfen: Karte der Liste noch geladen und gewählt.
                        if let sel = world.selecting(layer: layer, shownFor: shown, in: settings.worldSelection) {
                            settings.worldSelection = sel
                        }
                    }
                }
            }
        }
        Button(AppLanguage.text("menu.world.reload")) { reloadWorld() }

        Divider()

        Button(AppLanguage.text("menu.world.import")) { importMap() }
            .keyboardShortcut("o", modifiers: [.command, .shift])
        Button(AppLanguage.text("menu.world.reveal")) {
            if let dir = RuntimeMapImportStore.ensureImportDirectoryExists() {
                NSWorkspace.shared.activateFileViewerSelecting([dir])
            }
        }
    }

    /// Weltauswahl als ganzen Wert schreiben: ein Wechsel, nie ein Zwischen-
    /// stand aus Modus ohne Karte (R8-UI-3).
    private func select(_ change: (inout RuntimeWorldSelection) -> Void) {
        var sel = settings.worldSelection
        change(&sel)
        settings.worldSelection = sel
    }

    /// Menüpunkt mit Häkchen (Toggle im Menü); Auswählen setzt, Abwählen nicht.
    private func choice(_ title: String, on: Bool, select: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { on }, set: { if $0 { select() } }))
    }

    /// Dateiauswahl → Kopie in den Importordner → als Welt gewählt.
    private func importMap() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.message = AppLanguage.text("menu.world.import.message")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switch RuntimeMapImportStore.importMap(from: url) {
        case .success(let fileName):
            select { $0.mode = .harmonyWeb; $0.externalMapFileName = fileName; $0.usesProjectMap = false }
            alert(AppLanguage.text("menu.world.import.done"), AppLanguage.text("settings.world.switch.desc"))
        case .failure(let error):
            let detail: String
            switch error {
            case .notJSON: detail = AppLanguage.text("menu.world.import.notjson")
            case .noImportDirectory: detail = RuntimeMapImportStore.importDirectoryDisplayPath()
            case .invalid(let message): detail = message
            }
            alert(AppLanguage.text("menu.world.import.failed"), detail)
        }
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.runModal()
    }
}

// MARK: – Ablage: Projekte (R8-UI-4)

struct ProjectMenuContent: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button(AppLanguage.text("menu.file.new")) { Self.report(model.newProject()) }
            .keyboardShortcut("n", modifiers: .command)
        Button(AppLanguage.text("menu.file.open")) { Self.open(model) }
            .keyboardShortcut("o", modifiers: .command)
        Menu(AppLanguage.text("menu.file.recent")) {
            ForEach(RecentProjects.list(), id: \.self) { url in
                Button(url.deletingPathExtension().lastPathComponent) { Self.report(model.openProject(at: url)) }
            }
        }
    }

    static func open(_ model: AppModel) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true          // .he3d ist ein Ordner (ohne App-Bundle)
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.message = AppLanguage.text("menu.file.open.message")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        report(model.openProject(at: url))
    }

    static func save(_ model: AppModel, asNew: Bool) {
        // ⌘S: genau der geöffnete/zuletzt gesicherte Stand darf ersetzt werden.
        if !asNew, let url = model.projectURL, let fingerprint = model.projectFingerprint {
            reportSave(model.saveProject(to: url, mode: .replace(fingerprint))); return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (model.projectURL?.deletingPathExtension().lastPathComponent
                                      ?? AppLanguage.text("menu.file.untitled")) + ".he3d"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension != ProjectDocument.fileExtension { url.appendPathExtension(ProjectDocument.fileExtension) }
        // Zustimmung an den Stand binden, der jetzt am Ziel liegt (Codex
        // c165785): frei → nur Neuanlage; belegt → nur genau dieses Paket.
        guard FileManager.default.fileExists(atPath: url.path) else {
            reportSave(model.saveProject(to: url, mode: .createNew)); return
        }
        let fingerprint: ProjectDocument.PackageFingerprint
        do { fingerprint = try ProjectDocument.fingerprint(of: url) }
        catch { report(.failure(.document(error as? ProjectDocument.ProjectError ?? .notReplaceable(url.lastPathComponent)))); return }
        // Immer selbst rückfragen, auch wenn das Panel schon gefragt hat: ob
        // es fragte, hängt vom Stand bei seiner Bestätigung ab (kann frei
        // gewesen sein). Die Zustimmung gilt genau dem eben erfassten Stand
        // (Codex-Nachprüfung 68c2235, P2).
        guard confirmReplace(url) else { return }
        reportSave(model.saveProject(to: url, mode: .replace(fingerprint)))
    }

    private static func confirmReplace(_ url: URL) -> Bool {
        let a = NSAlert()
        a.messageText = String(format: AppLanguage.text("menu.file.replace.title"), url.lastPathComponent)
        a.informativeText = AppLanguage.text("menu.file.replace.info")
        a.addButton(withTitle: AppLanguage.text("menu.file.replace.ok"))
        a.addButton(withTitle: AppLanguage.text("menu.file.replace.cancel"))
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Sichern: Fehler wie sonst; Erfolg mit Hinweisen zeigt diese (Codex
    /// 9cb306b P2: ausgelassener Effektzustand darf nicht still bleiben).
    static func reportSave(_ result: Result<[String], AppModel.ProjectFailure>) {
        switch result {
        case .failure(let e): report(.failure(e))
        case .success(let notes) where !notes.isEmpty:
            let a = NSAlert()
            a.messageText = AppLanguage.text("menu.file.saved.notes")
            a.informativeText = notes.joined(separator: "\n")
            a.runModal()
        case .success: break
        }
    }

    static func report(_ result: Result<Void, AppModel.ProjectFailure>) {
        guard case .failure(let e) = result else { return }
        let a = NSAlert()
        a.messageText = AppLanguage.text("menu.file.failed")
        a.informativeText = e.description
        a.runModal()
    }
}
