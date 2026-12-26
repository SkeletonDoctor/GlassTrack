import AppKit
import simd
import SwiftUI

enum CinemaTab: String, CaseIterable, Identifiable {
    case look = "Look", camera = "Camera", export = "Export"
    var id: String { rawValue }
}

enum CinemaGuide: String, CaseIterable, Identifiable {
    case none = "None", thirds = "Thirds", centre = "Centre cross", safe = "Safe areas"
    var id: String { rawValue }
}

enum CinemaAngle: String, CaseIterable, Identifiable {
    case front = "Front", back = "Back", left = "Left", right = "Right", top = "Top"
    var id: String { rawValue }
}

/// The live cinematic view's state: what is loaded, where the camera and playhead are, and export.
@MainActor
@Observable
final class CinemaSession {
    var tab = CinemaTab.look
    var guide = CinemaGuide.none
    var dragTurns = false                              // dragging looks around instead of orbiting
    private(set) var previewing = false
    private(set) var playhead = 0.5                    // 0…1; the middle of a preset move is the framing itself
    private(set) var free: CloudCamera?                // a view that isn't on the path (yet)
    private(set) var loading = false
    private(set) var shown: UUID?                      // the cloud that is ready to draw
    private(set) var problem: String?
    private(set) var exportProgress: Double?
    private(set) var exportMessage: String?
    private(set) var exported = 0
    private(set) var dots: [MapDot] = []

    struct MapDot { var p: SIMD3<Float>; var color: Color }

    private(set) var home = CloudCamera()
    @ObservationIgnored private(set) var take = CloudTake()
    @ObservationIgnored private(set) var renderer: CloudRenderer?
    @ObservationIgnored private weak var job: TrackJob?
    @ObservationIgnored private var started = 0.0
    @ObservationIgnored private let opened = CACurrentMediaTime()
    @ObservationIgnored private var loaded: (UUID, CloudEdit)?
    @ObservationIgnored private var task: Task<Void, Never>?

    func load(_ job: TrackJob) async {
        guard let cloud = job.cloud, let model = job.model else { return }
        let edit = job.cloudEdit
        if let l = loaded, l == (cloud.id, edit) { return }
        loading = true
        defer { loading = false }
        if loaded?.0 != cloud.id { shown = nil; loaded = nil; reset(job) }
        do {
            let r = try renderer ?? CloudRenderer()
            let rotation = job.cloudInfo.map { CloudInfo.viewer * $0.matrix.rotationOnly } ?? model.alignment
            let half = job.footage.map { $0.focal > 0 ? Float(max($0.size.width, $0.size.height)) / 2 / $0.focal : 0.64 } ?? 0.64
            let numbers = job.frameMap, fps = job.videoInfo?.fps ?? 24, film = job.inputKind == .video
            let (points, spacing, camera, frame, path) = await Task.detached { () -> ([CloudRenderer.Vertex], Float, CloudCamera, CloudFrame, CloudTake) in
                let frame = CloudFrame(points: cloud.positions, rotation: rotation)
                let camera = frame.camera(for: model, points: cloud.positions, halfLong: half)
                var take = frame.take(for: model, numbers: numbers, fps: fps, halfLong: half, distance: camera.distance)
                if !film { take.seconds = 0 }
                return (CloudRenderer.pack(cloud, edit: edit, frame: frame), cloud.estimatedSpacing * frame.scale, camera, frame, take)
            }.value
            guard !Task.isCancelled else { return }
            r.load(points, spacing: spacing, home: camera)
            // Untouched shots are held the way the footage was.
            if job.shot == CloudShot(), let f = job.footage?.size { job.shot.portrait = f.height > f.width }
            job.shot.fit(to: frame)
            Viewer.shared.history.settle(job, self)
            (renderer, home, take, loaded, problem) = (r, camera, path, (cloud.id, edit), nil)
            shown = cloud.id
            dots = stride(from: 0, to: points.count, by: max(1, points.count / 2600)).map {
                let v = points[$0], c = SIMD3<Double>(Double(v.color.x), Double(v.color.y), Double(v.color.z)) / 255
                return MapDot(p: SIMD3(v.x, v.y, v.z), color: Color(red: min(1, c.x * 1.2 + 0.12), green: min(1, c.y * 1.2 + 0.12), blue: min(1, c.z * 1.2 + 0.12)))
            }
        } catch { problem = error.localizedDescription }
    }

    private func reset(_ job: TrackJob) {
        self.job = job
        (previewing, free) = (false, nil)
        playhead = job.shot.move.isPreset ? 0.5 : 0
    }

    // MARK: Playback

