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

enum CloudMove: String, CaseIterable, Identifiable, Codable {
    case slide, push, orbit, rise, still
    var id: String { rawValue }
    var title: String {
        switch self {
        case .slide: "Slide"
        case .push: "Push in"
        case .orbit: "Orbit"
        case .rise: "Rise"
        case .still: "Still"
        }
    }
}

/// Where the virtual camera is, as an orbit around a target. View units, Y up.
struct CloudCamera: Codable, Equatable {
    var target = SIMD3<Float>.zero
    var distance: Float = 6
    var yaw: Float = 0
    var pitch: Float = 0
    var fov: Float = 40            // vertical, degrees

    var forward: SIMD3<Float> { SIMD3(sin(yaw) * cos(pitch), sin(pitch), -cos(yaw) * cos(pitch)) }
    var right: SIMD3<Float> { simd_normalize(simd_cross(forward, SIMD3(0, 1, 0))) }
    var eye: SIMD3<Float> { target - forward * distance }

    init() {}
    init(eye: SIMD3<Float>, forward f: SIMD3<Float>, distance d: Float, fov: Float) {
        yaw = atan2(f.x, -f.z)
        pitch = max(-1.45, min(1.45, asin(max(-1, min(1, f.y)))))
        distance = d
        self.fov = fov
        target = eye + forward * d
    }

    /// The camera at `t` (0…1) of a move centred on this framing.
    func moved(_ move: CloudMove, amount: Float, t: Float) -> CloudCamera {
        var c = self
        let e = t * t * (3 - 2 * t) * 0.35 + t * 0.65, s = (e - 0.5) * amount    // mostly even, soft at the ends
        switch move {
        case .still: break
        case .slide: c.target += right * s * distance * 0.35; c.yaw -= s * 0.16
        case .push: c.distance = max(0.05, distance * (1 - s * 0.6))
        case .orbit: c.yaw += s * 0.9
        case .rise: c.target.y += s * distance * 0.3; c.pitch -= s * 0.18
        }
        return c
    }

    var view: simd_float4x4 {
        let f = forward, r = right, u = simd_cross(r, f), e = eye
        return simd_float4x4(rows: [SIMD4(r, -simd_dot(r, e)), SIMD4(u, -simd_dot(u, e)), SIMD4(-f, simd_dot(f, e)), SIMD4(0, 0, 0, 1)])
    }
}

/// Everything that makes a cinematic shot, saved with the job.
struct CloudShot: Codable, Equatable {
    var style = CloudStyle()
    var camera: CloudCamera?       // nil = framed automatically from the footage
    var move: CloudMove = .slide
    var moveAmount = 0.5
    var seconds = 8.0
    var format: CloudVideoFormat = .wide
    var fps = 24
    var proRes = false
}

/// Solve coordinates -> view units: upright, centred on the median point, median spread of 3.
struct CloudFrame {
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
    func camera(for model: SparseModel, points: [SIMD3<Float>], halfHeight: Float) -> CloudCamera {
        guard !model.cameras.isEmpty else { return CloudCamera() }
        let cam = model.cameras[model.cameras.count / 2]
        let eye = place(cam.center), f = simd_normalize(rotation * cam.rotation * SIMD3<Float>(0, 0, 1))
        let step = max(1, points.count / 20_000)
        let depths = stride(from: 0, to: points.count, by: step).compactMap { i -> Float? in
            let d = place(points[i]) - eye, z = simd_dot(d, f)
            return z > 0.05 && simd_length(d - f * z) < z * 0.3 ? z : nil
        }.sorted()
        let fov = min(60, max(25, 2 * atan(halfHeight) * 180 / .pi))
        return CloudCamera(eye: eye, forward: f, distance: depths.isEmpty ? 5 : depths[depths.count / 3], fov: fov)
    }
}
