import SwiftUI

// MARK: – Steuerungsübersicht (PS5 DualSense)
//
//  Einblenden:  OPTIONS-Taste (☰) am Controller  oder  Klick auf Overlay
//  Ausblenden:  nochmal OPTIONS drücken  oder  irgendwo klicken

struct ControlsOverlay: View {

    // Callback zum Schließen – ContentView übergibt Closure, die FlightController setzt.
    var onDismiss: () -> Void = {}

    // Farben passend zum Cockpit
    private let amber   = Color(red:1.0,  green:0.72, blue:0.10)
    private let chordC  = Color(red:0.4,  green:0.8,  blue:1.0)
    private let bassC   = Color(red:1.0,  green:0.55, blue:0.1)
    private let melodyC = Color(red:0.1,  green:0.85, blue:0.9)
    private let stickC  = Color(red:0.85, green:0.4,  blue:1.0)
    private let redC    = Color(red:1.0,  green:0.25, blue:0.25)

    var body: some View {
        ZStack {
            // ── Hintergrund ───────────────────────────────────────────────
            Color.black.opacity(0.82)
                .ignoresSafeArea()
                .onTapGesture { onDismiss() }

            VStack(spacing: 0) {

                // ── Header ────────────────────────────────────────────────
                HStack {
                    HStack(spacing: 12) {
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 26))
                            .foregroundColor(amber)
                        Text("controls.title", bundle: .module)
                            .font(.system(size: 28, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        Text("OPTIONS", bundle: .module)
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(.white.opacity(0.5))
                        optionsIcon
                        Text("controls.close.hint", bundle: .module)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(.white.opacity(0.4))
                    }
                }
                .padding(.horizontal, 36)
                .padding(.top, 30)
                .padding(.bottom, 24)

                // ── Hauptbereich ──────────────────────────────────────────
                HStack(alignment: .top, spacing: 0) {

                    // ── Linke Label-Spalte ────────────────────────────────
                    VStack(alignment: .trailing, spacing: 0) {
                        Spacer().frame(height: 10)
                        labelBlock(buttons: ["L2"],              desc: "controls.l2.desc",    color: bassC)
                        labelBlock(buttons: ["L1"],              desc: "controls.l1.desc",    color: melodyC)
                        Spacer().frame(height: 32)
                        labelBlock(buttons: ["controls.lstick.button"],
                                   desc: "controls.lstick.desc",
                                   color: stickC)
                        Spacer().frame(height: 18)
                        labelBlock(buttons: ["controls.l3.button"], desc: "controls.l3.desc",    color: stickC)
                        Spacer().frame(height: 18)
                        labelBlock(buttons: ["controls.dpad.button"], desc: "controls.dpad.desc", color: bassC)
                        labelBlock(buttons: ["controls.dpad.lr.button"], desc: "controls.dpad.lr.desc", color: amber)
                    }
                    .frame(width: 210)
                    .padding(.trailing, 16)

                    // ── Controller-Zeichnung ──────────────────────────────
                    PS5Diagram()
                        .frame(width: 520, height: 400)

                    // ── Rechte Label-Spalte ───────────────────────────────
                    VStack(alignment: .leading, spacing: 0) {
                        Spacer().frame(height: 10)
                        labelBlock(buttons: ["R2"],                    desc: "controls.r2.desc",       color: bassC,   right: true)
                        labelBlock(buttons: ["R1"],                    desc: "controls.r1.desc",       color: melodyC, right: true)
                        Spacer().frame(height: 32)
                        labelBlock(buttons: ["controls.rstick.button"], desc: "controls.rstick.desc",
                                   color: .white, right: true)
                        Spacer().frame(height: 18)
                        labelBlock(buttons: ["controls.r3.button"],    desc: "controls.r3.desc",       color: bassC,   right: true)
                        Spacer().frame(height: 18)
                        labelBlock(buttons: ["△"],                     desc: "controls.triangle.desc", color: redC,    right: true)
                        Spacer().frame(height: 18)
                        labelBlock(buttons: ["OPTIONS  ☰"],           desc: "controls.options.desc",  color: amber,   right: true)
                    }
                    .frame(width: 210)
                    .padding(.leading, 16)
                }

                // ── MIDI-Kanal-Legende ─────────────────────────────────────
                HStack(spacing: 36) {
                    midiLegend("controls.midi.ch1", color: chordC)
                    midiLegend("controls.midi.ch2", color: bassC)
                    midiLegend("controls.midi.ch3", color: melodyC)
                    midiLegend("controls.midi.ch4", color: stickC)
                }
                .padding(.horizontal, 22).padding(.vertical, 10)
                .background(StudioGlass(cornerRadius: 6))
                .padding(.top, 24)
                .padding(.bottom, 30)
            }
            .background(
                StudioMetalSurface(metal: .darkMetal)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.22), .black.opacity(0.6)],
                                       startPoint: .top, endPoint: .bottom), lineWidth: 1))
                    .shadow(color: .black.opacity(0.75), radius: 40)
            )
            .padding(.horizontal, 44)
            .padding(.vertical, 32)
            .onTapGesture { onDismiss() }
        }
    }

    // ── Hilfsfunktionen ───────────────────────────────────────────────────

    // buttons: Literal-Strings (Button-Bezeichner: L2, R1 etc.) — kein Lookup nötig.
    // desc:    LocalizedStringKey → wird in Localizable.strings aufgelöst.
    @ViewBuilder
    private func labelBlock(buttons: [String], desc: LocalizedStringKey,
                             color: Color, right: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            if right {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(buttons, id: \.self) { btn in
                        Text(LocalizedStringKey(btn), bundle: .module)  // Lookup → Fallback auf btn wenn kein Key
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                            .foregroundColor(color)
                    }
                    Text(desc, bundle: .module)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(.white.opacity(0.60))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 20)
            } else {
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    ForEach(buttons, id: \.self) { btn in
                        Text(LocalizedStringKey(btn), bundle: .module)  // Lookup → Fallback auf btn wenn kein Key
                            .font(.system(size: 16, weight: .bold, design: .monospaced))
                            .foregroundColor(color)
                    }
                    Text(desc, bundle: .module)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(.white.opacity(0.60))
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.bottom, 20)
            }
        }
    }

    private func midiLegend(_ label: LocalizedStringKey, color: Color) -> some View {
        HStack(spacing: 9) {
            Circle()
                .fill(color)
                .frame(width: 13, height: 13)
                .shadow(color: color.opacity(0.8), radius: 5)
            Text(label, bundle: .module)
                .font(.system(size: 15, weight: .semibold, design: .monospaced))
                .foregroundColor(color.opacity(0.90))
        }
    }

    private var optionsIcon: some View {
        Text("☰", bundle: .module)
            .font(.system(size: 14))
            .foregroundColor(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.14)))
    }
}