    func play(_ on: Bool) {
        guard on != previewing, let job else { return }
        if on {
            free = nil
            if playhead > 0.995 || (job.shot.move.isPreset && playhead == 0.5) { playhead = 0 }
            started = CACurrentMediaTime() - playhead * job.shot.seconds
        } else { playhead = now }
        previewing = on
    }

    /// Where the shot is right now, 0…1.
    var now: Double {
        guard previewing, let s = job?.shot.seconds, s > 0 else { return playhead }
        return ((CACurrentMediaTime() - started) / s).truncatingRemainder(dividingBy: 1)
    }

    func seek(_ t: Double) {
        previewing = false
        free = nil
        playhead = max(0, min(1, t))
    }

    /// Changes how long the shot lasts. The playhead stays at the same point of the move, also while playing.
    func setLength(_ s: Double) {
        guard let job else { return }
        let t = now
        job.shot.seconds = max(CloudShot.lengths.lowerBound, min(CloudShot.lengths.upperBound, s))
        started = CACurrentMediaTime() - t * job.shot.seconds
    }

    /// Puts an earlier state back, for undo.
    func restore(_ shot: CloudShot, free: CloudCamera?, playhead t: Double, job: TrackJob) {
        let at = now
        job.shot = shot
        if previewing { started = CACurrentMediaTime() - at * shot.seconds } else { (self.free, playhead) = (free, t) }
    }

    /// The clock for drifting points. While playing it is the movie's own, so the preview is what gets exported.
    var clock: Float {
        previewing ? Float(now * (job?.shot.seconds ?? 1)) : Float(CACurrentMediaTime() - opened)
    }

    // MARK: Camera

    /// The camera that is on screen now.
    var pose: CloudPose {
        guard let shot = job?.shot else { return CloudPose(camera: home, focus: nil) }
        if previewing { return shot.filmed(at: now, home: home, take: take) }
        var p = shot.pose(at: playhead, home: home, take: take)
        if let free { p.camera = free }
        return p
    }

    /// Changes the camera on screen. A preset move shifts with it, and a keyframe under the playhead is updated.
    /// `keepsAim` is for moves around a locked aim point; otherwise the point moves along.
    func edit(keepsAim: Bool = false, _ body: (inout CloudCamera) -> Void) {
        guard let job else { return }
        play(false)
        let old = pose.camera
        var new = old
        body(&new)
        new.limit()
        guard new != old else { return }
        if let aim = job.shot.aim { if keepsAim { new.look(at: aim) } else { job.shot.aim = new.target } }
        switch job.shot.move {
        case .path:
            if free == nil, let i = job.shot.key(at: playhead) { job.shot.keys[i].camera = new } else { free = new }
        case .original: free = new
        default: job.shot.reframe(at: playhead, from: old, to: new, home: home)
        }
    }

    /// Straight ahead for the position fields and the map: the way the footage looked.
    var axes: (right: SIMD3<Float>, forward: SIMD3<Float>) {
        (SIMD3(cos(home.yaw), 0, sin(home.yaw)), SIMD3(sin(home.yaw), 0, -cos(home.yaw)))
    }

    func look(from a: CinemaAngle) {
        let turn: Float = switch a { case .front, .top: 0; case .back: .pi; case .left: .pi / 2; case .right: -.pi / 2 }
        let reach = renderer?.reach ?? 5, aspect = job?.shot.aspect ?? 1
        edit { [home] c in
            let half = min(c.halfHeight(aspect), c.halfHeight(aspect) * aspect)
            (c.yaw, c.pitch, c.roll) = (CloudCamera.near(home.yaw + turn, c.yaw), a == .top ? -.pi / 2 : 0, 0)
            c.target = .zero
            c.distance = reach * 1.15 / half + (a == .top ? 0 : reach * 0.5)
        }
    }

    func resetCamera() {
        guard let job else { return }
        play(false)
        (job.shot.camera, job.shot.aim, free) = (nil, nil, nil)
        if job.shot.move == .path { job.shot.keys = []; job.shot.move = .slide }
        if job.shot.move.isPreset { playhead = 0.5 }
    }

    func setAim(_ on: Bool) { job?.shot.aim = on ? pose.camera.target : nil }

    func focus(_ d: Double?) {
        guard let job else { return }
        if d != nil, job.shot.move == .path, free == nil, !previewing, let i = job.shot.key(at: playhead) { job.shot.keys[i].focus = d; return }
        job.shot.style.focus = d
        if d == nil { for i in job.shot.keys.indices { job.shot.keys[i].focus = nil } }
    }

    // MARK: Moves and keyframes

