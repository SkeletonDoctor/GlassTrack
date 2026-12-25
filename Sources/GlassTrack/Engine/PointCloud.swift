import Foundation
import simd

/// A dense coloured point cloud in the solve's own coordinates.
struct DenseCloud {
    let id = UUID()
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var colors: [SIMD4<UInt8>] = []      // r, g, b and how many frames agree on the point
    var spacing: Float = 0
    var count: Int { positions.count }

    // MARK: PLY

    private static let stride = 28       // 6 floats, 3 colour bytes, 1 view count

    /// Binary PLY with position, normal, colour and view count.
    func writePLY(to url: URL, transform m: simd_float4x4 = matrix_identity_float4x4) throws {
        let header = """
        ply
        format binary_little_endian 1.0
        comment GlassTrack point cloud
        element vertex \(count)
        property float x
        property float y
        property float z
        property float nx
        property float ny
        property float nz
        property uchar red
        property uchar green
        property uchar blue
        property uchar views
        end_header

        """
        let rot = m.rotationOnly
        try Self.write(url, header: Data(header.utf8), count: count, stride: Self.stride) { i, p in
            let v = m.apply(positions[i]), n = rot * normals[i], c = colors[i]
            p.storeBytes(of: v.x, as: Float.self); p.storeBytes(of: v.y, toByteOffset: 4, as: Float.self)
            p.storeBytes(of: v.z, toByteOffset: 8, as: Float.self); p.storeBytes(of: n.x, toByteOffset: 12, as: Float.self)
            p.storeBytes(of: n.y, toByteOffset: 16, as: Float.self); p.storeBytes(of: n.z, toByteOffset: 20, as: Float.self)
            p.storeBytes(of: c, toByteOffset: 24, as: SIMD4<UInt8>.self)
        }
    }

    /// Reads back a file written by `writePLY`.
    init?(ply url: URL, spacing: Float) {
        guard let d = try? Data(contentsOf: url, options: .mappedIfSafe),
              let end = d.range(of: Data("end_header\n".utf8), in: 0..<min(d.count, 2048)) else { return nil }
        let header = String(decoding: d[..<end.lowerBound], as: UTF8.self)
        guard let line = header.split(separator: "\n").first(where: { $0.hasPrefix("element vertex ") }),
              let n = Int(line.dropFirst(15)), n >= 0, d.count >= end.upperBound + n * Self.stride else { return nil }
        self.spacing = spacing
        positions = .init(repeating: .zero, count: n); normals = positions
        colors = .init(repeating: .zero, count: n)
        d.withUnsafeBytes { raw in
            for i in 0..<n {
                let o = end.upperBound + i * Self.stride
                func f(_ k: Int) -> Float { raw.loadUnaligned(fromByteOffset: o + k * 4, as: Float.self) }
                positions[i] = SIMD3(f(0), f(1), f(2)); normals[i] = SIMD3(f(3), f(4), f(5))
                colors[i] = raw.loadUnaligned(fromByteOffset: o + 24, as: SIMD4<UInt8>.self)
            }
        }
    }

    init() {}

    /// The stored spacing, or a measurement when the file came without one.
    var estimatedSpacing: Float {
        if spacing > 0 { return spacing }
        var near: [Float] = []
        // Points are stored in no particular order, so each sample looks through all of them.
        for i in Swift.stride(from: 0, to: count, by: max(1, count / 100)) {
            let p = positions[i]
            var best = Float.infinity
            for j in 0..<count where j != i {
                let d = simd_length_squared(positions[j] - p)
                if d > 0, d < best { best = d }
            }
            if best.isFinite { near.append(best) }
        }
        near.sort()
        return near.isEmpty ? 0.01 : near[near.count / 2].squareRoot() * 1.3
    }

    // MARK: Other formats

