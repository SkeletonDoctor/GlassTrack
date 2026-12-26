import SwiftUI
import UniformTypeIdentifiers

/// The window: a full-size canvas with glass panels floating over it.
struct ContentView: View {
    @Environment(JobStore.self) private var store
    @Environment(Toolchain.self) private var toolchain
    @Environment(Updater.self) private var updater
    @State private var viewer = Viewer.shared
    @State private var draft: TrackJob?
    @State private var targeted = false
    @State private var importing = false
    @State private var refusal: String?

    var body: some View {
        @Bindable var updater = updater
        ZStack {
            Theme.backdrop
            if !toolchain.isReady {
                SetupView()
            } else if let job = store.selectedJob {
                JobCanvas(job: job, viewer: viewer).id(job.id)
            } else if let draft {
                DraftCanvas(job: draft)
            } else {
                welcome.padding(.leading, 226)
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .leading) {
            if toolchain.isReady && !viewer.panelsHidden { LibraryPanel().padding(12).ignoresSafeArea() }
        }
        .overlay(alignment: .trailing) {
            if toolchain.isReady && !viewer.panelsHidden {
                Group {
                    if let job = store.selectedJob { InspectorPanel(job: job, viewer: viewer).id(job.id) }
                    else if let draft { DraftPanel(job: draft, onCancel: { self.draft = nil }, onStart: { start(draft) }).id(draft.id) }
                }
                .padding(12).ignoresSafeArea()
            }
        }
        .overlay {
            if targeted, toolchain.isReady {
                RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Theme.accent, lineWidth: 3).padding(6).ignoresSafeArea().allowsHitTesting(false)
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .modifier(TallTitlebar())
        .dropDestination(for: URL.self) { urls, _ in
            guard toolchain.isReady, !urls.isEmpty else { return false }
            load(urls)
            return true
        } isTargeted: { targeted = $0 }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .video, .mpeg4Movie, .quickTimeMovie, .folder, .image], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { load(urls) }
        }
        .alert("These can’t be used", isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } })) { Button("OK") {} } message: { Text(refusal ?? "") }
        .sheet(isPresented: $updater.showSheet) { UpdateSheet() }
        .onAppear { toolchain.refresh(); consumePending() }
        .onChange(of: store.pendingOpen) { consumePending() }
    }

    private var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "viewfinder").font(.system(size: 54, weight: .ultraLight)).foregroundStyle(targeted ? Theme.accent : .secondary)
            Text("Drop a video, photos or a folder").font(.title2.weight(.semibold))
            Text("Track the camera, or scan the scene into a point cloud.").foregroundStyle(.secondary)
            Button("Choose Files…") { importing = true }
                .buttonStyle(.primaryCompact).keyboardShortcut("o").padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func consumePending() {
        let urls = store.pendingOpen
        guard !urls.isEmpty else { return }
        store.pendingOpen = []
        load(urls)
    }

    /// One video or one folder is used as it is. Several files, or a mix of files and folders, become a set of photos.
    private func load(_ urls: [URL]) {
        urls.forEach { _ = $0.startAccessingSecurityScopedResource() }
        func isFolder(_ u: URL) -> Bool { (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        let job: TrackJob
        if let video = urls.first(where: { !isFolder($0) && !PhotoReader.isPhoto($0) }) {
            job = TrackJob(input: video, settings: store.defaultSettings, outputRoot: store.outputRoot)
        } else if urls.count == 1, let folder = urls.first, isFolder(folder) {
            guard !TrackJob.listImages(in: folder).isEmpty else { refusal = "There are no photos directly inside “\(folder.lastPathComponent)”."; return }
            job = TrackJob(input: folder, settings: store.defaultSettings, outputRoot: store.outputRoot)
        } else {
            let photos = urls.flatMap { isFolder($0) ? TrackJob.listImages(in: $0) : [$0] }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            guard photos.count > 2 else {
                refusal = "Depth comes from comparing photos taken from different places. Choose at least 3 that overlap; 20 to 60 work best."
                return
            }
            job = TrackJob(photos: photos, settings: store.defaultSettings, outputRoot: store.outputRoot)
            job.settings.mode = .cloud
        }
        if job.inputKind == .imageFolder { job.settings.sampling = .everyNth }
        store.selection = nil
        draft = job
        Task { await job.loadInputPreview() }
    }

    private func start(_ job: TrackJob) {
        draft = nil
        store.enqueue(job)
    }
}

private struct DraftCanvas: View {
    let job: TrackJob
    var body: some View {
        if let image = job.thumbnail { FilledImage(image: image) } else { ProgressView().controlSize(.large) }
    }
}

struct FilledImage: View {
    let image: NSImage
    var body: some View {
        GeometryReader { g in
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).frame(width: g.size.width, height: g.size.height).clipped()
        }
        .accessibilityHidden(true)
    }
}

