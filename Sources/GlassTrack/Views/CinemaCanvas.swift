import MetalKit
import SwiftUI

/// The live cinematic view's state: what is loaded, where the camera is, and movie export.
@MainActor
@Observable
final class CinemaSession {
    var previewing = false { didSet { if previewing { started = CACurrentMediaTime() } } }
    private(set) var loading = false
    private(set) var problem: String?
    private(set) var exportProgress: Double?
    private(set) var exportMessage: String?
    private(set) var exported = 0

    @ObservationIgnored private(set) var renderer: CloudRenderer?
    @ObservationIgnored private(set) var home = CloudCamera()
    @ObservationIgnored private var started = 0.0
    @ObservationIgnored private var loaded: (UUID, CloudEdit)?
    @ObservationIgnored private var task: Task<Void, Never>?

    func load(_ job: TrackJob) async {
        guard let cloud = job.cloud, let model = job.model else { return }
        let edit = job.cloudEdit
        if let l = loaded, l == (cloud.id, edit) { return }
        loading = true
        defer { loading = false }
        do {
            let r = try renderer ?? CloudRenderer()
            let rotation = job.cloudInfo.map { CloudInfo.viewer * $0.matrix.rotationOnly } ?? model.alignment
            let half = job.footage.map { $0.focal > 0 ? Float($0.size.height) / 2 / $0.focal : 0.36 } ?? 0.36
            let (points, spacing, camera) = await Task.detached { () -> ([CloudRenderer.Vertex], Float, CloudCamera) in
                let frame = CloudFrame(points: cloud.positions, rotation: rotation)
                return (CloudRenderer.pack(cloud, edit: edit, frame: frame), cloud.estimatedSpacing * frame.scale,
                        frame.camera(for: model, points: cloud.positions, halfHeight: half))
            }.value
            guard !Task.isCancelled else { return }
            r.load(points, spacing: spacing, home: camera)
            (renderer, home, loaded, problem) = (r, camera, (cloud.id, edit), nil)
        } catch { problem = error.localizedDescription }
    }

    /// The camera for this instant: the framing itself, or a point along the move while previewing.
    func camera(for job: TrackJob) -> CloudCamera {
        let base = job.shot.camera ?? home
        guard previewing else { return base }
        let t = (CACurrentMediaTime() - started).truncatingRemainder(dividingBy: job.shot.seconds) / job.shot.seconds
        return base.moved(job.shot.move, amount: Float(job.shot.moveAmount), t: Float(t))
    }

    func export(_ job: TrackJob) {
        guard let renderer, exportProgress == nil else { return }
        let shot = job.shot, camera = shot.camera ?? home, dir = job.exportsDir, ext = shot.proRes ? "mov" : "mp4"
        var n = 1
        func file(_ n: Int, _ e: String) -> URL { dir.appendingPathComponent("\(job.name)_cinematic_\(n).\(e)") }
        while ["mp4", "mov"].contains(where: { FileManager.default.fileExists(atPath: file(n, $0).path) }) { n += 1 }
        let url = file(n, ext)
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
                    try await CloudVideo.export(renderer: own, shot: shot, camera: camera, to: url, progress: report)
                }.valueWithCancellation()
                exported += 1
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch is CancellationError {
            } catch { exportMessage = error.localizedDescription }
            exportProgress = nil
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

/// The cloud drawn as film. The outlined area is exactly what an exported movie shows.
struct CinemaCanvas: View {
    @Bindable var job: TrackJob
    @Bindable var session: CinemaSession
    var insets: EdgeInsets

    private struct Key: Equatable { var cloud: UUID?; var edit: CloudEdit }

    var body: some View {
        GeometryReader { g in
            let pic = picture(in: g.size)
            ZStack(alignment: .topLeading) {
                if session.renderer != nil { CinemaView(job: job, session: session, picture: pic, size: g.size) }
                RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(session.previewing ? 0.12 : 0.28), lineWidth: 1)
                    .frame(width: pic.width, height: pic.height).offset(x: pic.minX, y: pic.minY).allowsHitTesting(false)
                if session.loading || session.problem != nil {
                    Group { if let p = session.problem { Text(p) } else { ProgressView().controlSize(.large) } }
                        .frame(width: pic.width, height: pic.height).offset(x: pic.minX, y: pic.minY)
                }
            }
        }
        .task(id: Key(cloud: job.cloud?.id, edit: job.cloudEdit)) { await session.load(job) }
        .onDisappear { session.previewing = false }
    }