    /// ASCII "x y z r g b" lines, readable by nearly every scanning tool.
    func writeXYZ(to url: URL, transform m: simd_float4x4) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        for start in Swift.stride(from: 0, to: count, by: 100_000) {
            var s = ""
            for i in start..<min(count, start + 100_000) {
                let v = m.apply(positions[i]), c = colors[i]
                s += "\(v.x) \(v.y) \(v.z) \(c.x) \(c.y) \(c.z)\n"
            }
            try h.write(contentsOf: Data(s.utf8))
        }
    }

    /// LAS 1.2, point format 2 (RGB).
    func writeLAS(to url: URL, transform m: simd_float4x4) throws {
        var lo = SIMD3<Float>(repeating: .infinity), hi = -lo
        for p in positions { let v = m.apply(p); lo = simd_min(lo, v); hi = simd_max(hi, v) }
        if count == 0 { lo = .zero; hi = .zero }
        let scale = max(Double((hi - lo).max()) / 2e9, 1e-5)
        var h = Data("LASF".utf8)
        func put<T>(_ v: T) { withUnsafeBytes(of: v) { h.append(contentsOf: $0) } }
        func text(_ s: String) { h.append(Data(s.utf8)); h.append(Data(count: 32 - s.utf8.count)) }
        put(UInt32(0)); h.append(Data(count: 16)); put(UInt8(1)); put(UInt8(2))
        text("GlassTrack"); text("GlassTrack")
        let day = Calendar(identifier: .gregorian).dateComponents([.dayOfYear, .year], from: Date())
        put(UInt16(day.dayOfYear ?? 1)); put(UInt16(day.year ?? 2026))
        put(UInt16(227)); put(UInt32(227)); put(UInt32(0)); put(UInt8(2)); put(UInt16(26)); put(UInt32(count))
        put(UInt32(count)); for _ in 0..<4 { put(UInt32(0)) }
        for _ in 0..<3 { put(scale) }
        for k in 0..<3 { put(Double(lo[k])) }
        for k in 0..<3 { put(Double(hi[k])); put(Double(lo[k])) }
        try Self.write(url, header: h, count: count, stride: 26) { i, p in
            let v = m.apply(positions[i]) - lo, c = colors[i]
            for k in 0..<3 { p.storeBytes(of: Int32((Double(v[k]) / scale).rounded()), toByteOffset: k * 4, as: Int32.self) }
            p.storeBytes(of: 0b0000_1001, toByteOffset: 14, as: UInt8.self)      // return 1 of 1
            for k in 0..<3 { p.storeBytes(of: UInt16(c[k]) * 257, toByteOffset: 20 + k * 2, as: UInt16.self) }
        }
    }

    /// Writes fixed-size records in chunks, so a large cloud never needs a second copy in memory.
    private static func write(_ url: URL, header: Data, count: Int, stride: Int,
                              _ fill: (Int, UnsafeMutableRawPointer) -> Void) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.write(contentsOf: header)
        for start in Swift.stride(from: 0, to: count, by: 200_000) {
            let n = min(count - start, 200_000)
            var chunk = Data(count: n * stride)
            chunk.withUnsafeMutableBytes { b in
                for i in 0..<n { fill(start + i, b.baseAddress! + i * stride) }
            }
            try h.write(contentsOf: chunk)
        }
    }
}

extension simd_float4x4 {
    func apply(_ p: SIMD3<Float>) -> SIMD3<Float> { let v = self * SIMD4(p, 1); return SIMD3(v.x, v.y, v.z) }

    /// The rotation of a similarity transform, without its scale.
    var rotationOnly: simd_float3x3 {
        let c = { (v: SIMD4<Float>) in simd_normalize(SIMD3(v.x, v.y, v.z)) }
        return simd_float3x3(c(columns.0), c(columns.1), c(columns.2))
    }

    var rowMajor: [Double] { (0..<4).flatMap { r in (0..<4).map { Double(self[$0][r]) } } }
}

// MARK: - Clean-up edits

enum CloudColoring: String, CaseIterable, Identifiable, Codable {
    case photo, height, normals, confidence
    var id: String { rawValue }
    var title: String {
        switch self {
        case .photo: "Photo"
        case .height: "Height"
        case .normals: "Surface direction"
        case .confidence: "Confidence"
        }
    }
}

