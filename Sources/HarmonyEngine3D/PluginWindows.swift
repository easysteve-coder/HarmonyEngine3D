import AppKit
import AVFoundation
import CoreAudioKit
import SwiftUI

// MARK: – Bedienfenster der Plugins (R8-3b)
//
// Je verbundener Insert-Instanz höchstens ein `NSPanel`. Inhalt: das eigene
// Bedienfeld des Plugins (`requestViewController`), sonst eine allgemeine
// Parameterliste (z. B. Apple AUReverb2 liefert keins). Nur Main.
//
// Vertrag (Codex 4942c71):
//   – Gebunden an die tatsächlich verbundene Instanz (`EditorTarget`), nie
//     an den gewählten Wunsch.
//   – Der Rückruf von `requestViewController` (beliebiger Thread) wird
//     immer auf Main geprüft: ist die Instanz nicht mehr verbunden oder das
//     Fenster inzwischen geschlossen, wird er verworfen.
//   – Das Fenster schließt, wenn die Instanz entladen oder ersetzt wird,
//     nicht beim Weltwechsel.
//   – Jedes offene Fenster hält sein Ziel (und damit das `AVAudioUnit`
//     samt Bridge) bis nach Schließen und Lösen des Controllers (Codex
//     d8de31b): Graph und Modell geben ihre Verweise vorher ab.

final class PluginWindows: NSObject, PluginEditorWindows, NSWindowDelegate {

    /// Ist die Instanz noch verbunden? (vom Modell)
    var isConnected: (UInt64) -> Bool = { _ in false }
    /// Fenster zeigen; Tests ersetzen es (kein Fokus stehlen).
    var present: (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) }

    private var panels: [UInt64: NSPanel] = [:]
    private var parameterModels: [UInt64: PluginParameterModel] = [:]
    /// Ziel je offenem Fenster (Besitz bis zum Aufräumen).
    private var targets: [UInt64: InsertChain.EditorTarget] = [:]
    /// Nur Tests: Editor statt `requestViewController` liefern.
    var requestEditorForTest: ((InsertChain.EditorTarget, @escaping (NSViewController?) -> Void) -> Void)?
    /// Nur Tests: läuft beim Aufräumen nach `close()` und Lösen des
    /// Controllers, bevor das Ziel freigegeben wird.
    var duringCleanupForTest: ((UInt64) -> Void)?
    /// Offene Anforderungen je Instanz (Folgenummer gegen späte Rückrufe).
    private var pending: [UInt64: Int] = [:]
    private var requestSerial = 0

    func open(_ target: InsertChain.EditorTarget, title: String) {
        precondition(Thread.isMainThread)
        guard isConnected(target.instance), target.liveness.isAlive else { return }
        if let panel = panels[target.instance] { present(panel); return }
        guard pending[target.instance] == nil else { return }
        requestSerial += 1
        let serial = requestSerial
        pending[target.instance] = serial
        let box = TargetBox(target)
        let owner = WeakMain(self)
        // Rückruf auf beliebigem Thread: nur auf Main weiter, dort geprüft.
        let completion: @Sendable (NSViewController?) -> Void = { vc in
            let vcBox = ViewControllerBox(vc)
            DispatchQueue.main.async {
                guard let self = owner.value, self.pending[box.target.instance] == serial else { return }   // überholt/geschlossen
                self.pending[box.target.instance] = nil
                guard self.isConnected(box.target.instance),                               // Anzeige: verbunden
                      box.target.liveness.isAlive else { return }                          // Graph: nicht entladen
                self.show(box.target, title: title, editor: vcBox.vc)
            }
        }
        // Zwei explizite Zweige: der `map … ??`-Ausdruck brachte den Compiler
        // im strikten Modus zum Abbruch (Codex 66572bc).
        if let hook = requestEditorForTest {
            hook(target, completion)
        } else {
            target.unit.requestViewController(completionHandler: completion)
        }
    }

    func close(instance: UInt64) {
        precondition(Thread.isMainThread)
        pending[instance] = nil                                    // späten Rückruf verwerfen
        if let panel = panels.removeValue(forKey: instance) {
            panel.delegate = nil
            panel.close()
            cleanUp(panel, instance: instance)
        }
        parameterModels.removeValue(forKey: instance)?.stop()
        targets[instance] = nil                                    // erst jetzt: Besitz abgeben
    }

    /// Controller lösen, solange das Ziel noch gehalten wird.
    private func cleanUp(_ panel: NSPanel, instance: UInt64) {
        panel.contentViewController = nil
        duringCleanupForTest?(instance)
    }

    /// Nur Tests: läuft nach dem Aufbau, vor der letzten Prüfung.
    var afterBuildForTest: (() -> Void)?

    private func show(_ target: InsertChain.EditorTarget, title: String, editor: NSViewController?) {
        let content: NSViewController
        var parameterModel: PluginParameterModel?
        var size = NSSize(width: 420, height: 320)
        if let editor {
            content = editor
            let preferred = editor.preferredContentSize
            let fitting = editor.view.fittingSize
            if preferred.width > 50, preferred.height > 50 { size = preferred }
            else if fitting.width > 50, fitting.height > 50 { size = fitting }
            else if editor.view.frame.width > 50, editor.view.frame.height > 50 { size = editor.view.frame.size }
        } else {
            let model = PluginParameterModel(target: target)
            parameterModel = model
            content = NSHostingController(rootView: PluginParameterView(model: model))
        }
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.contentViewController = content
        panel.setContentSize(size)
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.center()
        // Aufbau (View laden) kann dauern; der Graph kann inzwischen entladen
        // haben. Erst jetzt eintragen und zeigen — sonst verwerfen.
        afterBuildForTest?()
        guard target.liveness.isAlive, isConnected(target.instance) else {
            panel.delegate = nil
            panel.contentViewController = nil
            parameterModel?.stop()
            return
        }
        panels[target.instance] = panel
        targets[target.instance] = target
        if let parameterModel { parameterModels[target.instance] = parameterModel }
        present(panel)
    }

    // Nutzer schließt: Fenster vergessen (nächstes Öffnen fordert neu an).
    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel,
              let id = panels.first(where: { $0.value === panel })?.key else { return }
        panels[id] = nil
        parameterModels.removeValue(forKey: id)?.stop()
        // Das Fenster schließt noch: Controller und Ziel erst danach lösen.
        let target = targets.removeValue(forKey: id)
        panel.delegate = nil
        DispatchQueue.main.async { [weak self] in
            withExtendedLifetime(target) {
                panel.contentViewController = nil
                self?.duringCleanupForTest?(id)
            }
        }
    }

    /// Nur Tests.
    func panelForTest(instance: UInt64) -> NSPanel? { panels[instance] }
    var panelCountForTest: Int { panels.count }
    func usesParameterListForTest(instance: UInt64) -> Bool { parameterModels[instance] != nil }

    private final class TargetBox: @unchecked Sendable {
        let target: InsertChain.EditorTarget
        init(_ t: InsertChain.EditorTarget) { target = t }
    }
    private final class ViewControllerBox: @unchecked Sendable {   // nur auf Main ausgepackt
        let vc: NSViewController?
        init(_ vc: NSViewController?) { self.vc = vc }
    }
}

