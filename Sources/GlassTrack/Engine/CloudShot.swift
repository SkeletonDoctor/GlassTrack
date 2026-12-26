import Foundation
import simd

/// Where the virtual camera is, as an orbit around a target. View units, Y up.
struct CloudCamera: Codable, Equatable {
    var target = SIMD3<Float>.zero
    var distance: Float = 6
    var yaw: Float = 0
    var pitch: Float = 0
    var roll: Float = 0            // clockwise, as seen from behind the camera
    var fov: Float = 40            // degrees across the short side of a 16:9 picture

    var forward: SIMD3<Float> { SIMD3(sin(yaw) * cos(pitch), sin(pitch), -cos(yaw) * cos(pitch)) }
    private var levelRight: SIMD3<Float> { SIMD3(cos(yaw), 0, sin(yaw)) }
    var right: SIMD3<Float> { let r = levelRight; return r * cos(roll) - simd_cross(r, forward) * sin(roll) }
    var up: SIMD3<Float> { simd_cross(right, forward) }
    var eye: SIMD3<Float> { target - forward * distance }

    static let distances: ClosedRange<Float> = 0.1...200
    static let fovs: ClosedRange<Float> = 4...106

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        target = try c.decode(SIMD3<Float>.self, forKey: .target)
        distance = try c.decode(Float.self, forKey: .distance)
        yaw = try c.decode(Float.self, forKey: .yaw)
        pitch = try c.decode(Float.self, forKey: .pitch)
        roll = try c.decodeIfPresent(Float.self, forKey: .roll) ?? 0
        fov = try c.decode(Float.self, forKey: .fov)
    }

    /// `up` sets the roll; without it the camera is level.
    init(eye: SIMD3<Float>, forward f: SIMD3<Float>, up u: SIMD3<Float>? = nil, distance d: Float, fov: Float) {
        yaw = atan2(f.x, -f.z)
        pitch = asin(max(-1, min(1, f.y)))
        distance = d
        self.fov = fov
        if let u { roll = atan2(simd_dot(u, levelRight), simd_dot(u, simd_cross(levelRight, forward))) }
        target = eye + forward * d
    }

    var view: simd_float4x4 {
        let f = forward, r = right, u = up, e = eye
        return simd_float4x4(rows: [SIMD4(r, -simd_dot(r, e)), SIMD4(u, -simd_dot(u, e)), SIMD4(-f, simd_dot(f, e)), SIMD4(0, 0, 0, 1)])
    }

    // MARK: Lens

    /// Half the picture's long edge at distance 1. The lens covers the long edge whichever way the camera is
    /// held, so an upright picture sees more height rather than a slice of the wide one.
    var halfLong: Float { tan(fov * .pi / 360) * 16 / 9 }

    /// Half the picture's height at distance 1, for a picture of this width over height.
    func halfHeight(_ aspect: Float) -> Float { aspect >= 1 ? halfLong / aspect : halfLong }

    /// Focal length on a full-frame (36 mm wide) camera.
    var focalLength: Float {
        get { 18 / halfLong }
        set { fov = min(Self.fovs.upperBound, max(Self.fovs.lowerBound, 2 * atan(18 / max(newValue, 1) * 9 / 16) * 180 / .pi)) }
    }

    // MARK: Moving

    /// Moves the camera without turning it.
    mutating func place(at p: SIMD3<Float>) { target += p - eye }

    /// Turns the camera on the spot.
    mutating func turn(yaw y: Float = 0, pitch p: Float = 0) {
        let e = eye
        yaw += y; pitch = max(-.pi / 2, min(.pi / 2, pitch + p))
        target = e + forward * distance
    }

    /// Turns the camera towards a point, keeping its position and roll.
    mutating func look(at p: SIMD3<Float>) {
        let e = eye, d = p - e, l = simd_length(d)
        guard l > 1e-4 else { return }
        // Straight above or below, the heading is whatever it was.
        if simd_length(SIMD2(d.x, d.z)) > l * 1e-4 { yaw = Self.near(atan2(d.x, -d.z), yaw) }
        pitch = asin(max(-1, min(1, d.y / l)))
        distance = l
        target = p
    }

    mutating func limit() {
        distance = max(Self.distances.lowerBound, min(Self.distances.upperBound, distance))
        pitch = max(-.pi / 2, min(.pi / 2, pitch))
        fov = max(Self.fovs.lowerBound, min(Self.fovs.upperBound, fov))
    }

    /// The same angle as `a`, written the way that is closest to `b`.
    static func near(_ a: Float, _ b: Float) -> Float { b + (a - b).remainder(dividingBy: 2 * .pi) }
}

