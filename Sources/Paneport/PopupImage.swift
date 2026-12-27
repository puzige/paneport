import Foundation
import CoreGraphics
import ImageIO

/// No desktop crop or scaled thumbnail fallback. Decode only the exact
/// Retina surface described by the current controller report.
struct PopupImage {
    let image: CGImage
    // Keep one premultiplied surface for both presentation and hit testing.
    // Transparent corners of a menu must not forward a click to the app below.
    private let surface: CGContext
    init?(_ image: CGImage) {
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let rendered = ctx.makeImage() else { return nil }
        self.surface = ctx
        self.image = rendered
    }

    func accepts(_ point: CGPoint) -> Bool {
        guard point.x >= 0, point.y >= 0, let pixels = surface.data,
              point.x * 2 < CGFloat(image.width), point.y * 2 < CGFloat(image.height) else { return false }
        let offset = Int(point.y * 2) * surface.bytesPerRow + Int(point.x * 2) * 4 + 3
        return pixels.load(fromByteOffset: offset, as: UInt8.self) >= 32
    }

    static func read(_ file: FileHandle, for item: RemotePopup) throws -> PopupImage? {
        guard item.valid else { return nil }
        let width = item.box.width * 2, height = item.box.height * 2
        var bytes = Data()
        while let more = try file.read(upToCount: 65536), !more.isEmpty {
            guard bytes.count + more.count <= width * height * 5 + 65536 else { return nil }
            bytes.append(more)
        }
        guard bytes.count >= 33, bytes.starts(with: [137,80,78,71,13,10,26,10]),
              bytes[16..<20].reduce(0, { ($0 << 8) | Int($1) }) == width,
              bytes[20..<24].reduce(0, { ($0 << 8) | Int($1) }) == height,
              let src = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetStatus(src) == .statusComplete,
              let image = CGImageSourceCreateImageAtIndex(src, 0,
                  [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height else { return nil }
        return PopupImage(image)
    }
}
