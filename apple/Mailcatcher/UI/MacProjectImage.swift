#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum MacProjectImage {
    static let maximumBytes = 64 * 1024

    static func load(_ url: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                throw ClientError("Mailcatcher couldn’t open that image.")
            }
            return try encode(source)
        }.value
    }

    // Redraw every image, even a small one. This removes metadata and caps the
    // decoded size before the logo reaches other devices.
    static func encode(_ source: CGImageSource) throws -> Data {
        guard let type = CGImageSourceGetType(source) as String?,
              [UTType.png.identifier, UTType.jpeg.identifier].contains(type) else {
            throw ClientError("Choose a PNG or JPEG image.")
        }
        guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw ClientError("Mailcatcher couldn’t read that image.") }
        guard width <= 12_000, height <= 12_000 else {
            throw ClientError("Choose an image up to 12,000 pixels on each side.")
        }
        let transparent = info[kCGImagePropertyHasAlpha] as? Bool ?? false
        for side in [256, 192, 128, 96, 64] {
            guard let image = render(source, side: side, transparent: transparent) else { continue }
            if let png = write(image, as: .png), png.count <= maximumBytes { return png }
            guard !transparent else { continue }
            for quality in [0.88, 0.72] {
                if let jpeg = write(image, as: .jpeg, quality: quality), jpeg.count <= maximumBytes { return jpeg }
            }
        }
        throw ClientError("Mailcatcher couldn’t shrink that image to 64 KB. Try a simpler one.")
    }

    private static func render(_ source: CGImageSource, side: Int, transparent: Bool) -> CGImage? {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side
        ] as [CFString: Any]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let alpha: CGImageAlphaInfo = transparent ? .premultipliedLast : .noneSkipLast
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    private static func write(_ image: CGImage, as type: UTType, quality: Double = 1) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let options = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary : nil
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
#endif
