import SwiftUI

// MARK: – TopRoundedRectangle
//
// Rechteck mit abgerundeten oberen Ecken und eckigen unteren — Ersatz für
// `UnevenRoundedRectangle(topLeadingRadius: r, bottomLeadingRadius: 0,
// bottomTrailingRadius: 0, topTrailingRadius: r)`, das erst ab macOS 13
// existiert (R8-0e, Plattformuntergrenze macOS 12). Kreisbögen wie dort;
// der Radius wird auf die halbe Breite/Höhe begrenzt.

struct TopRoundedRectangle: Shape {
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        let r = max(0, min(radius, rect.width / 2, rect.height / 2))
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.minX + r, y: rect.minY + r), radius: r,
                 startAngle: .degrees(180), endAngle: .degrees(270), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addArc(center: CGPoint(x: rect.maxX - r, y: rect.minY + r), radius: r,
                 startAngle: .degrees(270), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}