// MARK: - Moves

enum CloudMove: String, CaseIterable, Identifiable, Codable {
    case still, slide, push, rise, orbit, turntable, spiral, crane, dollyZoom, pan, tilt, original, path
    var id: String { rawValue }
    var title: String {
        switch self {
        case .still: "Still"
        case .slide: "Slide"
        case .push: "Push in"
        case .rise: "Rise"
        case .orbit: "Orbit"
        case .turntable: "Full turn"
        case .spiral: "Spiral"
        case .crane: "Crane"
        case .dollyZoom: "Dolly zoom"
        case .pan: "Pan"
        case .tilt: "Tilt"
        case .original: "Original camera"
        case .path: "Custom path"
        }
    }
    static let simple: [CloudMove] = [.still, .slide, .push, .rise, .pan, .tilt]
    static let around: [CloudMove] = [.orbit, .turntable, .spiral, .crane, .dollyZoom]
    /// Built from one framing, as opposed to keyframes or the solved camera.
    var isPreset: Bool { self != .path && self != .original }
}

enum CloudEase: String, CaseIterable, Identifiable, Codable {
    case soft, constant, smooth, start, end
    var id: String { rawValue }
    var title: String {
        switch self {
        case .soft: "Mostly even"
        case .constant: "Constant"
        case .smooth: "Slow start and end"
        case .start: "Slow start"
        case .end: "Slow end"
        }
    }
    func apply(_ t: Float) -> Float {
        let s = t * t * (3 - 2 * t)
        switch self {
        case .soft: return s * 0.35 + t * 0.65
        case .constant: return t
        case .smooth: return s
        case .start: return t * t * (2 - t)
        case .end: return 1 - (1 - t) * (1 - t) * (1 + t)
        }
    }
}

/// How the camera travels between keyframes.
enum CloudFlow: String, CaseIterable, Identifiable, Codable {
    case flow, steady, stop
    var id: String { rawValue }
    var title: String {
        switch self {
        case .flow: "Flowing"
        case .steady: "Flowing, no slow ends"
        case .stop: "Stop at each keyframe"
        }
    }
}

struct CameraKey: Codable, Equatable, Identifiable {
    var id = UUID()
    var t: Double                  // 0…1 along the shot
    var camera: CloudCamera
    var focus: Double?             // nil = the shot's own focus
}

/// The solved camera of the original footage, in view units.
struct CloudTake {
    struct Pose { var t: Float; var eye, forward, up: SIMD3<Float> }
    var poses: [Pose] = []
    var distance: Float = 5
    var fov: Float = 40
    var seconds = 0.0

    /// The camera at `t`, averaged over neighbouring frames: `steady` 0 follows every frame, 1 leaves only the broad path.
    func camera(at t: Float, steady: Float) -> CloudCamera {
        guard let first = poses.first, let last = poses.last else { return CloudCamera() }
        let j = poses.firstIndex { $0.t >= t } ?? poses.count - 1, b = poses[j], a = poses[max(0, j - 1)]
        let k = b.t > a.t ? max(0, min(1, (t - a.t) / (b.t - a.t))) : 1
        var e = a.eye + (b.eye - a.eye) * k, f = a.forward + (b.forward - a.forward) * k, u = a.up + (b.up - a.up) * k
        let sigma = steady * steady * 0.12
        if sigma > 1e-4 {
            (e, f, u) = (.zero, .zero, .zero)
            var w: Float = 0
            for i in poses.indices {
                let p = poses[i]
                // Mirrored ends keep the average from being pulled towards the middle.
                let gap = ((i + 1 < poses.count ? poses[i + 1].t : last.t) - (i > 0 ? poses[i - 1].t : first.t)) / 2
                for (at, flip) in [(p.t, Float(0)), (-p.t, 1), (2 - p.t, 2)] {
                    let d = (at - t) / sigma
                    guard abs(d) < 3 else { continue }
                    let g = exp(-d * d / 2) * max(gap, 1e-5), end = flip == 1 ? first : last
                    e += (flip == 0 ? p.eye : end.eye * 2 - p.eye) * g
                    f += (flip == 0 ? p.forward : end.forward * 2 - p.forward) * g
                    u += (flip == 0 ? p.up : end.up * 2 - p.up) * g
                    w += g
                }
            }
            e /= max(w, 1e-9)
        }
        return CloudCamera(eye: e, forward: simd_normalize(f), up: u, distance: distance, fov: fov)
    }
}

