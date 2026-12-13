import SwiftUI
import CoreGraphics

// MARK: – Materialbausteine „Gebürstetes Studiogerät“ (R8-5c)
//
// Gestaltungsvertrag: docs/GESTALTUNG.md (übernommen aus Planarium
// `docs/GESTALTUNG.md`, Muster FoF `Docs/GUI_DESIGN_SYSTEM.md`). Code nach
// Planarium `Sources/Planarium/StudioMaterials.swift` und
// `HelmutChannelSurface.swift` (GPLv3, derselbe Autor; Herkunft in
// THIRD-PARTY-NOTICES.md).
//
// Dekor besitzt keine Abonnements, keine Timer und nimmt nie an
// Trefferprüfung teil. Texturen werden einmal deterministisch erzeugt.

enum StudioMaterials {
    static let labelSize: CGFloat = 10
    static let maximumBrushOpacity = 0.025
    static let wearOpacity = 0.02

    // Gehäuse / Modulrahmen
    static let darkMetalTop = Color(red: 0.20, green: 0.20, blue: 0.215)
    static let darkMetalBottom = Color(red: 0.12, green: 0.12, blue: 0.13)
    // Parametergruppe
    static let aluminiumTop = Color(red: 0.79, green: 0.775, blue: 0.74)
    static let aluminiumBottom = Color(red: 0.62, green: 0.605, blue: 0.575)
    // Arbeitsbereich
    static let gridWell = Color(red: 0.085, green: 0.085, blue: 0.095)
    // Anzeige
    static let displayGlass = Color(red: 0.035, green: 0.035, blue: 0.04)
    // Taster
    static let plasticKey = Color(red: 0.15, green: 0.15, blue: 0.165)
    static let controlRaised = Color(red: 0.22, green: 0.225, blue: 0.24)
    // Schrift
    static let inkOnLight = Color(red: 0.07, green: 0.07, blue: 0.08)
    static let secondaryInk = Color(red: 0.17, green: 0.17, blue: 0.18)
    static let primaryOnDark = Color(red: 0.85, green: 0.80, blue: 0.68)
    static let secondaryOnDark = Color.white.opacity(0.58)

    // Funktionsrollen (wie Planarium): Instrument Violett, Insert Blau.
    static let instrument = Color(red: 0.57, green: 0.31, blue: 0.75)
    static let insert = Color(red: 0.25, green: 0.43, blue: 0.72)
    static let amber = Color(red: 1.00, green: 0.55, blue: 0.00)
    static let amberText = Color(red: 1.00, green: 0.65, blue: 0.10)
    static let meter = Color(red: 0.41, green: 0.82, blue: 0.48)
    static let warning = Color(red: 1.00, green: 0.62, blue: 0.20)
    static let error = Color(red: 1.00, green: 0.36, blue: 0.30)

    enum Metal: Hashable { case darkMetal, lightAluminium }
}

/// Einmal erzeugte Bürstungskacheln (128 × 64 pt je Maßstab), nur Main.
enum StudioTextureCache {
    private struct Key: Hashable { let metal: StudioMaterials.Metal; let scale: Double }
    nonisolated(unsafe) private static var images: [Key: CGImage] = [:]
    nonisolated(unsafe) private(set) static var generations = 0

    static func image(_ metal: StudioMaterials.Metal, scale: CGFloat) -> CGImage? {
        precondition(Thread.isMainThread)
        let scale = scale.isFinite ? max(1, min(4, scale)) : 1
        let key = Key(metal: metal, scale: Double(scale))
        if let image = images[key] { return image }
        let width = Int(128 * scale), height = Int(64 * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var seed: UInt64 = metal == .darkMetal ? 0x51C101 : 0xA10101
        for y in 0..<height {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let light = seed & 1 == 0
            let alpha = Double((seed >> 24) % 100) / 100
                * (metal == .darkMetal ? 0.018 : StudioMaterials.maximumBrushOpacity)
            context.setFillColor(CGColor(red: light ? 1 : 0, green: light ? 1 : 0, blue: light ? 1 : 0, alpha: alpha))
            context.fill(CGRect(x: 0, y: y, width: width, height: 1))
        }
        // Wenige Gebrauchsspuren in Bürstungsrichtung.
        for row in 0..<5 {
            let y = (row * 23 + 11) % height
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: StudioMaterials.wearOpacity))
            context.fill(CGRect(x: (row * 47) % width, y: y, width: width / 3, height: 1))
        }
        guard let image = context.makeImage() else { return nil }
        images[key] = image
        generations += 1
        return image
    }
}