    func choose(_ m: CloudMove) {
        guard let job, m != job.shot.move else { return }
        play(false)
        let view = pose
        free = nil
        if m == .path {
            // Start from what is on screen; the next keyframes are added from there.
            if job.shot.keys.isEmpty { job.shot.keys = [CameraKey(t: 0, camera: view.camera)] }
            playhead = 0
        } else {
            if m == .turntable { job.shot.ease = .constant } else if job.shot.move == .turntable, job.shot.ease == .constant { job.shot.ease = .soft }
            if m == .original, take.seconds > 0 { job.shot.seconds = max(1, min(CloudShot.lengths.upperBound, (take.seconds * 10).rounded() / 10)) }
            playhead = m.isPreset ? 0.5 : 0
        }
        job.shot.move = m
    }

    func makeKeys() {
        guard let job else { return }
        play(false)
        free = nil
        job.shot.makeKeys(home: home, take: take)
        playhead = 0
    }

    /// Keeps the current view as a keyframe, or on a keyframe starts the next one.
    func addKey() {
        guard let job, job.shot.move == .path else { return }
        play(false)
        if free == nil, let i = job.shot.key(at: playhead) {
            playhead = job.shot.addKey(after: i)
            return
        }
        let p = pose
        if let i = job.shot.key(at: playhead) { job.shot.keys[i].camera = p.camera }
        else {
            job.shot.keys.append(CameraKey(t: playhead, camera: p.camera, focus: job.shot.keys.contains { $0.focus != nil } ? p.focus : nil))
            job.shot.sortKeys()
        }
        free = nil
    }

    func removeKey(_ id: UUID) {
        guard let job, job.shot.keys.count > 1 else { return }
        job.shot.keys.removeAll { $0.id == id }
        free = nil
    }

    /// Moves a keyframe in time, taking the playhead along.
    func moveKey(_ id: UUID, to t: Double) {
        guard let job, let i = job.shot.keys.firstIndex(where: { $0.id == id }) else { return }
        play(false)
        free = nil
        let gap = 0.01, others = job.shot.keys.filter { $0.id != id }.map(\.t)
        var at = max(0, min(1, t))
        if let near = others.min(by: { abs($0 - at) < abs($1 - at) }), abs(near - at) < gap { at = at >= near && near + gap <= 1 || near - gap < 0 ? near + gap : near - gap }
        job.shot.keys[i].t = at
        job.shot.sortKeys()
        playhead = at
    }

    // MARK: Export

    private func nextName(_ job: TrackJob, _ kind: String) -> URL {
        let taken = Set((try? FileManager.default.contentsOfDirectory(atPath: job.exportsDir.path))?.map { ($0 as NSString).deletingPathExtension } ?? [])
        var n = 1
        while taken.contains("\(job.name)_\(kind)_\(n)") { n += 1 }
        return job.exportsDir.appendingPathComponent("\(job.name)_\(kind)_\(n)")
    }

    func export() {
        guard let job, let renderer, exportProgress == nil else { return }
        let shot = job.shot, base = nextName(job, "cinematic"), url = shot.file.ext.map { base.appendingPathExtension($0) } ?? base
        let (home, take) = (home, take)
        exportProgress = 0
        exportMessage = nil
        let report: @Sendable (Double) -> Void = { [weak self] p in
            Task { @MainActor in if self?.exportProgress != nil { self?.exportProgress = p } }
        }
        task = Task {
            do {
                let own = try CloudRenderer()
                own.share(renderer)
                try await Task.detached {
                    try await CloudVideo.export(renderer: own, shot: shot, home: home, take: take, to: url, progress: report)
                }.valueWithCancellation()
                exported += 1
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch is CancellationError {
            } catch { exportMessage = error.localizedDescription }
            exportProgress = nil
        }
    }

    /// Saves the picture that is on screen, at the export size.
    func saveStill() {
        guard let job, let renderer else { return }
        let shot = job.shot, pose = pose, time = clock, url = nextName(job, "still").appendingPathExtension("png")
        exportMessage = nil
        Task {
            do {
                let own = try CloudRenderer()
                own.share(renderer)
                try await Task.detached { try await CloudVideo.still(renderer: own, shot: shot, pose: pose, time: time, to: url) }.value
                exported += 1
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { exportMessage = error.localizedDescription }
        }
    }

    func cancelExport() { task?.cancel() }
}

private extension Task where Failure == any Error {
    /// Awaits a detached task and passes cancellation on to it.
    func valueWithCancellation() async throws -> Success {
        try await withTaskCancellationHandler { try await value } onCancel: { cancel() }
    }
}