// MARK: - Shot

struct CloudPose { var camera: CloudCamera; var focus: Double? }

/// Everything that makes a cinematic shot, saved with the job.
struct CloudShot: Codable, Equatable {
    var style = CloudStyle()
    var camera: CloudCamera?       // nil = framed automatically from the footage
    var move: CloudMove = .slide
    var moveAmount = 0.5
    var ease: CloudEase = .soft
    var keys: [CameraKey] = []     // for .path, in time order
    var flow: CloudFlow = .flow
    var steady = 0.3               // for .original
    var aim: SIMD3<Float>?         // a point the camera always faces
    var shake = 0.0                // handheld movement
    var seconds = 8.0
    var frame: CloudFrame?         // what the positions above are relative to

    var portrait = false
    var shape: CloudShape = .wide
    var resolution: CloudResolution = .hd
    var customWidth = 1920
    var customHeight = 1080
    var fps = 24
    var file: CloudFile = .hevc
    var bitRate: Double?           // megabits per second for HEVC and H.264; nil = automatic

    static let lengths = 0.5...180.0
    static let bitRates = 1.0...400.0

    init() {}

    private enum Old: String, CodingKey { case format, proRes }

    /// Reads whatever is there, so a shot saved by any version opens.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ k: CodingKeys, _ into: inout T) { if let v = try? c.decode(T.self, forKey: k) { into = v } }
        read(.style, &style); read(.move, &move); read(.moveAmount, &moveAmount); read(.ease, &ease); read(.keys, &keys)
        read(.flow, &flow); read(.steady, &steady); read(.shake, &shake); read(.seconds, &seconds)
        read(.portrait, &portrait); read(.shape, &shape); read(.resolution, &resolution)
        read(.customWidth, &customWidth); read(.customHeight, &customHeight); read(.fps, &fps); read(.file, &file)
        camera = try? c.decodeIfPresent(CloudCamera.self, forKey: .camera)
        aim = try? c.decodeIfPresent(SIMD3<Float>.self, forKey: .aim)
        frame = try? c.decodeIfPresent(CloudFrame.self, forKey: .frame)
        bitRate = try? c.decodeIfPresent(Double.self, forKey: .bitRate)
        if move == .path, keys.isEmpty { move = .slide }
        // Up to version 1.4 the size was one of four fixed formats, and ProRes a switch.
        if let o = try? d.container(keyedBy: Old.self) {
            switch try? o.decode(String.self, forKey: .format) {
            case "tall": portrait = true
            case "square": shape = .square
            case "uhd": resolution = .uhd
            default: break
            }
            if (try? o.decode(Bool.self, forKey: .proRes)) == true { file = .proRes }
        }
    }

    /// Forgets every position, for when the scene itself has changed.
    mutating func forgetCameras() {
        (camera, keys, aim, frame, style.focus) = (nil, [], nil, nil, nil)
        if move == .path { move = .slide }
    }

    /// The camera at `t` (0…1), without the handheld movement.
    func pose(at t: Double, home: CloudCamera, take: CloudTake) -> CloudPose {
        let base = camera ?? home
        var p = CloudPose(camera: base, focus: style.focus)
        switch move {
        case .path: if let k = path(at: t) { p = CloudPose(camera: k.camera, focus: k.focus ?? style.focus) }
        case .original: if !take.poses.isEmpty { p.camera = take.camera(at: ease.apply(Float(t)), steady: Float(steady)) }
        default: p.camera = base.moved(move, amount: Float(moveAmount), t: ease.apply(Float(t)))
        }
        if let aim { p.camera.look(at: aim) }
        return p
    }

    /// The camera as filmed.
    func filmed(at t: Double, home: CloudCamera, take: CloudTake) -> CloudPose {
        var p = pose(at: t, home: home, take: take)
        if shake > 0 { p.camera.sway(Float(shake), time: Float(t * seconds)) }
        return p
    }

    /// Changes the camera shown at `t` from `old` to `new` by changing the framing the move is built on.
    mutating func reframe(at t: Double, from old: CloudCamera, to new: CloudCamera, home: CloudCamera) {
        var b = camera ?? home
        b.yaw += CloudCamera.near(new.yaw, old.yaw) - old.yaw
        b.pitch += new.pitch - old.pitch
        b.roll += new.roll - old.roll
        b.distance *= new.distance / old.distance
        b.fov = 2 * atan(tan(b.fov * .pi / 360) * tan(new.fov * .pi / 360) / tan(old.fov * .pi / 360)) * 180 / .pi
        b.limit()
        camera = b
        // Moves shift with the framing, so one correction puts the camera exactly where it was asked to be.
        b.target += new.eye - pose(at: t, home: home, take: CloudTake()).camera.eye
        camera = b
    }

    // MARK: Keyframes

    /// Index of the keyframe the playhead is on.
    func key(at t: Double) -> Int? {
        let reach = max(0.004, 0.5 / max(1, seconds * Double(fps)))
        guard let i = keys.indices.min(by: { abs(keys[$0].t - t) < abs(keys[$1].t - t) }), abs(keys[i].t - t) <= reach else { return nil }
        return i
    }

    mutating func sortKeys() { keys.sort { $0.t < $1.t } }

    /// Adds the keyframe that comes next: halfway to the following one, or at the end, moving earlier ones up to make room.
    mutating func addKey(after i: Int) -> Double {
        let t: Double
        if i + 1 < keys.count { t = (keys[i].t + keys[i + 1].t) / 2 }
        else if keys[i].t < 0.98 { t = 1 }
        else {
            let n = Double(keys.count), k = n > 1 ? (n - 1) / n : 0
            for j in keys.indices { keys[j].t *= k }
            t = 1
        }
        let p = path(at: t) ?? keys[i]
        keys.append(CameraKey(t: t, camera: p.camera, focus: p.focus))
        sortKeys()
        return t
    }

    /// Turns the current move into keyframes that can be edited one by one.
    mutating func makeKeys(home: CloudCamera, take: CloudTake) {
        let n = move == .still ? 1 : [.turntable, .spiral, .original].contains(move) ? 9 : 5
        let made = (0..<n).map { i -> CameraKey in
            let t = n > 1 ? Double(i) / Double(n - 1) : 0
            return CameraKey(t: t, camera: pose(at: t, home: home, take: take).camera)
        }
        flow = ease == .constant ? .steady : .flow
        keys = made
        move = .path
    }

    /// The keyframed camera at `t`: a smooth curve through every keyframe.
    func path(at t: Double) -> CameraKey? {
        guard let first = keys.first, let last = keys.last else { return nil }
        guard keys.count > 1, t > first.t else { return first }
        guard t < last.t else { return last }
        var rows = keys.map(\.camera.parts)
        // Turn the short way round between neighbours.
        for i in 1..<rows.count { for a in 4...6 { rows[i][a] = CloudCamera.near(rows[i][a], rows[i - 1][a]) } }
        let times = keys.map { Float($0.t) }
        let i = max(0, min(keys.count - 2, (keys.firstIndex { $0.t > t } ?? 1) - 1))
        let h = max(times[i + 1] - times[i], 1e-5), x = (Float(t) - times[i]) / h
        func slope(_ j: Int, _ c: Int) -> Float { (rows[j + 1][c] - rows[j][c]) / max(times[j + 1] - times[j], 1e-5) }
        func tangent(_ j: Int, _ c: Int) -> Float {
            if flow == .stop { return 0 }
            if j == 0 { return flow == .steady ? slope(0, c) : 0 }
            if j == rows.count - 1 { return flow == .steady ? slope(j - 1, c) : 0 }
            let a = slope(j - 1, c), b = slope(j, c), wa = times[j + 1] - times[j], wb = times[j] - times[j - 1]
            let m = (a * wa + b * wb) / max(wa + wb, 1e-5), most = 3 * min(abs(a), abs(b))     // no overshoot around a hold
            return max(-most, min(most, m))
        }
        var out = rows[i]
        let x2 = x * x, x3 = x2 * x
        for c in out.indices {
            let p = rows[i][c] * (2 * x3 - 3 * x2 + 1) + rows[i + 1][c] * (3 * x2 - 2 * x3)
            out[c] = p + (tangent(i, c) * (x3 - 2 * x2 + x) + tangent(i + 1, c) * (x3 - x2)) * h
        }
        // Keyframes without their own focus use the shot's, or the nearest keyframe that has one.
        func focus(_ j: Int) -> Double? {
            keys[j].focus ?? style.focus ?? keys.filter { $0.focus != nil }.min { abs($0.t - keys[j].t) < abs($1.t - keys[j].t) }?.focus
        }
        var f: Double?
        if keys.contains(where: { $0.focus != nil }), let a = focus(i), let b = focus(i + 1) {
            f = exp(log(a) + (log(b) - log(a)) * Double(x2 * (3 - 2 * x)))
        }
        return CameraKey(t: t, camera: CloudCamera(parts: out), focus: f)
    }

    // MARK: Scene changes

    /// Carries every position over when the cloud is built again from the same solve.
    mutating func fit(to new: CloudFrame) {
        defer { frame = new }
        guard let old = frame, old != new else { return }
        let turn = new.rotation * old.rotation.transpose, k = new.scale / old.scale
        func point(_ p: SIMD3<Float>) -> SIMD3<Float> { (turn * (p / old.scale + old.center) - new.center) * new.scale }
        func cam(_ c: CloudCamera) -> CloudCamera {
            var n = CloudCamera(eye: point(c.eye), forward: turn * c.forward, up: turn * c.up, distance: c.distance * k, fov: c.fov)
            n.yaw = CloudCamera.near(n.yaw, c.yaw)
            return n
        }
        camera = camera.map(cam)
        for i in keys.indices { keys[i].camera = cam(keys[i].camera); keys[i].focus = keys[i].focus.map { $0 * Double(k) } }
        aim = aim.map(point)
        style.focus = style.focus.map { $0 * Double(k) }
    }
}