/// The solve or cloud itself, with the canvas switch, playback and progress docked around it.
private struct JobCanvas: View {
    @Bindable var job: TrackJob
    @Bindable var viewer: Viewer
    private var available: [CanvasKind] { viewer.available(for: job) }
    private var kind: CanvasKind? { viewer.kind(for: job) }

    private var frame: Int { job.status == .finished ? viewer.frame : max(0, (job.footage?.cameraIndex.lastIndex { $0 != nil }) ?? 0) }
    private var showsCameras: Bool { viewer.showCameras ?? (job.settings.mode == .track || job.status != .finished) }
    private var left: CGFloat { viewer.panelsHidden ? 14 : 238 }
    private var right: CGFloat { viewer.panelsHidden ? 14 : 324 }

    var body: some View {
        ZStack {
            switch kind {
            case .cinema: CinemaCanvas(job: job, session: viewer.cinema, insets: EdgeInsets(top: 64, leading: left, bottom: 84, trailing: right))
            case .scene: if let m = job.model { scene(m, interactive: true) }
            case .footage: footage
            case .depth: if let d = job.depthPreview { FilledImage(image: d) }
            case nil:
                if job.status == .finished {
                    if job.loadingResults { ProgressView("Loading…").controlSize(.large) }
                    else { ContentUnavailableView("The project files are missing", systemImage: "questionmark.folder", description: Text(job.projectDir.path(percentEncoded: false))).padding(.leading, left).padding(.trailing, right) }
                } else { ProgressView().controlSize(.large) }
            }
        }
        .overlay(alignment: .top) { topBar.padding(.top, 12).padding(.leading, viewer.panelsHidden ? 100 : left).padding(.trailing, right) }
        .overlay(alignment: .bottom) { dock.padding(.bottom, 14).padding(.leading, left).padding(.trailing, right) }
        .modifier(ShotUndo(job: job, viewer: viewer))
        .task(id: job.status == .finished) {
            await job.loadResults()
            viewer.reset(for: job)
        }
    }

    private func scene(_ m: SparseModel, interactive: Bool) -> some View {
        SceneCanvas(model: m, cloud: job.status == .finished ? job.cloud : nil, info: job.status == .finished ? job.cloudInfo : nil,
                    footage: job.footage, frame: frame,
                    look: .init(coloring: viewer.coloring, pointScale: interactive ? viewer.pointScale : 1, grid: interactive && viewer.showGrid,
                                cameras: showsCameras || !interactive, edit: job.cloudEdit, cropBox: interactive && viewer.cropping && job.cloud != nil),
                    viewpoint: interactive ? viewer.viewpoint : .overview, viewpointToken: interactive ? viewer.viewpointToken : 0, interactive: interactive,
                    bottomInset: interactive && job.status == .finished && job.settings.mode == .track ? 190 : 0)
    }

    @ViewBuilder private var footage: some View {
        if let t = job.footage { FootageCanvas(track: t, frame: frame, points: viewer.showPoints) }
        else if let image = job.thumbnail { FilledImage(image: image) }
    }

