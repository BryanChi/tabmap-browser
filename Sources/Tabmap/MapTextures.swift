import SwiftUI
import AppKit

// Fine textures for the tab map: film grain over the see-through background and the row panels,
// diagonal hatching on closed rows, and a dot grid on cards that have no thumbnail yet.
// Each is one small tile, made once, repeated across the surface and drawn at low opacity,
// so it costs nothing while scrolling.

enum MapTexture {
    case grain, hatch, dots

    /// The tile, made on first use and kept.
    var tile: NSImage {
        switch self {
        case .grain: return Self.grainTile
        case .hatch: return Self.hatchTile
        case .dots: return Self.dotsTile
        }
    }

    /// Random light and dark specks, one per screen pixel on a Retina display.
    private static let grainTile: NSImage = {
        let pixels = 192
        return tile(points: CGFloat(pixels) / 2, pixels: pixels) { ctx in
            var rng = SystemRandomNumberGenerator()
            for y in 0..<pixels {
                for x in 0..<pixels {
                    let light = Bool.random(using: &rng)
                    let alpha = CGFloat(Double.random(in: 0...1, using: &rng))
                    ctx.setFillColor(CGColor(gray: light ? 1 : 0, alpha: alpha * alpha))
                    ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
    }()

    /// Thin 45° lines, 7 points apart.
    private static let hatchTile: NSImage = {
        tile(points: 7, pixels: 14) { ctx in
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineWidth(1.4)
            ctx.setLineCap(.square)
            // The line and its two wrapped neighbours, so tiles join without seams.
            for shift in [-14.0, 0, 14] {
                ctx.move(to: CGPoint(x: shift, y: 0))
                ctx.addLine(to: CGPoint(x: shift + 14, y: 14))
            }
            ctx.strokePath()
        }
    }()

    /// One small dot every 8 points.
    private static let dotsTile: NSImage = {
        tile(points: 8, pixels: 16) { ctx in
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 6.5, y: 6.5, width: 3, height: 3))
        }
    }()

    private static func tile(points: CGFloat, pixels: Int, draw: (CGContext) -> Void) -> NSImage {
        guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return NSImage(size: NSSize(width: points, height: points)) }
        ctx.setShouldAntialias(true)
        draw(ctx)
        guard let image = ctx.makeImage() else { return NSImage(size: NSSize(width: points, height: points)) }
        return NSImage(cgImage: image, size: NSSize(width: points, height: points))
    }
}

/// A texture repeated to fill its frame. `opacity` is how strongly it shows.
struct TextureFill: View {
    let texture: MapTexture
    var opacity: Double
    /// Hatching and dots take this colour; grain keeps its own light and dark specks.
    var tint: Color = .primary

    var body: some View {
        let image = Image(nsImage: texture.tile).resizable(resizingMode: .tile)
        Group {
            if texture == .grain {
                image
            } else {
                tint.mask(image)
            }
        }
        .opacity(opacity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
