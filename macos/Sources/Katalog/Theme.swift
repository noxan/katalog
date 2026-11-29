import SwiftUI
import CoreImage

// System semantic colors — follow the OS light/dark theme.
enum Theme {
    static let bg = Color(nsColor: .windowBackgroundColor)
    static let surface = Color(nsColor: .underPageBackgroundColor)
    static let text = Color.primary
    static let subtle = Color.secondary
    static let accent = Color.accentColor

    static let spacing: CGFloat = 20
    static let radius: CGFloat = 10
    static let coverWidth: CGFloat = 150
    static let coverHeight: CGFloat = coverWidth * 1.5
}

private let heroColorCache = NSCache<NSString, NSColor>()
private let heroContext = CIContext()

/// Cover's average color, darkened so white text always reads on it. nil if the cover can't be read.
/// Cached per path; run off the main actor.
func heroColor(forCover path: String) -> NSColor? {
    if let hit = heroColorCache.object(forKey: path as NSString) { return hit }
    guard let image = CIImage(contentsOf: URL(fileURLWithPath: path)),
          let avg = CIFilter(name: "CIAreaAverage", parameters: [
              kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent)])?.outputImage
    else { return nil }
    var px = [UInt8](repeating: 0, count: 4)
    heroContext.render(avg, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0
    NSColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
        .getHue(&h, saturation: &s, brightness: &b, alpha: nil)
    // ponytail: fixed caps instead of real contrast math; good enough for white text.
    let color = NSColor(hue: h, saturation: min(s, 0.7), brightness: min(b, 0.5), alpha: 1)
    heroColorCache.setObject(color, forKey: path as NSString)
    return color
}