/// Non-destructive edits made in the viewer. They only change files when the user saves them.
struct CloudEdit: Codable, Equatable {
    var minViews = 0                                   // 0 = keep everything
    var keep = 1.0                                     // fraction of points kept
    var cropLow = SIMD3<Float>(repeating: 0)           // fractions of the cloud's bounds, Y up
    var cropHigh = SIMD3<Float>(repeating: 1)
    var isIdentity: Bool { self == CloudEdit() }
}

/// The cloud's extent in a Y-up frame, ignoring the last few stray points.
struct CloudBounds {
    var low: SIMD3<Float>, high: SIMD3<Float>

    init(_ cloud: DenseCloud, rotation: simd_float3x3) {
        let step = max(1, cloud.count / 60_000)
        let s = stride(from: 0, to: cloud.count, by: step).map { rotation * cloud.positions[$0] }
        low = .zero; high = .one
        guard s.count > 10 else { return }
        for k in 0..<3 {
            let v = s.map { $0[k] }.sorted()
            let a = v[v.count / 500], b = v[v.count - 1 - v.count / 500], pad = (b - a) * 0.02
            low[k] = a - pad; high[k] = b + pad
        }
    }
}

extension DenseCloud {
    /// Indices that survive an edit. A side left at its limit doesn't cut anything.
    func indices(for e: CloudEdit, rotation: simd_float3x3, bounds b: CloudBounds) -> [Int32] {
        let size = b.high - b.low
        var lo = b.low + size * e.cropLow, hi = b.low + size * e.cropHigh
        for k in 0..<3 {
            if e.cropLow[k] <= 0 { lo[k] = -.infinity }
            if e.cropHigh[k] >= 1 { hi[k] = .infinity }
        }
        let threshold = UInt32(min(1, max(0, e.keep)) * 4_294_967_295)
        var out: [Int32] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            if Int(colors[i].w) < e.minViews { continue }
            // A fixed hash per point, so thinning keeps the same points as the slider moves.
            if threshold != .max, (UInt32(truncatingIfNeeded: i) &* 2_654_435_761) > threshold { continue }
            let p = rotation * positions[i]
            if p.x < lo.x || p.y < lo.y || p.z < lo.z || p.x > hi.x || p.y > hi.y || p.z > hi.z { continue }
            out.append(Int32(i))
        }
        return out
    }

    func subset(_ idx: [Int32]) -> DenseCloud {
        var c = DenseCloud()
        c.spacing = spacing
        c.positions = idx.map { positions[Int($0)] }
        c.normals = idx.map { normals[Int($0)] }
        c.colors = idx.map { colors[Int($0)] }
        return c
    }
}

// MARK: - Levelling and scale

enum CloudAligner {
    /// Solve coordinates -> upright (Z up) scene units: floor at zero, first camera looking down +Y,
    /// and real metres when the camera's height above the floor is known.
    static func transform(cloud: DenseCloud, scene: ColmapScene, detectGround: Bool,
                          cameraHeight: Double) -> (matrix: simd_float4x4, ground: Bool) {
        let centers = scene.images.map(\.center)
        let mid = centers.reduce(.zero, +) / Float(max(centers.count, 1))
        let step = max(1, cloud.count / 30_000)
        let pts = stride(from: 0, to: cloud.count, by: step).map { cloud.positions[$0] }
        guard !pts.isEmpty else { return (matrix_identity_float4x4, false) }
        let typical = max(pts.map { simd_length($0 - mid) }.sorted()[pts.count / 2], 1e-9)

        var up = scene.up
        let ground = detectGround ? findGround(pts, cameras: centers, up: up, typical: typical) : nil
        if let g = ground { up = g.normal }

        var a = simd_float3x3(rotating(up, to: SIMD3(0, 0, 1)))
        if let first = scene.images.first {
            let f = a * (first.rotation.transpose * SIMD3(0, 0, 1))
            a = simd_float3x3(simd_quatf(angle: atan2(f.x, f.y), axis: SIMD3(0, 0, 1))) * a
        }
        let q = pts.map { a * $0 }
        func pick(_ v: [Float], _ f: Double) -> Float { v.sorted()[Int(Double(v.count - 1) * f)] }
        let floor = ground?.offset ?? pick(q.map(\.z), 0.05)
        let center = SIMD3(pick(q.map(\.x), 0.5), pick(q.map(\.y), 0.5), floor)

        var scale = 8 / typical
        let heights = centers.map { (a * $0).z - floor }
        if ground != nil, cameraHeight > 0, pick(heights, 0.5) > 1e-9 { scale = Float(cameraHeight) / pick(heights, 0.5) }
        var m = simd_float4x4(1)
        for k in 0..<3 { m[k] = SIMD4(a[k] * scale, 0) }
        m[3] = SIMD4(-center * scale, 1)
        return (m, ground != nil)
    }

