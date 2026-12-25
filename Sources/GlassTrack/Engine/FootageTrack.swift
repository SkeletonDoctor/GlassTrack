import AppKit
import ImageIO

/// The solved frames as pictures, with the tracked points that were seen in each.
final class FootageTrack: @unchecked Sendable {
    struct Mark { var id: Int64; var x: Float, y: Float; var error: Float }
    struct Frame { var url: URL; var number: Int; var marks: [Mark]; var solved: Bool }

    let frames: [Frame]
    let size: CGSize
    let focal: Float
    /// Position of each point in each frame, for motion trails.
    let positions: [[Int64: SIMD2<Float>]]
    /// Index of each frame's camera in the solved model; nil if the frame didn't solve.
    let cameraIndex: [Int?]

    private let images = NSCache<NSNumber, NSImage>()
    private let thumbs = NSCache<NSNumber, NSImage>()

    init(scene: ColmapScene, frames map: [String: Int], imagesDir: URL) {
        let error = Dictionary(scene.points.map { (Int64($0.id), $0.error) }, uniquingKeysWith: { a, _ in a })
        let solved = Dictionary(scene.images.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        let cam = scene.images.first.flatMap { scene.cameras[$0.camera] }
        size = CGSize(width: cam?.width ?? 16, height: cam?.height ?? 9)
        focal = cam?.pinhole.x ?? 1
        let names = map.isEmpty ? scene.images.enumerated().map { ($1.name, $0 + 1) } : map.map { ($0.key, $0.value) }.sorted { $0.1 < $1.1 }
        frames = names.map { name, number in
            let marks = solved[name].map { scene.images[$0].observations.map { Mark(id: $0.point, x: $0.x, y: $0.y, error: error[$0.point] ?? 1) } }
            return Frame(url: imagesDir.appendingPathComponent(name), number: number, marks: marks ?? [], solved: marks != nil)
        }
        cameraIndex = names.map { solved[$0.0] }
        positions = frames.map { Dictionary($0.marks.map { ($0.id, SIMD2($0.x, $0.y)) }, uniquingKeysWith: { a, _ in a }) }
        images.countLimit = 24
        thumbs.countLimit = 600
    }

    func image(_ i: Int) -> NSImage? { picture(i, images, 1920) }
    func thumb(_ i: Int) -> NSImage? { picture(i, thumbs, 260) }

    private func picture(_ i: Int, _ cache: NSCache<NSNumber, NSImage>, _ edge: Int) -> NSImage? {
        guard frames.indices.contains(i) else { return nil }
        if let hit = cache.object(forKey: i as NSNumber) { return hit }
        guard let src = CGImageSourceCreateWithURL(frames[i].url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: edge,
                  kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        let image = NSImage(cgImage: cg, size: .zero)
        cache.setObject(image, forKey: i as NSNumber)
        return image
    }
}
