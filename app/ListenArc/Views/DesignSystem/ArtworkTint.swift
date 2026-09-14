import SwiftUI
import UIKit

/// The player's ground: the artwork's average color, darkened toward ink until
/// white text on it holds 7:1.
@MainActor
enum ArtworkTint {
    private static var cache: [String: Color] = [:]
    static let fallback = Color(red: 0x0F / 255, green: 0x12 / 255, blue: 0x33 / 255)

    static func color(for url: String?) async -> Color {
        guard let url, let remote = URL(string: url) else { return fallback }
        if let cached = cache[url] { return cached }
        let pixels = 64
        var image = ArtworkCache.image(for: url, pixelSize: pixels)
        if image == nil {
            image = await ArtworkLoader.image(from: remote, pixelSize: pixels)
        }
        guard let image, let average = averageColor(of: image) else { return fallback }
        let color = playerGround(from: average)
        cache[url] = color
        return color
    }

    /// Mixes toward ink (#0F1233) until relative luminance is at most 0.1,
    /// which gives white text at least 7:1.
    nonisolated static func playerGround(
        from rgb: (red: Double, green: Double, blue: Double)
    ) -> Color {
        let ink = (red: 0x0F / 255.0, green: 0x12 / 255.0, blue: 0x33 / 255.0)
        var mix = 0.35
        var current = blend(rgb, ink, mix)
        while luminance(current) > 0.1, mix < 1 {
            mix += 0.05
            current = blend(rgb, ink, mix)
        }
        return Color(red: current.red, green: current.green, blue: current.blue)
    }

    nonisolated static func averageColor(
        of image: UIImage
    ) -> (red: Double, green: Double, blue: Double)? {
        guard let cgImage = image.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Double(pixel[0]) / 255, Double(pixel[1]) / 255, Double(pixel[2]) / 255)
    }

    private nonisolated static func blend(
        _ a: (red: Double, green: Double, blue: Double),
        _ b: (red: Double, green: Double, blue: Double), _ t: Double
    ) -> (red: Double, green: Double, blue: Double) {
        (a.red + (b.red - a.red) * t, a.green + (b.green - a.green) * t,
         a.blue + (b.blue - a.blue) * t)
    }

    private nonisolated static func luminance(
        _ c: (red: Double, green: Double, blue: Double)
    ) -> Double {
        func linear(_ v: Double) -> Double {
            v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.red) + 0.7152 * linear(c.green) + 0.0722 * linear(c.blue)
    }
}