/// Schwacher Verweis über eine Threadgrenze; ausgepackt nur auf Main.
private final class WeakMain<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

// MARK: – Allgemeine Parameterliste (Plugin ohne eigenes Bedienfeld)

final class PluginParameterModel: ObservableObject {
    struct Row: Identifiable {
        let id: AUParameterAddress
        let name: String
        let min: Float, max: Float
        let unit: String
        var value: Float
    }

    static let maxRows = 64
    @Published private(set) var rows: [Row] = []
    private let tree: AUParameterTree?
    private var token: AUParameterObserverToken?
    /// Marke der Instanz: nach dem Entladen keine Zugriffe mehr.
    private let liveness: InsertChain.Liveness
    /// Hält die Instanz (Bridge, Parameterbaum) bis zum Aufräumen — als
    /// Lebensdauer-Handle; das Modell selbst lebt und endet auf Main.
    private let owner: PluginHandle

    convenience init(target: InsertChain.EditorTarget) {
        self.init(owner: target.owner, liveness: target.liveness)
    }

    init(owner: PluginHandle, liveness: InsertChain.Liveness) {
        self.owner = owner
        self.liveness = liveness
        tree = owner.node.auAudioUnit.parameterTree
        let params = (tree?.allParameters ?? []).filter { $0.flags.contains(.flag_IsWritable) }.prefix(Self.maxRows)
        rows = params.map { Row(id: $0.address, name: $0.displayName, min: $0.minValue, max: $0.maxValue,
                                unit: $0.unitName ?? "", value: $0.value) }
        // Änderungen vom Plugin/Automation (beliebiger Thread) → Main. Auf
        // Main zählt der AKTUELLE Wert, nicht der mitgelieferte: ein
        // überholter Rückruf darf keinen alten Wert stehen lassen
        // (Codex 18d2769 P3).
        let owner = WeakMain(self)
        token = tree?.token(byAddingParameterObserver: { address, _ in
            DispatchQueue.main.async { owner.value?.refresh(address) }
        })
    }

    /// Anzeige auf den aktuellen Parameterwert setzen.
    func refresh(_ address: AUParameterAddress) {
        guard liveness.isAlive, let i = rows.firstIndex(where: { $0.id == address }),
              let param = tree?.parameter(withAddress: address) else { return }
        rows[i].value = param.value
    }

    /// Setzen und den übernommenen Wert zeigen (das Plugin kann runden; der
    /// eigene Beobachter wird für das eigene Setzen nicht benachrichtigt).
    func set(_ address: AUParameterAddress, _ value: Float) {
        guard liveness.isAlive, rows.contains(where: { $0.id == address }) else { return }
        tree?.parameter(withAddress: address)?.setValue(value, originator: token)
        refresh(address)
    }

    func stop() {
        if let token { tree?.removeParameterObserver(token) }
        token = nil
    }

    deinit { stop() }
}

struct PluginParameterView: View {
    @ObservedObject var model: PluginParameterModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(AppLanguage.text("strips.editor.generic")).font(.caption).foregroundColor(Color(white: 0.6))
                if model.rows.isEmpty {
                    Text(AppLanguage.text("strips.editor.noparams")).font(.caption).foregroundColor(.orange)
                }
                ForEach(model.rows) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(row.name).font(.caption).foregroundColor(.white)
                            Spacer()
                            Text(String(format: "%.2f %@", row.value, row.unit)).font(.caption2.monospacedDigit())
                                .foregroundColor(Color(white: 0.7))
                        }
                        Slider(value: Binding(get: { row.value }, set: { model.set(row.id, $0) }),
                               in: row.min...max(row.max, row.min + 0.0001))
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 360, minHeight: 240)
        .background(Color.black)
    }
}