    private func picture(in size: CGSize) -> CGRect {
        let area = CGRect(x: insets.leading, y: insets.top, width: max(50, size.width - insets.leading - insets.trailing), height: max(50, size.height - insets.top - insets.bottom))
        let (w, h) = job.shot.format.size, k = min(area.width / CGFloat(w), area.height / CGFloat(h))
        let s = CGSize(width: CGFloat(w) * k, height: CGFloat(h) * k)
        return CGRect(x: area.midX - s.width / 2, y: area.midY - s.height / 2, width: s.width, height: s.height)
    }
}

private struct CinemaView: NSViewRepresentable {
    let job: TrackJob
    let session: CinemaSession
    var picture: CGRect
    var size: CGSize

    func makeNSView(context: Context) -> CinemaMTKView {
        let v = CinemaMTKView(frame: .zero, device: session.renderer?.device)
        v.colorPixelFormat = .bgra8Unorm
        v.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        v.preferredFramesPerSecond = 60
        v.autoResizeDrawable = false
        v.delegate = v
        v.setAccessibilityElement(true)
        v.setAccessibilityLabel("Cinematic view of the point cloud")
        v.setAccessibilityHelp("Drag to orbit, scroll to pan, pinch to zoom, click to focus")
        updateNSView(v, context: context)
        return v
    }

    func updateNSView(_ v: CinemaMTKView, context: Context) {
        (v.job, v.session, v.picture, v.fullSize) = (job, session, picture, size)
    }
}

final class CinemaMTKView: MTKView, MTKViewDelegate {
    var job: TrackJob?
    var session: CinemaSession?
    var picture = CGRect.zero
    var fullSize = CGSize.zero
    private let start = CACurrentMediaTime()
    private var dragged = false
    private var lastDraw = 0.0

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let job, let session, let renderer = session.renderer, fullSize.width > 1 else { return }
        // A covered window only needs a picture to show when it comes back.
        let now = CACurrentMediaTime()
        if window?.occlusionState.contains(.visible) != true, now - lastDraw < 1 { return }
        lastDraw = now
        // Full Retina is wasted on soft, moving points; cap the width to keep playback smooth.
        let scale = min(window?.backingScaleFactor ?? 2, max(1, 2400 / fullSize.width))
        let wanted = CGSize(width: (fullSize.width * scale).rounded(), height: (fullSize.height * scale).rounded())
        if drawableSize != wanted { drawableSize = wanted }
        guard let drawable = currentDrawable, let pass = currentRenderPassDescriptor else { return }
        let region = CGRect(x: picture.minX * scale, y: picture.minY * scale, width: picture.width * scale, height: picture.height * scale)
        renderer.draw(to: pass, width: drawable.texture.width, height: drawable.texture.height, camera: session.camera(for: job), style: job.shot.style,
                      time: Float(CACurrentMediaTime() - start), live: true, region: region, present: drawable)
    }

    // MARK: Camera

    private func change(_ body: (inout CloudCamera) -> Void) {
        guard let job, let session else { return }
        session.previewing = false
        var c = job.shot.camera ?? session.home
        body(&c)
        job.shot.camera = c
    }

    override func mouseDown(with event: NSEvent) { dragged = false; window?.makeFirstResponder(self) }

    override func mouseDragged(with event: NSEvent) {
        dragged = true
        if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) { pan(event.deltaX, event.deltaY); return }
        change { c in
            c.yaw += Float(event.deltaX) * 0.005
            c.pitch = max(-1.45, min(1.45, c.pitch - Float(event.deltaY) * 0.005))
        }
    }

    override func rightMouseDragged(with event: NSEvent) { pan(event.deltaX, event.deltaY) }

    private func pan(_ dx: CGFloat, _ dy: CGFloat) {
        change { c in
            let unit = 2 * tan(c.fov * .pi / 360) * c.distance / Float(max(picture.height, 1)), up = simd_cross(c.right, c.forward)
            c.target += (up * Float(dy) - c.right * Float(dx)) * unit
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) { pan(event.scrollingDeltaX, event.scrollingDeltaY) }
        else { zoom(Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.005 : 0.05)) }
    }

    override func magnify(with event: NSEvent) { zoom(Float(event.magnification)) }
    private func zoom(_ amount: Float) { change { $0.distance = max(0.1, min(200, $0.distance * exp(-amount))) } }

    /// A click focuses the lens on what is under the pointer.
    override func mouseUp(with event: NSEvent) {
        guard !dragged, let job, let session, let renderer = session.renderer else { return }
        let p = convert(event.locationInWindow, from: nil)
        let x = Float((p.x - picture.midX) / (picture.width / 2)), y = Float((p.y - (bounds.height - picture.midY)) / (picture.height / 2))
        if let d = renderer.distance(session.camera(for: job), at: SIMD2(x, y), aspect: Float(picture.width / picture.height), radius: 0.08) {
            job.shot.style.focus = Double(d)
        }
    }
}