/// Gebürstete Metallfläche mit heller Ober- und dunkler Unterkante.
struct StudioMetalSurface: View {
    let metal: StudioMaterials.Metal
    @Environment(\.displayScale) private var scale
    var body: some View {
        let aluminium = metal == .lightAluminium
        ZStack {
            LinearGradient(colors: aluminium ? [StudioMaterials.aluminiumTop, StudioMaterials.aluminiumBottom]
                                             : [StudioMaterials.darkMetalTop, StudioMaterials.darkMetalBottom],
                           startPoint: .top, endPoint: .bottom)
            if let image = StudioTextureCache.image(metal, scale: scale) {
                Image(decorative: image, scale: scale).resizable(resizingMode: .tile)
            }
            VStack(spacing: 0) {
                Color.white.opacity(aluminium ? 0.45 : 0.18).frame(height: 1)
                Spacer(minLength: 0)
                Color.black.opacity(0.35).frame(height: 1)
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Ruhige dunkle Einlassung mit oberer Schattenkante (Arbeitsbereich).
struct StudioWell: View {
    var cornerRadius: CGFloat = 4
    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(LinearGradient(colors: [StudioMaterials.gridWell, Color(red: 0.115, green: 0.115, blue: 0.125)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(
                LinearGradient(colors: [.black.opacity(0.7), .white.opacity(0.10)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Versenktes dunkles Anzeigeglas.
struct StudioGlass: View {
    var cornerRadius: CGFloat = 3
    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius).fill(StudioMaterials.displayGlass)
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(
                LinearGradient(colors: [.black, .white.opacity(0.24)], startPoint: .topLeading, endPoint: .bottomTrailing),
                lineWidth: 1))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Gewölbter Kunststoff, Licht oben links; gedrückt sichtbar tiefer.
struct StudioPlastic: View {
    var tint: Color = StudioMaterials.plasticKey
    var pressed = false
    var cornerRadius: CGFloat = 3
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        shape.fill(tint)
            .overlay(shape.fill(LinearGradient(colors: [.clear, .black.opacity(0.14)], startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(
                LinearGradient(colors: pressed ? [.black.opacity(0.75), .white.opacity(0.15)]
                                               : [.white.opacity(0.38), .black.opacity(0.65)],
                               startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Taster aus Kunststoff (einzelne Knöpfe).
struct StudioKeyStyle: ButtonStyle {
    var tint: Color = StudioMaterials.plasticKey
    var active = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(.white)
            .background(StudioPlastic(tint: tint, pressed: configuration.isPressed || active))
            .offset(y: configuration.isPressed ? 1 : 0)
    }
}

/// Teil eines Platzes (Bedienfeld, Wahl, Entfernen): drückt nur sich selbst.
struct StudioSlotPartStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .offset(y: configuration.isPressed ? 1 : 0)
            .background { if configuration.isPressed { StudioPlastic(tint: .black.opacity(0.22), pressed: true) } }
    }
}

/// Klare, durchscheinende Kappe über rotem Feld (nur Notaus).
struct StudioPanicCap: View {
    var pressed: Bool
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        ZStack(alignment: .topLeading) {
            shape.fill(pressed ? Color(red: 0.84, green: 0.055, blue: 0.035) : Color(red: 0.66, green: 0.055, blue: 0.035))
            shape.fill(LinearGradient(colors: [.white.opacity(pressed ? 0.06 : 0.14), .clear, .black.opacity(0.24)],
                                      startPoint: .topLeading, endPoint: .bottomTrailing))
            shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.8), .white.opacity(0.12), .black.opacity(0.8)],
                                              startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: pressed ? 1 : 2)
            Capsule().fill(Color.white.opacity(0.55)).frame(width: 18, height: 2).padding(5)
        }
        .padding(.top, pressed ? 2 : 0).padding(.bottom, pressed ? 0 : 2)
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Notaus-Taster: Klarkappe, behält die Farbe auch in inaktiven Fenstern.
struct StudioPanicStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(.white)
            .background(StudioPanicCap(pressed: configuration.isPressed))
    }
}

/// Gravierte Beschriftung auf Alu (dunkle Schrift, Großbuchstaben).
struct StudioEngraving: View {
    let text: String
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .tracking(0.6)
            .foregroundColor(StudioMaterials.inkOnLight)
    }
}

/// Cockpit-Platte über der Welt: gebürstetes Anthrazit, Lichtkante oben,
/// Schatten. `opacity` < 1 lässt die Welt dezent durchscheinen.
struct StudioPanelBackground: View {
    var cornerRadius: CGFloat = 14
    var opacity: Double = 1
    var body: some View {
        StudioMetalSurface(metal: .darkMetal)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .opacity(opacity)
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(
                LinearGradient(colors: [.white.opacity(0.22), .black.opacity(0.7)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1))
            .shadow(color: .black.opacity(0.6), radius: 18, y: 4)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// Leuchtdiode in Fassung: dunkler Ring, aus = dunkles Glas mit Farbstich,
/// an = Farbe mit Glanzpunkt oben links und weichem Schein.
struct StudioLED: View {
    let color: Color
    let isOn: Bool
    var size: CGFloat = 12
    var body: some View {
        ZStack {
            Circle().fill(Color.black.opacity(0.7))
                .frame(width: size + 4, height: size + 4)
                .overlay(Circle().strokeBorder(
                    LinearGradient(colors: [.black.opacity(0.8), .white.opacity(0.22)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
            Circle().fill(isOn ? color : color.opacity(0.16))
                .frame(width: size, height: size)
                .shadow(color: isOn ? color.opacity(0.85) : .clear, radius: size * 0.45)
            Circle().fill(Color.white.opacity(isOn ? 0.55 : 0.12))
                .frame(width: size * 0.32, height: size * 0.32)
                .offset(x: -size * 0.18, y: -size * 0.18)
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
