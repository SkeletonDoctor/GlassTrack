import Foundation
import simd

/// The cinematic look of a point cloud. All amounts run from 0 to 1 unless noted.
struct CloudStyle: Codable, Equatable {
    var pointSize = 1.0            // multiple of the point spacing
    var variation = 0.5            // how much bigger the occasional large point is
    var breakup = 0.45             // how far surfaces dissolve
    var scatter = 0.4              // loose points lifting off and floating in front of the lens
    var drift = 0.35               // how fast loose points move
    var blur = 0.38                // lens blur away from the focus distance
    var focus: Double?             // distance in view units; nil = automatic
    var glow = 0.45
    var sweep = 0.0                // strength of the light travelling through the scene
    var exposure = 0.3             // stops, -2…2
    var contrast = 0.38
    var saturation = 0.15
    var warmth = 0.0               // -1 cold … 1 warm
    var grain = 0.3
}

enum CloudPreset: String, CaseIterable, Identifiable {
    case clean, drift, dissolve, light, night
    var id: String { rawValue }
    var title: String {
        switch self {
        case .clean: "Clean"
        case .drift: "Drift"
        case .dissolve: "Dissolve"
        case .light: "Light"
        case .night: "Night"
        }
    }
    var style: CloudStyle {
        var s = CloudStyle()
        switch self {
        case .clean:
            (s.variation, s.breakup, s.scatter, s.drift, s.blur, s.glow, s.contrast, s.saturation, s.grain, s.exposure) = (0, 0, 0, 0, 0, 0, 0.1, 0, 0, 0)
            s.pointSize = 1.4
        case .drift: break
        case .dissolve:
            (s.variation, s.breakup, s.scatter, s.drift, s.blur) = (0.8, 0.8, 0.85, 0.5, 0.45)
        case .light:
            (s.sweep, s.glow, s.warmth, s.exposure) = (0.8, 0.8, 0.35, 0)
        case .night:
            (s.warmth, s.exposure, s.contrast, s.glow, s.blur, s.saturation) = (-0.75, -0.5, 0.6, 0.7, 0.42, 0.45)
        }
        return s
    }
}

/// Solve coordinates -> view units: upright, centred on the median point, median spread of 3.
struct CloudFrame: Equatable {
    var rotation = matrix_identity_float3x3
    var center = SIMD3<Float>.zero
    var scale: Float = 1
    func place(_ p: SIMD3<Float>) -> SIMD3<Float> { (rotation * p - center) * scale }

    init(points: [SIMD3<Float>], rotation: simd_float3x3) {
        self.rotation = rotation
        let step = max(1, points.count / 8000)
        let p = stride(from: 0, to: points.count, by: step).map { rotation * points[$0] }
        guard !p.isEmpty else { return }
        func median(_ v: [Float]) -> Float { v.sorted()[v.count / 2] }
        center = SIMD3(median(p.map(\.x)), median(p.map(\.y)), median(p.map(\.z)))
        scale = 3 / max(median(p.map { simd_length($0 - center) }), 1e-6)
    }

    /// The view from the middle of the shot, where the cloud is most complete.
    /// `halfLong` is half the picture's long edge divided by the focal length.
    func camera(for model: SparseModel, points: [SIMD3<Float>], halfLong: Float) -> CloudCamera {
        guard !model.cameras.isEmpty else { return CloudCamera() }
        let cam = model.cameras[model.cameras.count / 2]
        let eye = place(cam.center), f = simd_normalize(rotation * cam.rotation * SIMD3<Float>(0, 0, 1))
        let step = max(1, points.count / 20_000)
        let depths = stride(from: 0, to: points.count, by: step).compactMap { i -> Float? in
            let d = place(points[i]) - eye, z = simd_dot(d, f)
            return z > 0.05 && simd_length(d - f * z) < z * 0.3 ? z : nil
        }.sorted()
        let fov = min(60, max(25, 2 * atan(halfLong * 9 / 16) * 180 / .pi))
        return CloudCamera(eye: eye, forward: f, distance: depths.isEmpty ? 5 : depths[depths.count / 3], fov: fov)
    }

    /// The solved camera path, for replaying the original shot. `numbers` gives each picture's frame number.
    func take(for model: SparseModel, numbers: [String: Int], fps: Double, halfLong: Float, distance: Float) -> CloudTake {
        let cams = model.cameras.enumerated().map { (numbers[$1.name] ?? $0, $1) }.sorted { $0.0 < $1.0 }
        guard let first = cams.first?.0, let last = cams.last?.0, last > first else { return CloudTake() }
        let poses = cams.map { n, c -> CloudTake.Pose in
            let r = rotation * c.rotation
            return CloudTake.Pose(t: Float(n - first) / Float(last - first), eye: place(c.center), forward: r * SIMD3(0, 0, 1), up: r * SIMD3(0, -1, 0))
        }
        return CloudTake(poses: poses, distance: distance, fov: 2 * atan(halfLong * 9 / 16) * 180 / .pi,
                         seconds: numbers.isEmpty ? 0 : Double(last - first) / max(fps, 1))
    }
}

extension CloudFrame: Codable {
    private enum Keys: String, CodingKey { case x, y, z, center, scale }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        rotation = simd_float3x3(try c.decode(SIMD3<Float>.self, forKey: .x), try c.decode(SIMD3<Float>.self, forKey: .y), try c.decode(SIMD3<Float>.self, forKey: .z))
        center = try c.decode(SIMD3<Float>.self, forKey: .center)
        scale = try c.decode(Float.self, forKey: .scale)
    }
    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: Keys.self)
        try c.encode(rotation.columns.0, forKey: .x); try c.encode(rotation.columns.1, forKey: .y); try c.encode(rotation.columns.2, forKey: .z)
        try c.encode(center, forKey: .center); try c.encode(scale, forKey: .scale)
    }
}
