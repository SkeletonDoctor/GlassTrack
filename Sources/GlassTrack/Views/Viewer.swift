import SwiftUI

enum CanvasKind: String, CaseIterable, Identifiable {
    case cinema, scene, footage, depth
    var id: String { rawValue }
    var title: String {
        switch self {
        case .cinema: "Cinematic"
        case .scene: "3D"
        case .footage: "Footage"
        case .depth: "Depth"
        }
    }
}

enum Viewpoint: Equatable { case overview, top, side, camera }

/// What the main window is showing: canvas, frame, playback and look. Shared with the menu bar.
@MainActor
@Observable
final class Viewer {
    static let shared = Viewer()

    private(set) var canvas: CanvasKind = .scene
    private var chosen = false        // the user picked a canvas, so stop switching on their behalf
    let cinema = CinemaSession()
    @ObservationIgnored let history = ShotHistory()
    var frame = 0
    var playing = false { didSet { if playing, !oldValue { play() } } }
    var showPoints = true
    var panelsHidden = false
    var showLog = false

    // 3D look
    var coloring: CloudColoring = .photo
    var pointScale = 1.0
    var showGrid = true
    var showCameras: Bool?            // nil = shown for camera tracks, hidden for point clouds
    var cropping = false
    private(set) var viewpoint: Viewpoint = .overview
    private(set) var viewpointToken = 0

    @ObservationIgnored weak var job: TrackJob?

    func look(from v: Viewpoint) { viewpoint = v; viewpointToken += 1 }

    /// Called when another job is shown.
    func reset(for job: TrackJob?) {
        self.job = job
        playing = false
        frame = (job?.footage?.frames.count ?? 0) / 3
        cropping = false
        viewpoint = .overview
        viewpointToken += 1
        coloring = .photo
        showCameras = nil
        chosen = false
        canvas = job?.cloudInfo != nil && job?.settings.mode == .cloud ? .cinema : .scene
    }

    func show(_ k: CanvasKind) { canvas = k; chosen = true }

    func available(for job: TrackJob) -> [CanvasKind] {
        var c: [CanvasKind] = []
        if job.status == .finished, job.cloud != nil { c.append(.cinema) }
        if job.model != nil { c.append(.scene) }
        if job.footage != nil || (job.status != .finished && job.thumbnail != nil) { c.append(.footage) }
        if job.status == .running, job.depthPreview != nil { c.append(.depth) }
        return c
    }

    /// The canvas to show: the user's choice, else whatever says most about the job right now.
    func kind(for job: TrackJob) -> CanvasKind? {
        let a = available(for: job)
        if chosen || job.status == .finished, a.contains(canvas) { return canvas }
        return a.contains(.depth) ? .depth : a.contains(.scene) ? .scene : a.first
    }

    func togglePlayback() {
        if let job, kind(for: job) == .cinema { cinema.play(!cinema.previewing) } else { playing.toggle() }
    }

    func step(_ by: Int) {
        guard let n = job?.footage?.frames.count, n > 0 else { return }
        playing = false
        frame = max(0, min(n - 1, frame + by))
    }

    private func play() {
        Task {
            while playing, let t = job?.footage, t.frames.count > 1 {
                let i = min(frame, t.frames.count - 1), next = (i + 1) % t.frames.count
                let gap = next > i ? Double(t.frames[next].number - t.frames[i].number) / max(job?.videoInfo?.fps ?? 24, 1) : 0.1
                try? await Task.sleep(for: .seconds(min(0.5, max(1 / 30, gap))))
                guard playing else { break }
                frame = next
            }
            playing = false
        }
    }
}