// MARK: – PS5 DualSense Zeichnung (R8-5c)
//
// Gehäuse, Lage der Tasten und Lichtführung nach Planarium
// `ControllerStageView` (Geometrie im 420 × 260-Raum, GPLv3, derselbe Autor;
// THIRD-PARTY-NOTICES.md). Statisch, ein `Canvas`: geformter Kunststoff,
// versenkte Sticks und Touchpad, plastische Kappen mit Glanz oben links.
// Belegte Tasten tragen ihre Funktionsfarbe, unbelegte bleiben grau.

private struct PS5Diagram: View {

    private let bassC   = Color(red:1.0, green:0.55, blue:0.1)
    private let melodyC = Color(red:0.1, green:0.85, blue:0.9)
    private let stickC  = Color(red:0.85, green:0.4,  blue:1.0)
    private let amber   = Color(red:1.0, green:0.72, blue:0.1)
    private let redC    = Color(red:1.0, green:0.25, blue:0.25)

    private static let space = CGSize(width: 420, height: 260)

    private enum Face { case triangle, circle, cross, square }

    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width / Self.space.width, size.height / Self.space.height)
            let dx = (size.width - Self.space.width * s) / 2, dy = (size.height - Self.space.height * s) / 2
            func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: dx + (x - w / 2) * s, y: dy + (y - h / 2) * s, width: w * s, height: h * s)
            }
            let transform = CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: dx, ty: dy)
            body(&ctx, Self.outline.applying(transform), s: s)

            // Trigger und Schultertasten
            cap(&ctx, r(92, 18, 76, 20), round: false, tint: bassC, label: "L2", s: s)
            cap(&ctx, r(328, 18, 76, 20), round: false, tint: bassC, label: "R2", s: s)
            cap(&ctx, r(92, 44, 76, 14), round: false, tint: melodyC, label: "L1", s: s)
            cap(&ctx, r(328, 44, 76, 14), round: false, tint: melodyC, label: "R1", s: s)
            // Steuerkreuz: ↑ Bass-Hold, ← → Harmonienetz; ↓ unbelegt
            cap(&ctx, r(100, 90, 22, 24), round: false, tint: bassC, label: "▲", s: s)
            cap(&ctx, r(100, 134, 22, 24), round: false, tint: nil, label: "▼", s: s)
            cap(&ctx, r(78, 112, 24, 22), round: false, tint: amber, label: "◀", s: s)
            cap(&ctx, r(122, 112, 24, 22), round: false, tint: amber, label: "▶", s: s)
            // Symboltasten: △ = alle Noten aus
            face(&ctx, r(320, 88, 28, 28), .triangle, tint: redC, s: s)
            face(&ctx, r(344, 112, 28, 28), .circle, tint: nil, s: s)
            face(&ctx, r(320, 136, 28, 28), .cross, tint: nil, s: s)
            face(&ctx, r(296, 112, 28, 28), .square, tint: nil, s: s)
            // Create / Options / PS
            cap(&ctx, r(140, 66, 12, 22), round: false, tint: nil, label: nil, s: s)
            cap(&ctx, r(280, 66, 12, 22), round: false, tint: amber, label: nil, s: s)
            well(&ctx, Path(roundedRect: r(210, 88, 124, 64), cornerRadius: 10 * s), s: s)
            text(&ctx, "TOUCHPAD", at: CGPoint(x: r(210, 88, 1, 1).midX, y: r(210, 88, 1, 1).midY), size: 8 * s,
                 color: .white.opacity(0.28))
            cap(&ctx, r(210, 176, 18, 18), round: true, tint: nil, label: "PS", s: s)
            // Sticks: links Akkordtöne (+ L3 +8va), rechts Blick (+ R3 Bremse)
            stick(&ctx, r(158, 168, 62, 62), tint: stickC, label: "L", s: s, arrows: true)
            stick(&ctx, r(262, 168, 62, 62), tint: .white, label: "R", s: s, arrows: false)
            text(&ctx, "L3 +8va", at: CGPoint(x: r(158, 212, 1, 1).midX, y: r(158, 212, 1, 1).midY), size: 9 * s,
                 color: stickC, weight: .bold)
            text(&ctx, "R3 Bremse", at: CGPoint(x: r(262, 212, 1, 1).midX, y: r(262, 212, 1, 1).midY), size: 9 * s,
                 color: bassC, weight: .bold)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Geformter Kunststoff: weicher Schatten, oben heller, Griffe dunkler,
    /// helle Kante oben.
    private func body(_ ctx: inout GraphicsContext, _ shape: Path, s: CGFloat) {
        let box = shape.boundingRect
        ctx.fill(shape.offsetBy(dx: 0, dy: 12 * s), with: .color(.black.opacity(0.28)))
        ctx.fill(shape.offsetBy(dx: 0, dy: 5 * s), with: .color(.black.opacity(0.32)))
        ctx.fill(shape, with: .color(Color(white: 0.165)))
        var inner = ctx
        inner.clip(to: shape)
        for step in 0..<4 {
            let k = CGFloat(step) / 4
            inner.fill(Path(ellipseIn: CGRect(x: box.minX + box.width * (0.04 + 0.1 * k), y: box.minY - box.height * (0.45 - 0.1 * k),
                                              width: box.width * (0.92 - 0.2 * k), height: box.height * (1.0 - 0.22 * k))),
                       with: .color(.white.opacity(0.016)))
            inner.fill(Path(ellipseIn: CGRect(x: box.minX - box.width * (0.25 - 0.05 * k), y: box.minY + box.height * (0.55 + 0.08 * k),
                                              width: box.width * (1.5 - 0.1 * k), height: box.height * 0.9)),
                       with: .color(.black.opacity(0.04)))
        }
        ctx.stroke(shape.offsetBy(dx: 0, dy: 1.2 * s), with: .color(.black.opacity(0.45)), lineWidth: 1.5)
        ctx.stroke(shape, with: .color(.white.opacity(0.13)), lineWidth: 1.2)
    }

    /// Ins Gehäuse versenkt: dunkle Mulde, deren Unterkante Licht fängt.
    private func well(_ ctx: inout GraphicsContext, _ shape: Path, s: CGFloat) {
        ctx.fill(shape, with: .color(.black.opacity(0.32)))
        ctx.stroke(shape.offsetBy(dx: 0, dy: 1.4 * s), with: .color(.white.opacity(0.07)), lineWidth: 1.2)
    }

    /// Erhabene Kappe: Schatten, graues Plastik, Funktionsfarbe, Glanz.
    private func cap(_ ctx: inout GraphicsContext, _ rect: CGRect, round: Bool, tint: Color?, label: String?, s: CGFloat) {
        let make: (CGRect) -> Path = { round ? Path(ellipseIn: $0) : Path(roundedRect: $0, cornerRadius: min(4 * s, $0.height / 2)) }
        ctx.fill(make(rect.offsetBy(dx: 0, dy: 2.6 * s)), with: .color(.black.opacity(0.55)))
        ctx.fill(make(rect), with: .color(Color(white: 0.235)))
        if let tint {
            ctx.fill(make(rect), with: .color(tint.opacity(0.62)))
            ctx.stroke(make(rect), with: .color(tint.opacity(0.95)), lineWidth: max(1, 1.2 * s))
        }
        let g = round ? CGRect(x: rect.minX + rect.width * 0.18, y: rect.minY + rect.height * 0.08, width: rect.width * 0.64, height: rect.height * 0.4)
                      : CGRect(x: rect.minX + 2, y: rect.minY + 1.5, width: rect.width - 4, height: rect.height * 0.45)
        ctx.fill(round ? Path(ellipseIn: g) : Path(roundedRect: g, cornerRadius: min(4 * s, g.height / 2)),
                 with: .color(.white.opacity(0.075)))
        if let label {
            text(&ctx, label, at: CGPoint(x: rect.midX, y: rect.midY), size: max(7, min(rect.height * 0.5, 10 * s)),
                 color: tint == nil ? .white.opacity(0.5) : .white.opacity(0.95), weight: .bold)
        }
    }

    /// Symboltaste mit gestrichenem Zeichen.
    private func face(_ ctx: inout GraphicsContext, _ rect: CGRect, _ face: Face, tint: Color?, s: CGFloat) {
        cap(&ctx, rect, round: true, tint: tint, label: nil, s: s)
        let c = CGPoint(x: rect.midX, y: rect.midY), k = rect.width * 0.22
        var p = Path()
        switch face {
        case .cross:
            p.move(to: CGPoint(x: c.x - k, y: c.y - k)); p.addLine(to: CGPoint(x: c.x + k, y: c.y + k))
            p.move(to: CGPoint(x: c.x + k, y: c.y - k)); p.addLine(to: CGPoint(x: c.x - k, y: c.y + k))
        case .circle: p.addEllipse(in: CGRect(x: c.x - k, y: c.y - k, width: 2 * k, height: 2 * k))
        case .square: p.addRect(CGRect(x: c.x - k, y: c.y - k, width: 2 * k, height: 2 * k))
        case .triangle:
            p.move(to: CGPoint(x: c.x, y: c.y - k * 1.1)); p.addLine(to: CGPoint(x: c.x + k * 1.1, y: c.y + k * 0.8))
            p.addLine(to: CGPoint(x: c.x - k * 1.1, y: c.y + k * 0.8)); p.closeSubpath()
        }
        ctx.stroke(p, with: .color(tint == nil ? .white.opacity(0.45) : .white), lineWidth: max(1.2, 1.6 * s))
    }

    /// Versenkter Stick mit gewölbter Kappe und Daumenmulde.
    private func stick(_ ctx: inout GraphicsContext, _ rect: CGRect, tint: Color, label: String, s: CGFloat, arrows: Bool) {
        well(&ctx, Path(ellipseIn: rect), s: s)
        ctx.stroke(Path(ellipseIn: rect), with: .color(tint.opacity(0.85)), lineWidth: max(1.2, 1.6 * s))
        let knob = rect.width * 0.62
        let k = CGRect(x: rect.midX - knob / 2, y: rect.midY - knob / 2, width: knob, height: knob)
        ctx.fill(Path(ellipseIn: k.offsetBy(dx: 0, dy: 3.5 * s)), with: .color(.black.opacity(0.55)))
        ctx.fill(Path(ellipseIn: k), with: .color(Color(white: 0.27)))
        ctx.fill(Path(ellipseIn: k), with: .color(tint.opacity(0.35)))
        ctx.fill(Path(ellipseIn: k.insetBy(dx: knob * 0.16, dy: knob * 0.16).offsetBy(dx: 0, dy: knob * 0.03)),
                 with: .color(.black.opacity(0.16)))
        ctx.fill(Path(ellipseIn: CGRect(x: k.minX + knob * 0.24, y: k.minY + knob * 0.08, width: knob * 0.52, height: knob * 0.26)),
                 with: .color(.white.opacity(0.13)))
        text(&ctx, label, at: CGPoint(x: k.midX, y: k.midY), size: 12 * s, color: .white.opacity(0.9), weight: .bold)
        if arrows {
            let d = rect.width * 0.5 + 5 * s
            for (dx, dy, a) in [(0.0, -1.0, "▲"), (0.0, 1.0, "▼"), (-1.0, 0.0, "◀"), (1.0, 0.0, "▶")] {
                text(&ctx, a, at: CGPoint(x: rect.midX + CGFloat(dx) * d, y: rect.midY + CGFloat(dy) * d),
                     size: 6 * s, color: tint.opacity(0.85))
            }
        }
    }

    private func text(_ ctx: inout GraphicsContext, _ string: String, at point: CGPoint, size: CGFloat,
                      color: Color, weight: Font.Weight = .semibold) {
        ctx.draw(Text(verbatim: string).font(.system(size: size, weight: weight, design: .monospaced)).foregroundColor(color),
                 at: point, anchor: .center)
    }

    /// Umriss: breite Oberseite, zwei Griffe, Steg dazwischen (Planarium).
    private static let outline: Path = {
        var path = Path()
        path.move(to: CGPoint(x: 120, y: 30))
        path.addLine(to: CGPoint(x: 300, y: 30))
        path.addCurve(to: CGPoint(x: 400, y: 120), control1: CGPoint(x: 370, y: 30), control2: CGPoint(x: 395, y: 70))
        path.addCurve(to: CGPoint(x: 360, y: 248), control1: CGPoint(x: 408, y: 180), control2: CGPoint(x: 400, y: 245))
        path.addCurve(to: CGPoint(x: 296, y: 210), control1: CGPoint(x: 330, y: 252), control2: CGPoint(x: 312, y: 228))
        path.addCurve(to: CGPoint(x: 124, y: 210), control1: CGPoint(x: 260, y: 196), control2: CGPoint(x: 160, y: 196))
        path.addCurve(to: CGPoint(x: 60, y: 248), control1: CGPoint(x: 108, y: 228), control2: CGPoint(x: 90, y: 252))
        path.addCurve(to: CGPoint(x: 20, y: 120), control1: CGPoint(x: 20, y: 245), control2: CGPoint(x: 12, y: 180))
        path.addCurve(to: CGPoint(x: 120, y: 30), control1: CGPoint(x: 25, y: 70), control2: CGPoint(x: 50, y: 30))
        path.closeSubpath()
        return path
    }()
}
