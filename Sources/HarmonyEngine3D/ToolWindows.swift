import SwiftUI
import AppKit

// MARK: – Werkzeugfenster (R8-UI-2, macOS 12)
//
// Eigene Fenster ohne SwiftUI-`Window`-Szene (die gibt es erst ab macOS 13):
// klassisches AppKit-`NSWindow`, dessen Inhalt eine SwiftUI-Ansicht über
// `NSHostingController` ist. So arbeiten Mac-Apps seit jeher; die Mindest-
// version bleibt macOS 12.
//
// Vertrag:
//   – Je Art höchstens ein Fenster; erneutes Öffnen holt es nach vorn.
//     Schließen versteckt es nur (Zustand und Position bleiben,
//     `setFrameAutosaveName` merkt die Position über Neustarts).
//   – Kein SceneKit in Werkzeugfenstern: die Welt hat genau ein Fenster
//     (R8-0a). Inhalte lesen/schreiben dieselben Modelle wie die Overlays
//     (`AppSettings`), Noten nur über das Notenbuch.
//   – Nur Main-Thread (Menü, Tastatur, Overlay-Knöpfe).
//   – Die Overlays in der Welt bleiben als Schnellzugriff im Flug.

final class ToolWindows {

    enum Kind: String, CaseIterable {
        case mixer, settings, channelStrips

        var titleKey: String {
            switch self {
            case .mixer:    return "menu.window.mixer.title"
            case .settings: return "menu.window.settings.title"
            case .channelStrips: return "menu.window.strips.title"
            }
        }
    }

    static let shared = ToolWindows()

    init() {}

    private var windows: [Kind: NSWindow] = [:]

    /// Inhalt je Art; gesetzt vom App Layer (`AppModel`), weil manche
    /// Ansichten Modelle brauchen (z. B. MIDI-Eingang).
    var content: [Kind: (_ close: @escaping () -> Void) -> AnyView] = [:]

    func isVisible(_ kind: Kind) -> Bool { windows[kind]?.isVisible ?? false }

    func show(_ kind: Kind) {
        precondition(Thread.isMainThread, "Werkzeugfenster nur auf Main")
        if let w = windows[kind] {
            w.makeKeyAndOrderFront(nil)
            return
        }
        guard let make = content[kind] else { return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        let lang = UserDefaults.standard.string(forKey: "he3d.ui.language") ?? AppLanguage.german.rawValue
        let root = make { [weak window] in window?.performClose(nil) }
            .environment(\.locale, Locale(identifier: lang))
            .padding(12)
            .background(Color.black)
        window.contentViewController = NSHostingController(rootView: root)
        window.title = AppLanguage.text(kind.titleKey)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("he3d.window.\(kind.rawValue)")
        if !window.setFrameUsingName("he3d.window.\(kind.rawValue)") { window.center() }
        windows[kind] = window
        window.makeKeyAndOrderFront(nil)
    }

    func toggle(_ kind: Kind) {
        if isVisible(kind) { windows[kind]?.performClose(nil) } else { show(kind) }
    }

    /// Nur Tests: Fenster einer Art (falls erzeugt).
    func windowForTest(_ kind: Kind) -> NSWindow? { windows[kind] }
}
