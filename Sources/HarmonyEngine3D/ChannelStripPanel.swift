import SwiftUI

// MARK: – Kanalzüge-Fenster (R8-3a)
//
// Vier Kanalzüge nebeneinander, je vier Insert-Slots. Ein Slot: Effekt
// wählen (Menü nach Hersteller), Zustand (lädt / aktiv / nicht verfügbar mit
// Grund), entfernen. Unten die gemeldete Latenz (nicht ausgeglichen).
// Ohne internen Synth ausgegraut. Optik: Studiogerät (StudioMaterials). Kein Zugriff auf den Renderpfad: alles
// über `ChannelStripModel` → Steuerseite der Engine.

struct ChannelStripPanel: View {
    @ObservedObject var model: ChannelStripModel
    /// Quelle je Kanal (R8-3d).
    @ObservedObject var sources: ChannelSourceModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(AppLanguage.text("strips.title").uppercased())
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundColor(StudioMaterials.primaryOnDark)
                Spacer(minLength: 0)
            }
            if model.commitStalled {
                notice(AppLanguage.text("project.stalled"), color: StudioMaterials.warning)
            }
            if !model.isAvailable {
                notice(AppLanguage.text("strips.unavailable"), color: StudioMaterials.warning)
            }
            HStack(alignment: .top, spacing: 8) {
                ForEach(0..<4, id: \.self) { ch in strip(ch) }
            }
            .disabled(!model.isAvailable)
            .opacity(model.isAvailable ? 1 : 0.45)
            Text(AppLanguage.text("strips.note"))
                .font(.system(size: 10)).foregroundColor(StudioMaterials.secondaryOnDark)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(StudioMetalSurface(metal: .darkMetal))
        .onAppear { model.loadCatalogIfNeeded(); sources.loadCatalogIfNeeded() }
    }

    private func notice(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium)).foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioGlass())
    }

    /// Kanalzug: Namensglas oben, Alu-Körper mit Quelle und Inserts.
    private func strip(_ ch: Int) -> some View {
        let strip = model.strips[ch]
        return VStack(alignment: .leading, spacing: 0) {
            Text(ChannelStripModel.channelNames[ch])
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(StudioMaterials.amberText)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 24)
                .background(StudioGlass())
                .padding(6)
            VStack(alignment: .leading, spacing: 5) {
                StudioEngraving(text: AppLanguage.text("source.title"))
                source(ch)
                StudioEngraving(text: AppLanguage.text("strips.inserts")).padding(.top, 4)
                ForEach(0..<InsertChain.maxSlots, id: \.self) { i in slot(ch, i, strip.slots[i]) }
                if let error = strip.error {
                    statusText(error, color: StudioMaterials.error)
                }
                if strip.error != nil
                    || strip.slots.contains(where: { if case .unavailable = $0.display { return true }; return false }) {
                    Button { model.retry(channel: ch) } label: {
                        Text(AppLanguage.text("strips.retry")).font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 8).frame(minHeight: 22)
                    }
                    .buttonStyle(StudioKeyStyle())
                }
                Text(String(format: AppLanguage.text("strips.latency"), strip.latency * 1000))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(StudioMaterials.meter)
                    .frame(maxWidth: .infinity, minHeight: 20)
                    .background(StudioGlass())
                    .padding(.top, 2)
            }
            .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 8)
            .background(StudioMetalSurface(metal: .lightAluminium))
        }
        .frame(width: 204, alignment: .topLeading)
        .background(StudioWell(cornerRadius: 5))
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func slot(_ ch: Int, _ i: Int, _ slot: ChannelStripModel.Slot) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            StudioSlotRow(
                title: slot.plugin?.name ?? AppLanguage.text("strips.empty"),
                tint: slot.plugin == nil ? StudioMaterials.controlRaised : StudioMaterials.insert,
                isEmpty: slot.plugin == nil,
                canOpen: slot.editor != nil,
                canRemove: slot.plugin != nil,
                open: { model.openEditor(channel: ch, slot: i) },
                remove: { model.set(channel: ch, slot: i, plugin: nil) }
            ) {
                ForEach(manufacturers, id: \.self) { maker in
                    Menu(maker) {
                        ForEach(model.catalog.filter { $0.manufacturer == maker }) { entry in
                            Button(entry.name) { model.set(channel: ch, slot: i, plugin: entry) }
                        }
                    }
                }
            }
            status(slot.display, wanted: slot.plugin?.name)
        }
    }

    /// Quelle: eigener Synth oder Instrument (alle Kanäle).
    @ViewBuilder private func source(_ ch: Int) -> some View {
        let src = sources.sources[ch]
        VStack(alignment: .leading, spacing: 2) {
            if ChannelSourceModel.selectableChannels.contains(ch) {
                StudioSlotRow(
                    title: src.plugin?.name ?? AppLanguage.text("source.synth"),
                    symbol: "pianokeys",
                    tint: src.plugin == nil ? StudioMaterials.controlRaised : StudioMaterials.instrument,
                    isEmpty: false,
                    canOpen: src.editor != nil,
                    canRemove: false,
                    choiceDisabled: sources.isBusy(ch) || model.commitInFlight,   // nur die Wahl, nicht der Editor
                    open: { sources.openEditor(channel: ch) },
                    remove: {}
                ) {
                    Button(AppLanguage.text("source.synth")) { sources.choose(channel: ch, plugin: nil) }
                    Divider()
                    ForEach(instrumentMakers, id: \.self) { maker in
                        Menu(maker) {
                            ForEach(sources.catalog.filter { $0.manufacturer == maker }) { entry in
                                Button(entry.name) { sources.choose(channel: ch, plugin: entry) }
                            }
                        }
                    }
                }
            } else {
                Text(AppLanguage.text("source.synth")).font(.system(size: 11)).foregroundColor(StudioMaterials.inkOnLight)
            }
            switch src.display {
            case .synth, .active:
                EmptyView()
            case .loading(let name):
                statusText(String(format: AppLanguage.text("source.loading"), name), color: .yellow)
            case .unavailable(let reason):
                statusText(reason, color: StudioMaterials.warning)
            }
        }
    }

    private var instrumentMakers: [String] {
        var seen = Set<String>()
        return sources.catalog.map(\.manufacturer).filter { seen.insert($0).inserted }
    }

    /// Farbiger Zustand auf Alu nur im dunklen Glas (Kontrast).
    private func statusText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium)).foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(StudioGlass())
    }

    /// `wanted`: gewählter Effekt; weicht der verbundene ab (Auftrag nicht
    /// übernommen), wird dessen Name gezeigt.
    @ViewBuilder private func status(_ display: ChannelStripModel.SlotDisplay, wanted: String?) -> some View {
        switch display {
        case .empty:
            if wanted != nil { statusText(AppLanguage.text("strips.notconnected"), color: StudioMaterials.warning) }
        case .loading:
            statusText(AppLanguage.text("strips.loading"), color: .yellow)
        case .active(let name):
            statusText(name == wanted ? AppLanguage.text("strips.active")
                                      : String(format: AppLanguage.text("strips.active.other"), name),
                       color: StudioMaterials.meter)
        case .unavailable(let reason):
            statusText(reason, color: StudioMaterials.warning)
        }
    }

    private var manufacturers: [String] {
        var seen = Set<String>()
        return model.catalog.map(\.manufacturer).filter { seen.insert($0).inserted }
    }
}