extension CloudCamera {
    /// Numbers that can be blended one by one.
    fileprivate var parts: [Float] { [target.x, target.y, target.z, log(distance), yaw, pitch, roll, log(tan(fov * .pi / 360))] }
    fileprivate init(parts p: [Float]) {
        target = SIMD3(p[0], p[1], p[2])
        distance = exp(p[3]); yaw = p[4]; pitch = p[5]; roll = p[6]
        fov = 2 * atan(exp(p[7])) * 360 / (2 * .pi)
        limit()
    }

    /// The camera at `t` (0…1) of a move centred on this framing.
    func moved(_ move: CloudMove, amount: Float, t: Float) -> CloudCamera {
        var c = self
        let s = (t - 0.5) * amount, level = SIMD3<Float>(cos(yaw), 0, sin(yaw))
        switch move {
        case .still, .path, .original: break
        case .slide: c.target += level * s * distance * 0.35; c.yaw -= s * 0.16
        case .push: c.distance = distance * (1 - s * 0.6)
        case .rise: c.target.y += s * distance * 0.3; c.pitch -= s * 0.18
        case .orbit: c.yaw += s * 0.9
        case .turntable: c.yaw += (t - 0.5) * 2 * .pi * (amount < 0 ? -1 : 1)
        case .spiral: c.yaw += s * 2 * .pi; c.distance = distance * exp(-s * 0.9); c.pitch -= s * 0.35
        case .crane: c.pitch -= s * 1.1
        case .dollyZoom:
            c.distance = distance * exp(-s * 1.3)
            c.fov = 2 * atan(tan(fov * .pi / 360) * distance / c.distance) * 180 / .pi
        case .pan: c.turn(yaw: s * 0.9)
        case .tilt: c.turn(pitch: s * 0.7)
        }
        c.limit()
        return c
    }

    /// The small, slow wander of a camera held by hand.
    mutating func sway(_ amount: Float, time t: Float) {
        func wave(_ a: Float, _ p: Float) -> Float { sin(t * a + p) * 0.55 + sin(t * a * 2.17 + p * 1.7) * 0.3 + sin(t * a * 4.6 + p * 2.9) * 0.15 }
        let k = amount * amount
        turn(yaw: wave(1.3, 0.4) * 0.05 * k, pitch: wave(1.6, 2.1) * 0.04 * k)
        roll += wave(1.1, 4.2) * 0.03 * k
        target += (right * wave(0.9, 1.3) + up * wave(1.2, 3.4)) * distance * 0.02 * k
    }
}