/// Playback of the move, and the camera's reset controls.
struct CinemaDock: View {
    @Bindable var job: TrackJob
    @Bindable var session: CinemaSession
    var body: some View {
        HStack(spacing: 16) {
            Button { session.previewing.toggle() } label: {
                Label(session.previewing ? "Stop" : "Play Shot", systemImage: session.previewing ? "stop.fill" : "play.fill").fontWeight(.medium).frame(minWidth: 88, alignment: .leading).contentShape(.rect)
            }
            .help("Preview the camera move (Space)")
            Divider().frame(height: 18)
            Button("Reset Camera") { job.shot.camera = nil }.disabled(job.shot.camera == nil)
            Button("Auto Focus") { job.shot.style.focus = nil }.disabled(job.shot.style.focus == nil)
                .help("Click anywhere in the picture to focus there")
        }
        .buttonStyle(.plain).lineLimit(1).fixedSize().padding(.horizontal, 20).frame(height: 44).glassEffect(.regular, in: .capsule)
    }
}

/// Look, camera move and movie export.
struct CinemaControls: View {
    @Bindable var job: TrackJob
    @Bindable var session: CinemaSession
    @State private var lens = false
    @State private var colour = false

    private var preset: Binding<CloudPreset?> {
        Binding(get: { var s = job.shot.style; s.focus = nil; return CloudPreset.allCases.first { $0.style == s } },
                set: { if let p = $0 { let f = job.shot.style.focus; job.shot.style = p.style; job.shot.style.focus = f } })
    }

    var body: some View {
        PanelSection("Look") {
            SettingRow("Preset") {
                Picker("Preset", selection: preset) {
                    if preset.wrappedValue == nil { Text("Custom").tag(CloudPreset?.none) }
                    ForEach(CloudPreset.allCases) { Text($0.title).tag(CloudPreset?.some($0)) }
                }
                .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
            }
            slider("Point size", $job.shot.style.pointSize, 0.3...4, String(format: "%.1f×", job.shot.style.pointSize))
            amount("Big points", $job.shot.style.variation)
            amount("Break up", $job.shot.style.breakup)
            amount("Loose points", $job.shot.style.scatter)
            amount("Drift", $job.shot.style.drift)
        }
        Rule()
        MoreRow(title: "Lens and light", open: $lens) {
            VStack(spacing: 10) {
                amount("Blur", $job.shot.style.blur)
                amount("Glow", $job.shot.style.glow)
                amount("Travelling light", $job.shot.style.sweep)
                slider("Exposure", $job.shot.style.exposure, -2...2, String(format: "%+.1f", job.shot.style.exposure))
            }
        }
        Rule()
        MoreRow(title: "Colour", open: $colour) {
            VStack(spacing: 10) {
                amount("Contrast", $job.shot.style.contrast)
                slider("Saturation", $job.shot.style.saturation, -1...1, percent(job.shot.style.saturation))
                slider("Warmth", $job.shot.style.warmth, -1...1, percent(job.shot.style.warmth))
                amount("Grain", $job.shot.style.grain)
            }
        }
        Rule()
        PanelSection("Shot") {
            MenuRow(title: "Camera move", selection: $job.shot.move, options: CloudMove.allCases) { $0.title }
            if job.shot.move != .still { slider("Amount", $job.shot.moveAmount, -1...1, percent(job.shot.moveAmount)) }
            StepperRow(title: "Length", value: Binding(get: { Int(job.shot.seconds) }, set: { job.shot.seconds = Double($0) }), range: 2...60) { "\($0) s" }
            MenuRow(title: "Size", selection: $job.shot.format, options: CloudVideoFormat.allCases) { $0.title }
            SettingRow("Frame rate") {
                Picker("Frame rate", selection: $job.shot.fps) { ForEach([24, 25, 30, 60], id: \.self) { Text("\($0) fps").tag($0) } }
                    .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
            }
            ToggleRow("ProRes", note: job.shot.proRes ? "Large files for editing and grading." : nil, isOn: $job.shot.proRes)
            if let p = session.exportProgress {
                HStack(spacing: 10) {
                    ProgressView(value: p)
                    Button("Cancel") { session.cancelExport() }.buttonStyle(.quietCompact)
                }
            } else {
                Button("Export Movie") { session.export(job) }.buttonStyle(.quiet).disabled(session.loading || session.renderer == nil)
            }
            if let m = session.exportMessage { Text(m).font(.caption).foregroundStyle(.red) }
        }
    }

    private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    private func amount(_ t: String, _ b: Binding<Double>) -> some View { slider(t, b, 0...1, percent(b.wrappedValue)) }
    private func slider(_ t: String, _ b: Binding<Double>, _ r: ClosedRange<Double>, _ text: String) -> some View {
        SliderRow(title: t, value: b, range: r, text: text)
    }
}