    // MARK: Top

    @ViewBuilder private var topBar: some View {
        if let kind {
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 10) {
                    if available.count > 1 {
                        HStack(spacing: 2) {
                            ForEach(available) { k in
                                Button { viewer.show(k) } label: {
                                    Text(k.title).fontWeight(.medium).foregroundStyle(k == kind ? .black : .primary)
                                        .padding(.horizontal, 14).frame(height: 28)
                                        .background(k == kind ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.clear), in: .capsule).contentShape(.capsule)
                                }
                                .buttonStyle(.plain).accessibilityAddTraits(k == kind ? .isSelected : [])
                            }
                        }
                        .padding(4).glassEffect(.regular, in: .capsule)
                    }
                    if kind == .scene { sceneMenu } else if kind == .footage, job.footage != nil {
                        icon(viewer.showPoints ? "circle.grid.cross.fill" : "circle.grid.cross", viewer.showPoints ? "Hide tracked points" : "Show tracked points") { viewer.showPoints.toggle() }
                    }
                }
            }
        }
    }

    private var sceneMenu: some View {
        Menu {
            Section("View from") {
                Button("Overview") { viewer.look(from: .overview) }
                Button("Top") { viewer.look(from: .top) }
                Button("Side") { viewer.look(from: .side) }
                Button("Solved Camera") { viewer.look(from: .camera) }
            }
            Section("Show") {
                Toggle("Camera Path", isOn: Binding(get: { showsCameras }, set: { viewer.showCameras = $0 }))
                Toggle("Ground Grid", isOn: $viewer.showGrid)
            }
        } label: { Image(systemName: "eye").frame(width: 36, height: 36).contentShape(.circle) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .glassEffect(.regular.interactive(), in: .circle).help("Viewpoint and what to show").accessibilityLabel("View options")
    }

    private func icon(_ name: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).frame(width: 36, height: 36).contentShape(.circle) }
            .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle).help(help).accessibilityLabel(help)
    }

    // MARK: Bottom

    @ViewBuilder private var dock: some View {
        if kind == .cinema { CinemaDock(job: job, session: viewer.cinema) } else if job.status == .finished, let t = job.footage, t.frames.count > 1, job.settings.mode == .track || kind == .footage || showsCameras {
            VStack(alignment: .trailing, spacing: 12) {
                if job.settings.mode == .track { inset }
                Timeline(job: job, track: t, viewer: viewer)
            }
        } else if job.status == .running {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                HStack(spacing: 14) {
                    Text("\(Int(job.overallProgress * 100))%").font(.title3.weight(.semibold)).monospacedDigit()
                    ProgressView(value: job.overallProgress).progressViewStyle(.linear)
                    Text(job.eta.map { "About \(TrackJob.format($0)) left" } ?? "Estimating…").foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
                .padding(.horizontal, 20).padding(.vertical, 13).frame(maxWidth: 560).glassEffect(.regular, in: .capsule)
            }
        }
    }

    /// The other canvas in miniature; a click swaps the two.
    @ViewBuilder private var inset: some View {
        if let m = job.model, kind != nil, job.footage != nil {
            let other: CanvasKind = kind == .scene ? .footage : .scene
            Button { viewer.show(other) } label: {
                Group { if other == .scene { scene(m, interactive: false).allowsHitTesting(false) } else { footage } }
                    .frame(width: 214, height: 132).background(Color(red: 0.09, green: 0.1, blue: 0.12)).clipShape(.rect(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.18)))
                    .overlay(alignment: .bottomLeading) { Text(other.title).font(.caption.weight(.medium)).padding(8).shadow(radius: 3) }
                    .contentShape(.rect(cornerRadius: 16))
            }
            .buttonStyle(.plain).help("Switch to \(other.title)").accessibilityLabel("Switch to \(other.title)")
        }
    }
}