    private static func rotating(_ from: SIMD3<Float>, to: SIMD3<Float>) -> simd_quatf {
        simd_dot(from, to) < -0.9999 ? simd_quatf(angle: .pi, axis: SIMD3(1, 0, 0)) : simd_quatf(from: from, to: to)
    }

    /// RANSAC for a roughly level plane below every camera with almost nothing beneath it
    /// (the same rules as the Blender importer).
    private static func findGround(_ pts: [SIMD3<Float>], cameras: [SIMD3<Float>], up: SIMD3<Float>,
                                   typical: Float) -> (normal: SIMD3<Float>, offset: Float)? {
        guard pts.count >= 50 else { return nil }
        var rng = SplitMix(state: 1)
        let tol = typical * 0.01, limit = cos(Float.pi * 35 / 180)
        let cams = stride(from: 0, to: cameras.count, by: max(1, cameras.count / 60)).map { cameras[$0] }
        let sample = stride(from: 0, to: pts.count, by: max(1, pts.count / 8000)).map { pts[$0] }
        var best: (n: SIMD3<Float>, d: Float, count: Int)?
        for _ in 0..<3000 {
            let a = pts.randomElement(using: &rng)!, b = pts.randomElement(using: &rng)!, c = pts.randomElement(using: &rng)!
            var n = simd_cross(b - a, c - a)
            guard simd_length(n) > 1e-12 else { continue }
            n = simd_normalize(n)
            if simd_dot(n, up) < 0 { n = -n }
            guard simd_dot(n, up) >= limit else { continue }
            let d = simd_dot(n, a)
            guard cams.allSatisfy({ simd_dot($0, n) > d }) else { continue }
            var below = 0, on = 0
            for p in sample {
                let h = simd_dot(p, n) - d
                if h < -tol { below += 1 } else if h < tol { on += 1 }
            }
            if Double(below) <= Double(sample.count) * 0.03, on > (best?.count ?? 0) { best = (n, d, on) }
        }
        guard let b = best, Double(b.count) >= Double(sample.count) * 0.03 else { return nil }

        // Refine with a least-squares height field over the inliers, in the plane's own axes.
        let inliers = pts.filter { abs(simd_dot($0, b.n) - b.d) < tol }
        let q = simd_float3x3(rotating(b.n, to: SIMD3(0, 0, 1)))
        let local = inliers.map { q * $0 }
        let c = local.reduce(.zero, +) / Float(local.count)
        var xx: Float = 0, xy: Float = 0, yy: Float = 0, xz: Float = 0, yz: Float = 0
        for p in local { let v = p - c; xx += v.x * v.x; xy += v.x * v.y; yy += v.y * v.y; xz += v.x * v.z; yz += v.y * v.z }
        let det = xx * yy - xy * xy
        guard abs(det) > 1e-12 else { return (b.n, b.d) }
        let sx = (xz * yy - yz * xy) / det, sy = (yz * xx - xz * xy) / det
        let n = simd_normalize(q.transpose * SIMD3(-sx, -sy, 1))
        return (n, simd_dot(n, q.transpose * c))
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