/// Platz im Kanalzug (Quelle oder Insert): Kunststofftaster mit Name und
/// Wahlmenü, daneben Bedienfeld und Entfernen. Gestaltung nach Planarium
/// `StudioInsertRow`; ohne Ein/Aus (HE3D-Inserts haben keinen Bypass).
struct StudioSlotRow<Choices: View>: View {
    let title: String
    var symbol: String? = nil
    let tint: Color
    let isEmpty: Bool
    let canOpen: Bool
    let canRemove: Bool
    var choiceDisabled = false
    let open: () -> Void
    let remove: () -> Void
    @ViewBuilder let choices: () -> Choices

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                choices()
            } label: {
                HStack(spacing: 5) {
                    if let symbol { Image(systemName: symbol).font(.system(size: 10)) }
                    Text(title)
                        .font(.system(size: 11, weight: isEmpty ? .regular : .semibold))
                        .lineLimit(1).truncationMode(.tail)
                }
                .foregroundColor(isEmpty ? Color.white.opacity(0.6) : .white)
                .padding(.horizontal, 7)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(maxWidth: .infinity, minHeight: 28)
            .disabled(choiceDisabled)
            .help(title)
            if canOpen {
                divider
                Button(action: open) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 10))
                        .frame(width: 24, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(StudioSlotPartStyle())
                .help(AppLanguage.text("strips.editor.open"))
            }
            if canRemove {
                divider
                Button(action: remove) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .frame(width: 22, height: 28).contentShape(Rectangle())
                }
                .buttonStyle(StudioSlotPartStyle())
                .help(AppLanguage.text("strips.remove"))
            }
        }
        .foregroundColor(.white)
        .frame(height: 28)
        .background(StudioPlastic(tint: tint))
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    private var divider: some View {
        Rectangle().fill(Color.black.opacity(0.35)).frame(width: 1, height: 18)
    }
}
