import SwiftUI
import AppKit

// MARK: – AppDelegate
// Sorgt dafür dass die App beim Start sofort aktiv wird
// und Tastatureingaben (⌘E, Tab, etc.) empfangen kann.

class DesignerAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        WindowDefaultSize.apply(width: 1200, height: 820)
        print("✅ [Designer] App aktiviert – Tastatur bereit")
    }

    /// Beenden löst alle gehaltenen Noten und hält die Clock an (R8-1d).
    func applicationWillTerminate(_ notification: Notification) {
        MIDIManager.shared.shutdown()
    }
}

// MARK: – Startgröße des Fensters (R8-0e)
//
// Ersatz für den Szenen-Modifier `.defaultSize` (erst ab macOS 13; eine
// Verfügbarkeitsweiche lässt `SceneBuilder` nicht zu). Wirkt nur, solange
// macOS für das Fenster noch keinen gespeicherten Rahmen hat — danach gilt
// wie bisher die vom Nutzer gewählte Größe.
enum WindowDefaultSize {
    static func apply(width: CGFloat, height: CGFloat) {
        DispatchQueue.main.async {
            guard let window = NSApp.windows.first(where: { $0.canBecomeMain }) else { return }
            let name = window.frameAutosaveName
            if !name.isEmpty,
               UserDefaults.standard.string(forKey: "NSWindow Frame \(name)") != nil {
                return
            }
            window.setContentSize(NSSize(width: width, height: height))
            window.center()
        }
    }
}

// MARK: – Entry Point

@main
struct DesignerApp: App {

    @NSApplicationDelegateAdaptor(DesignerAppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("Harmony Designer Kit") {
            DesignerCanvasView()
                .frame(minWidth: 900, minHeight: 600)
        }
        .windowStyle(.hiddenTitleBar)
        // Mindestgröße kommt aus `.frame(minWidth:minHeight:)` (Standard-
        // verhalten von WindowGroup); `.windowResizability` und `.defaultSize`
        // gibt es erst ab macOS 13 (R8-0e) — Startgröße: WindowDefaultSize.
        // Genau ein Fenster (R8-1d): MIDI-Ausgang und Gamepad sind Singletons;
        // ein zweiter Canvas spielte über dieselben Noten und Buttons.
        // Schließen beendet die App nicht (wie bisher), nur „Neues Fenster“ entfällt.
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
