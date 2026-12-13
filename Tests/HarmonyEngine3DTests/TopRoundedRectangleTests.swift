import XCTest
import SwiftUI
@testable import HarmonyEngine3D

// MARK: – TopRoundedRectangle (R8-0e)
//
// Die Ersatzform für macOS 12 muss genauso aussehen wie das Original
// `UnevenRoundedRectangle` (nur ab macOS 13 verfügbar, daher Weiche).
// Verglichen werden gerasterte Masken in den Maßen der beiden Kopfzeilen.

final class TopRoundedRectangleTests: XCTestCase {

    private func mask(_ path: Path, size: CGSize) -> [UInt8] {
        let w = Int(size.width), h = Int(size.height)
        var pixels = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue)!
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.addPath(path.cgPath)
            ctx.fillPath()
        }
        return pixels
    }

    func test_matchesUnevenRoundedRectangle_forBothHeaders() throws {
        guard #available(macOS 13.0, *) else { throw XCTSkip("Original erst ab macOS 13") }
        for (radius, size) in [(CGFloat(14), CGSize(width: 420, height: 60)),
                               (CGFloat(10), CGSize(width: 260, height: 36))] {
            let rect = CGRect(origin: .zero, size: size)
            let original = UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: 0,
                                                  bottomTrailingRadius: 0, topTrailingRadius: radius)
                .path(in: rect)   // Standardstil, wie im Produkt bis 3.9.13
            let replacement = TopRoundedRectangle(radius: radius).path(in: rect)
            let a = mask(original, size: size), b = mask(replacement, size: size)
            let differing = zip(a, b).filter { abs(Int($0) - Int($1)) > 64 }.count
            print("[R8-0e] Radius \(radius): \(differing) Pixel Abweichung")
            XCTAssertLessThanOrEqual(differing, 4,
                                     "Radius \(radius): \(differing) Pixel weichen sichtbar ab")
        }
    }
}
