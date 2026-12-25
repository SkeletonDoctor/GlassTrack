import Foundation
import simd

/// Full reader for COLMAP's binary models: cameras, poses, 2D observations and point tracks.
struct ColmapScene {
    struct Camera {
        var model: Int32
        var width: Int, height: Int
        var params: [Double]

        /// fx, fy, cx, cy in pixels of the solved image.
        var pinhole: SIMD4<Float> {
            let p = params.map(Float.init)
            switch model {
            case 0, 2, 3: return SIMD4(p[0], p[0], p[1], p[2])     // simple pinhole, simple radial, radial
            default: return SIMD4(p[0], p[1], p[2], p[3])          // pinhole, OpenCV
            }
        }

        /// k1, k2, p1, p2 (OpenCV order); zero where the model has none.
        var distortion: SIMD4<Float> {
            let p = params.map(Float.init)
            switch model {
            case 2: return SIMD4(p[3], 0, 0, 0)
            case 3: return SIMD4(p[3], p[4], 0, 0)
            case 4: return SIMD4(p[4], p[5], p[6], p[7])
            default: return .zero
            }
        }
    }

    struct Observation { var x: Float, y: Float; var point: Int64 }

    struct Image {
        var id: UInt32
        var rotation: simd_float3x3      // world -> camera
        var translation: SIMD3<Float>
        var camera: UInt32
        var name: String
        var observations: [Observation]
        var center: SIMD3<Float> { -(rotation.transpose * translation) }
    }

    struct Point {
        var id: UInt64
        var position: SIMD3<Float>
        var color: SIMD3<UInt8>
        var error: Float
        var images: [UInt32]
    }

    var cameras: [UInt32: Camera] = [:]
    var images: [Image] = []             // in plate order
    var points: [Point] = []

    /// Returns nil when a file is missing or cut short (COLMAP may still be writing a snapshot).
    static func load(from dir: URL) -> ColmapScene? {
        func data(_ name: String) -> Data? { try? Data(contentsOf: dir.appendingPathComponent(name), options: .mappedIfSafe) }
        guard let c = data("cameras.bin"), let i = data("images.bin"), let p = data("points3D.bin") else { return nil }
        var scene = ColmapScene()
        do {
            var r = ByteReader(c)
            for _ in 0..<(try r.count(minimumItemSize: 24)) {
                let id: UInt32 = try r.read(), model: Int32 = try r.read()
                let w: UInt64 = try r.read(), h: UInt64 = try r.read()
                let n = [0: 3, 1: 4, 2: 4, 3: 5, 4: 8][model] ?? 0
                guard n > 0 else { return nil }
                scene.cameras[id] = Camera(model: model, width: Int(w), height: Int(h), params: try (0..<n).map { _ in try r.read() })
            }
            r = ByteReader(i)
            for _ in 0..<(try r.count(minimumItemSize: 64)) {
                let id: UInt32 = try r.read()
                let q: [Double] = try (0..<4).map { _ in try r.read() }
                let t: [Double] = try (0..<3).map { _ in try r.read() }
                let cam: UInt32 = try r.read()
                let name = try r.string()
                let n = try r.count(minimumItemSize: 24)
                var obs: [Observation] = []
                for _ in 0..<n {
                    let x: Double = try r.read(), y: Double = try r.read(), pid: Int64 = try r.read()
                    if pid >= 0 { obs.append(Observation(x: Float(x), y: Float(y), point: pid)) }
                }
                let rot = simd_quatf(ix: Float(q[1]), iy: Float(q[2]), iz: Float(q[3]), r: Float(q[0])).normalized
                scene.images.append(Image(id: id, rotation: simd_float3x3(rot),
                                          translation: SIMD3(Float(t[0]), Float(t[1]), Float(t[2])),
                                          camera: cam, name: name, observations: obs))
            }
            r = ByteReader(p)
            let n = try r.count(minimumItemSize: 51)
            scene.points.reserveCapacity(n)
            for _ in 0..<n {
                let id: UInt64 = try r.read()
                let x: Double = try r.read(), y: Double = try r.read(), z: Double = try r.read()
                let cr: UInt8 = try r.read(), cg: UInt8 = try r.read(), cb: UInt8 = try r.read()
                let e: Double = try r.read()
                var track: [UInt32] = []
                for _ in 0..<(try r.count(minimumItemSize: 8)) {
                    track.append(try r.read())
                    let _: UInt32 = try r.read()
                }
                scene.points.append(Point(id: id, position: SIMD3(Float(x), Float(y), Float(z)),
                                          color: SIMD3(cr, cg, cb), error: Float(e), images: track))
            }
        } catch { return nil }
        scene.images.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return scene.images.isEmpty ? nil : scene
    }

    /// Average "up" of the cameras in world space.
    var up: SIMD3<Float> {
        let s = images.reduce(SIMD3<Float>.zero) { $0 + $1.rotation.transpose * SIMD3(0, -1, 0) }
        return simd_length(s) > 1e-6 ? simd_normalize(s) : SIMD3(0, 0, 1)
    }

    /// The light-weight form used by the 3D view.
    var sparse: SparseModel {
        var m = SparseModel()
        let error = Dictionary(points.map { (Int64($0.id), $0.error) }, uniquingKeysWith: { a, _ in a })
        m.points = points.map(\.position)
        m.colors = points.map { SIMD3(Float($0.color.x), Float($0.color.y), Float($0.color.z)) / 255 }
        m.cameras = images.map { im in
            let e = im.observations.compactMap { error[$0.point] }
            return .init(center: im.center, rotation: im.rotation.transpose, name: im.name,
                         meanError: e.isEmpty ? nil : e.reduce(0, +) / Float(e.count), observations: e.count)
        }
        return m
    }
}

/// Bounds-checked little-endian reader.
struct ByteReader {
    struct Truncated: Error {}
    private let data: Data
    private var offset = 0
    init(_ d: Data) { data = d }

    mutating func read<T>() throws -> T {
        let n = MemoryLayout<T>.size
        guard offset + n <= data.count else { throw Truncated() }
        defer { offset += n }
        return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
    }

    /// Reads an item count and rejects one that can't fit in the bytes that are left.
    mutating func count(minimumItemSize: Int) throws -> Int {
        let n: UInt64 = try read()
        guard n <= UInt64((data.count - offset) / minimumItemSize) else { throw Truncated() }
        return Int(n)
    }

    mutating func string() throws -> String {
        guard let end = data[(data.startIndex + offset)...].firstIndex(of: 0) else { throw Truncated() }
        let s = String(decoding: data[(data.startIndex + offset)..<end], as: UTF8.self)
        offset = end - data.startIndex + 1
        return s
    }
}
