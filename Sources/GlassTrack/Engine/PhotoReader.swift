import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Gets photos ready for the solver, which reads only plain, upright image files.
enum PhotoReader {
    /// Formats COLMAP reads itself.
    private static let plain: Set<String> = ["jpg", "jpeg", "png", "tif", "tiff", "bmp", "webp"]
    /// Phone and camera formats that are converted first.
    private static let others: Set<String> = ["heic", "heif", "avif", "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2"]

    static func isPhoto(_ url: URL) -> Bool {
        let e = url.pathExtension.lowercased()
        return plain.contains(e) || others.contains(e)
    }

    /// Upright size and zoom: photos that differ here weren't taken with the same lens setting.
    struct Info: Hashable { var width = 0, height = 0; var focal = 0.0 }

    private static func properties(_ url: URL) -> [CFString: Any] {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return [:] }
        return CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] ?? [:]
    }

    private static func orientation(_ p: [CFString: Any]) -> Int { p[kCGImagePropertyOrientation] as? Int ?? 1 }

    static func info(_ url: URL) -> Info {
        let p = properties(url), exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let w = p[kCGImagePropertyPixelWidth] as? Int ?? 0, h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
        return Info(width: orientation(p) >= 5 ? h : w, height: orientation(p) >= 5 ? w : h, focal: exif?[kCGImagePropertyExifFocalLength] as? Double ?? 0)
    }

    static func needsConversion(_ url: URL) -> Bool {
        !plain.contains(url.pathExtension.lowercased()) || orientation(properties(url)) != 1
    }

    /// The picture turned upright, no larger than `edge` pixels.
    static func upright(_ url: URL, edge: Int) -> CGImage? {
        guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(s, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                          kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary)
    }

    /// Writes an upright JPEG that keeps the lens details the solver uses as its first guess.
    static func convert(_ url: URL, to out: URL) throws {
        let p = properties(url), size = info(url)
        guard let image = upright(url, edge: max(size.width, size.height, 1)),
              let d = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw PipelineError("\(url.lastPathComponent) couldn't be read as a photo.")
        }
        var keep: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95, kCGImagePropertyOrientation: 1]
        if var exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = image.width; exif[kCGImagePropertyExifPixelYDimension] = image.height
            keep[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { tiff[kCGImagePropertyTIFFOrientation] = 1; keep[kCGImagePropertyTIFFDictionary] = tiff }
        CGImageDestinationAddImage(d, image, keep as CFDictionary)
        guard CGImageDestinationFinalize(d) else { throw PipelineError("\(url.lastPathComponent) couldn't be converted.") }
    }
}
