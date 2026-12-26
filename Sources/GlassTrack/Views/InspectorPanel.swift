import SwiftUI

/// The right-hand panel for a job: progress while it runs, results and controls when it's done.
struct InspectorPanel: View {
    @Bindable var job: TrackJob
    @Bindable var viewer: Viewer
    @Environment(JobStore.self) private var store
    @State private var cloudSheet = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    switch job.status {
                    case .finished: results
                    default: progress
                    }
                }
                .padding(18)
            }
            .scrollIndicators(.never)
            footer.padding(.horizontal, 18).padding(.bottom, 18).padding(.top, 10)
        }
        .glassPanel(width: 300)
        .sheet(isPresented: $cloudSheet) { CloudSheet(job: job) }
        .sheet(isPresented: $viewer.showLog) { LogSheet(job: job) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(job.name).font(.title2.weight(.semibold)).lineLimit(2).truncationMode(.middle)
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }
    }

    private var subtitle: String {
        switch job.status {
        case .finished: "\(job.settings.mode.title), done in \(TrackJob.format(job.workTime))"
        case .running: job.currentStage?.id.title ?? "Starting"
        case .idle: "Waiting for the job before it"
        case .failed: "Couldn't finish"
        case .cancelled: "Stopped"
        }
    }

    // MARK: Finished

    @ViewBuilder private var results: some View {
        if job.settings.mode == .track { trackResults } else { cloudSummary }
        Rule()
        if let cloud = job.cloud, let kind = viewer.kind(for: job), kind != .footage {
            if kind == .cinema { CinemaControls(job: job, session: viewer.cinema) }
            else { CloudEditor(job: job, viewer: viewer, cloud: cloud) }
            Rule()
        }
        ExportList(job: job, refresh: viewer.cinema.exported)
        Rule()
        VStack(spacing: 8) {
            Button(job.cloudInfo == nil ? "Add Point Cloud…" : "Build Cloud Again…") { cloudSheet = true }
            HStack(spacing: 8) {
                Button("Finder") { NSWorkspace.shared.activateFileViewerSelecting([job.projectDir]) }.help("Show the project folder in Finder")
                Button("Log") { viewer.showLog = true }.help("Show everything the tools printed")
            }
        }
        .buttonStyle(.quiet)
    }

    @ViewBuilder private var trackResults: some View {
        let q = job.frameQuality, missing = q.filter { $0.error == nil }.count
        VStack(spacing: 8) {
            if let s = job.stats {
                let r = Self.rating(error: s.meanReprojectionError ?? 9, solved: Double(s.registeredImages) / Double(max(s.totalImages, 1)))
                HStack { Text("Quality").foregroundStyle(.secondary); Spacer(); Text(r.0).fontWeight(.medium).foregroundStyle(r.1) }
                ValueRow("Error", s.meanReprojectionError.map { String(format: "%.2f px", $0) } ?? "–")
                ValueRow("Frames solved", "\(s.registeredImages) / \(s.totalImages)")
                ValueRow("Points", s.points.formatted())
                ValueRow("Track length", s.meanTrackLength.map { String(format: "%.1f frames", $0) } ?? "–")
            }
            if let c = job.cloudInfo { ValueRow("Dense points", c.points.formatted()) }
        }
        if missing > 0 {
            Label("\(missing) frame\(missing == 1 ? "" : "s") didn't solve (red in the timeline). Blender interpolates the camera across them.",
                  systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var cloudSummary: some View {
        let metres = job.settings.cameraHeight > 0 && job.cloudInfo?.levelled == true
        VStack(spacing: 8) {
            if let c = job.cloudInfo {
                ValueRow("Points", c.points.formatted())
                ValueRow("Spacing", metres ? String(format: "%.1f cm", c.spacing * 100) : String(format: "%.3f units", c.spacing))
                ValueRow("Levelled on", c.levelled ? "Ground" : "Camera angle")
            }
            if let s = job.stats { ValueRow("Frames used", "\(s.registeredImages) / \(s.totalImages)") }
        }
    }

    static func rating(error: Double, solved: Double) -> (String, Color) {
        if solved < 0.7 { return ("Partial", .orange) }
        switch error {
        case ..<0.6: return ("Excellent", Theme.good)
        case ..<1.0: return ("Good", Theme.good)
        case ..<2.0: return ("Fair", .yellow)
        default: return ("Poor", .red)
        }
    }

    // MARK: Running, failed, stopped

    @ViewBuilder private var progress: some View {
        if case .failed(let message) = job.status {
            Text(message.split(separator: "\n").first.map(String.init) ?? message)
                .foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: 13) {
            ForEach(job.stages.filter { $0.state != .skipped }) { StageRow(stage: $0) }
        }
        Button("Log") { viewer.showLog = true }.buttonStyle(.quiet).help("Show everything the tools printed")
    }

    @ViewBuilder private var footer: some View {
        switch job.status {
        case .finished:
            if let blend = job.blendURL {
                PrimaryButton("Open in Blender") { NSWorkspace.shared.open(blend) }
            } else {
                PrimaryButton("Show Files") {
                    let d = FileManager.default.fileExists(atPath: job.exportsDir.path) ? job.exportsDir : job.projectDir
                    NSWorkspace.shared.activateFileViewerSelecting([d])
                }
            }
        case .running:
            Button("Stop") { job.cancel() }.buttonStyle(.quiet).help("Finished steps are kept, so you can carry on later")
        case .idle:
            Button("Remove") { store.remove(job) }.buttonStyle(.quiet)
        case .failed, .cancelled:
            VStack(spacing: 8) {
                if job.stages.contains(where: { $0.state == .done }) {
                    Button("Start Over") { store.retry(job, fromScratch: true) }.buttonStyle(.quiet)
                }
                PrimaryButton(job.status == .cancelled ? "Carry On" : "Try Again") { store.retry(job) }
            }
        }
    }
}

private struct StageRow: View {
    let stage: StageProgress
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            mark.frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(stage.id.title).foregroundStyle(stage.state == .pending ? .secondary : .primary)
                if stage.state == .running, !stage.detail.isEmpty {
                    Text(stage.detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            if let start = stage.startedAt, stage.state == .done || stage.state == .running {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(TrackJob.format((stage.finishedAt ?? Date()).timeIntervalSince(start))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.top, 2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var mark: some View {
        switch stage.state {
        case .done: Image(systemName: "checkmark").font(.callout.weight(.bold)).foregroundStyle(Theme.accent).accessibilityLabel("Done")
        case .running: ProgressRing(progress: stage.fraction).frame(width: 17, height: 17).accessibilityLabel("Running")
        case .failed: Image(systemName: "xmark").font(.callout.weight(.bold)).foregroundStyle(.red).accessibilityLabel("Failed")
        default: Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1.5).frame(width: 14, height: 14).accessibilityLabel("Waiting")
        }
    }
}

/// Files written for other apps. A click shows the file in Finder.
private struct ExportList: View {
    let job: TrackJob
    var refresh = 0
    @State private var files: [URL] = []

    nonisolated private static let order = ["blend", "mp4", "mov", "", "png", "jsx", "fbx", "abc", "nk", "chan", "ply", "las", "xyz", "glb"]
    /// " 2" for "…_cinematic_2.mp4".
    private func number(_ u: URL) -> String {
        u.deletingPathExtension().lastPathComponent.split(separator: "_").last.flatMap { Int($0) }.map { " \($0)" } ?? ""
    }

    private func info(_ u: URL) -> (title: String, use: String, symbol: String) {
        if u.lastPathComponent.hasSuffix("_mesh.ply") { return ("Mesh PLY", "Any 3D app", "triangle") }
        switch u.pathExtension.lowercased() {
        case "mp4", "mov": return ("Movie" + number(u), u.pathExtension.uppercased(), "film")
        case "": return ("Pictures" + number(u), "PNG sequence", "photo.stack")
        case "png": return ("Still" + number(u), "PNG", "photo")
        case "fbx": return ("FBX", "Maya, C4D, Unreal", "cube")
        case "abc": return ("Alembic", "Houdini, Maya", "circle.hexagongrid")
        case "jsx": return ("After Effects", "Script", "sparkles.tv")
        case "nk": return ("Nuke", "Camera node", "camera.aperture")
        case "chan": return ("Nuke .chan", "Camera import", "list.number")
        case "ply": return ("PLY", "Blender, Houdini", "circle.grid.3x3.fill")
        case "las": return ("LAS", "Unreal, CloudCompare", "mountain.2")
        case "xyz": return ("XYZ", "Plain text", "text.alignleft")
        case "glb": return ("Mesh GLB", "Web, game engines", "triangle")
        default: return (u.pathExtension.uppercased(), "", "doc")
        }
    }

    var body: some View {
        PanelSection("Files") {
            if files.isEmpty { Text("Camera files are written when Blender is installed.").font(.caption).foregroundStyle(.secondary) }
            VStack(spacing: 0) {
                ForEach(files, id: \.self) { u in
                    let i = info(u)
                    Button { NSWorkspace.shared.activateFileViewerSelecting([u]) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: i.symbol).frame(width: 20).foregroundStyle(.secondary)
                            Text(i.title)
                            Spacer()
                            Text(i.use).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.vertical, 5).contentShape(.rect)
                    }
                    .buttonStyle(.plain).help("Show \(u.lastPathComponent) in Finder")
                }
            }
        }
        .task(id: [job.finishedAt.map { "\($0)" } ?? "", "\(refresh)"]) {
            let all = (try? FileManager.default.contentsOfDirectory(at: job.exportsDir, includingPropertiesForKeys: nil)) ?? []
            func rank(_ u: URL) -> Int { (Self.order.firstIndex(of: u.pathExtension.lowercased()) ?? 99) * 2 + (u.lastPathComponent.contains("_mesh.") ? 1 : 0) }
            files = all.filter { Self.order.contains($0.pathExtension.lowercased()) && (!$0.pathExtension.isEmpty || $0.lastPathComponent.contains("_cinematic_")) }
                .sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
    }
}

private struct LogSheet: View {
    let job: TrackJob
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Log").font(.title2.weight(.semibold))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(job.log.suffix(1500).enumerated()), id: \.offset) { i, line in
                            Text(line).font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(line.hasPrefix("──") ? Theme.accent : line.hasPrefix("✗") ? .red : .primary.opacity(0.85))
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).id(i)
                        }
                    }
                    .padding(10)
                }
                .background(.black.opacity(0.25), in: .rect(cornerRadius: 12))
                .onChange(of: job.log.count, initial: true) { proxy.scrollTo(min(job.log.count, 1500) - 1, anchor: .bottom) }
            }
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(job.log.joined(separator: "\n"), forType: .string)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 720, height: 520)
    }
}
