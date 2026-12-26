import AppKit
import AVFoundation
import Foundation
import Observation
import simd

struct PipelineError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    static let unsolved = PipelineError("The camera couldn't be solved. It has to move through the scene: a locked-off shot or a pan on the spot has no depth to measure. If it does move, try using more frames or a higher quality.")
}

/// One job: video/photos in → COLMAP solve → camera track and/or dense point cloud out.
@MainActor
@Observable
final class TrackJob: Identifiable {
    let id: UUID
    var name: String
    let inputURL: URL
    let inputKind: InputKind
    private(set) var photos: [URL]?        // picked one by one, rather than a folder or video
    var settings: JobSettings
    var outputRoot: URL

    var status: JobStatus = .idle
    var stages: [StageProgress] = StageID.allCases.map { StageProgress(id: $0) }
    var log: [String] = []
    var videoInfo: VideoInfo?
    var imageCount = 0
    var thumbnail: NSImage?
    var stats: SolveStats?
    var model: SparseModel?
    var footage: FootageTrack?
    var cloud: DenseCloud?
    var cloudInfo: CloudInfo?
    /// Viewer edits, and the version of them the files on disk were written with.
    var cloudEdit = CloudEdit()
    var savedEdit = CloudEdit()
    var shot = CloudShot()                 // cinematic look and camera move
    /// The newest depth map while a point cloud is being built.
    var depthPreview: NSImage?
    var loadingResults = false
    var startedAt: Date?
    var finishedAt: Date?
    var blendURL: URL?
    var createdAt = Date()

    /// Called for every log line (used by the command line mode).
    @ObservationIgnored var onLog: ((String) -> Void)?
    /// Called whenever state worth saving changes (stage boundaries, finish).
    @ObservationIgnored var onPersist: (() -> Void)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var extractSize: (Int, Int)?

    var projectDir: URL { outputRoot.appendingPathComponent(folderName, isDirectory: true) }
    @ObservationIgnored private(set) lazy var folderName: String = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "\(name.replacingOccurrences(of: "/", with: "-"))_\(f.string(from: createdAt))"
    }()

    var imagesDir: URL { projectDir.appendingPathComponent("images", isDirectory: true) }
    var databaseURL: URL { projectDir.appendingPathComponent("database.db") }
    var sparseDir: URL { projectDir.appendingPathComponent("sparse", isDirectory: true) }
    var textModelDir: URL { projectDir.appendingPathComponent("sparse_txt", isDirectory: true) }
    var undistortedDir: URL { projectDir.appendingPathComponent("undistorted", isDirectory: true) }
    var masksDir: URL { projectDir.appendingPathComponent("masks", isDirectory: true) }
    var denseDir: URL { projectDir.appendingPathComponent("dense", isDirectory: true) }
    var cloudURL: URL { denseDir.appendingPathComponent("cloud.ply") }
    var editedCloudURL: URL { denseDir.appendingPathComponent("cloud_edited.ply") }
    var exportsDir: URL { projectDir.appendingPathComponent("exports", isDirectory: true) }

    init(input: URL, settings: JobSettings, outputRoot: URL) {
        id = UUID()
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: input.path, isDirectory: &isDir)
        inputURL = input
        inputKind = isDir.boolValue ? .imageFolder : .video
        name = input.deletingPathExtension().lastPathComponent
        self.settings = settings
        self.outputRoot = outputRoot
    }

    /// A job made from picked photos rather than a whole folder.
    convenience init(photos: [URL], settings: JobSettings, outputRoot: URL) {
        let folder = photos[0].deletingLastPathComponent()
        self.init(input: folder, settings: settings, outputRoot: outputRoot)
        self.photos = photos
        if photos.contains(where: { $0.deletingLastPathComponent() != folder }) { name = "Photos" }
    }

    /// The pictures to use, when the input isn't a video.
    var inputImages: [URL] { photos ?? Self.listImages(in: inputURL) }

    // MARK: Persistence

    init(snapshot s: JobSnapshot) {
        id = s.id
        name = s.name
        inputURL = URL(fileURLWithPath: s.inputPath)
        inputKind = s.inputKind
        settings = s.settings
        outputRoot = URL(fileURLWithPath: s.outputRoot)
        createdAt = s.createdAt
        status = s.status
        stages = s.stages
        log = s.log
        videoInfo = s.videoInfo
        imageCount = s.imageCount
        stats = s.stats
        startedAt = s.startedAt
        finishedAt = s.finishedAt
        blendURL = s.blendPath.map { URL(fileURLWithPath: $0) }
        frameMap = s.frameMap
        platePath = s.platePath
        if let w = s.extractWidth, let h = s.extractHeight { extractSize = (w, h) }
        folderName = s.folderName
        cloudInfo = s.cloudInfo
        cloudEdit = s.cloudEdit ?? CloudEdit()
        savedEdit = s.savedEdit ?? CloudEdit()
        shot = s.shot ?? CloudShot()
        photos = s.photoPaths.map { $0.map { URL(fileURLWithPath: $0) } }
        // Saves from older versions may lack newer stages; add them in pipeline order.
        let optional: Set<StageID> = [.masks, .dense, .files, .mesh]
        stages = StageID.allCases.map { id in
            s.stages.first { $0.id == id } ?? StageProgress(id: id, state: optional.contains(id) ? .skipped : .pending)
        }

        // A solve that was running when the app quit resumes from its last finished stage.
        if status == .running {
            status = .idle
            for i in stages.indices where stages[i].state == .running {
                stages[i] = StageProgress(id: stages[i].id)
            }
            log.append("── Resuming after relaunch ──")
        }
    }

    var snapshot: JobSnapshot {
        JobSnapshot(id: id, name: name, inputPath: inputURL.path, inputKind: inputKind, settings: settings,
                    outputRoot: outputRoot.path, folderName: folderName, createdAt: createdAt,
                    status: status, stages: stages, log: Array(log.suffix(400)), videoInfo: videoInfo,
                    imageCount: imageCount, stats: stats, startedAt: startedAt, finishedAt: finishedAt,
                    blendPath: blendURL?.path, frameMap: frameMap,
                    extractWidth: extractSize?.0, extractHeight: extractSize?.1, platePath: platePath,
                    cloudInfo: cloudInfo, cloudEdit: cloudEdit, savedEdit: savedEdit, shot: shot, photoPaths: photos?.map(\.path))
    }

    /// Loads the solve (and the point cloud) for viewing. Runs when a finished job is first shown.
    func loadResults() async {
        guard status == .finished, model == nil || (cloudInfo != nil && cloud == nil), !loadingResults else { return }
        loadingResults = true
        defer { loadingResults = false }
        let dir = try? bestModel(), ply = cloudURL, spacing = Float(cloudInfo?.solveSpacing ?? 0), wantsCloud = cloudInfo != nil
        let (scene, dense) = await Task.detached { () -> (ColmapScene?, DenseCloud?) in
            (dir.flatMap(ColmapScene.load), wantsCloud ? DenseCloud(ply: ply, spacing: spacing) : nil)
        }.value
        if let scene { await show(scene) }
        cloud = dense
    }

    private func show(_ scene: ColmapScene) async {
        let map = frameMap, dir = imagesDir
        let (sparse, track) = await Task.detached { (scene.sparse, FootageTrack(scene: scene, frames: map, imagesDir: dir)) }.value
        model = sparse
        footage = track
    }

    /// Restores the thumbnail of a track loaded from disk.
    func loadThumbnail() async {
        guard thumbnail == nil else { return }
        if inputKind == .video, FileManager.default.fileExists(atPath: inputURL.path) {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: inputURL))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1920, height: 1920)
            if let cg = try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image {
                thumbnail = NSImage(cgImage: cg, size: .zero)
                return
            }
        }
        let first = Self.listImages(in: imagesDir).first ?? inputImages.first
        if let first { thumbnail = NSImage(contentsOf: first) }
    }

    // MARK: Derived state

    var overallProgress: Double {
        let active = stages.filter { $0.state != .skipped }
        let total = active.reduce(0) { $0 + $1.id.weight }
        guard total > 0 else { return 0 }
        let done = active.reduce(0.0) { acc, s in
            switch s.state {
            case .done: acc + s.id.weight
            case .running: acc + s.id.weight * max(0, s.fraction)
            default: acc
            }
        }
        return min(1, done / total)
    }

    var currentStage: StageProgress? { stages.first { $0.state == .running } }

    /// Time spent in all finished stages, including any redone later.
    var workTime: TimeInterval {
        stages.reduce(0) { sum, s in
            guard s.state == .done, let a = s.startedAt, let b = s.finishedAt else { return sum }
            return sum + b.timeIntervalSince(a)
        }
    }

    var elapsed: TimeInterval {
        guard let startedAt else { return 0 }
        return (finishedAt ?? Date()).timeIntervalSince(startedAt)
    }

    var eta: TimeInterval? {
        let p = overallProgress
        guard status == .running, p > 0.03 else { return nil }
        return elapsed / p * (1 - p)
    }

    // MARK: Control

    func start() {
        guard status != .running else { return }
        status = .running   // set now so a second pump() can't start this job twice
        task = Task { await run() }
    }

    func cancel() {
        task?.cancel()
    }

    func loadInputPreview() async {
        if inputKind == .video {
            if let ffprobe = ToolLocator.ffprobe() {
                videoInfo = try? await Self.probe(inputURL, ffprobe: ffprobe)
            }
            let asset = AVURLAsset(url: inputURL)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1920, height: 1920)
            if let cg = try? await gen.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image {
                thumbnail = NSImage(cgImage: cg, size: .zero)
            }
        } else {
            let imgs = inputImages
            imageCount = imgs.count
            let (sizes, picture) = await Task.detached { (imgs.map(PhotoReader.info), imgs.first.flatMap { PhotoReader.upright($0, edge: 1920) }) }.value
            if let picture { thumbnail = NSImage(cgImage: picture, size: .zero) }
            if let s = sizes.first {
                videoInfo = VideoInfo(width: s.width, height: s.height, fps: 24,
                                      frameCount: imgs.count, duration: Double(imgs.count) / 24)
            }
            // Photos are taken in any order and at any zoom; a long numbered sequence is more likely a film clip.
            settings.matcher = imgs.count <= 120 ? .exhaustive : .sequential
            settings.singleCamera = Set(sizes).count <= 1
        }
    }

    /// Estimated number of frames that will be sent to COLMAP.
    var estimatedFrames: Int {
        guard let v = videoInfo else { return imageCount }
        var n: Int
        if inputKind == .imageFolder {
            n = imageCount
        } else if settings.sampling == .everyNth {
            n = Int((Double(v.frameCount) / Double(max(1, settings.frameStep))).rounded(.up))
        } else {
            n = Int(v.duration * settings.targetFPS)
        }
        if settings.maxFrames > 0 { n = min(n, settings.maxFrames) }
        return n
    }

    // MARK: Pipeline

    private func isDone(_ id: StageID) -> Bool { stages.first { $0.id == id }?.state == .done }

    /// Runs the pipeline. Stages already marked done (from an earlier, interrupted run) are skipped.
    private func run() async {
        let resuming = stages.contains { $0.state == .done }
        status = .running
        startedAt = Date()
        finishedAt = nil
        if resuming {
            for i in stages.indices where stages[i].state != .done {
                stages[i] = StageProgress(id: stages[i].id)
            }
        } else {
            stats = nil
            model = nil
            blendURL = nil
            footage = nil
            cloud = nil
            cloudInfo = nil
            stages = StageID.allCases.map { StageProgress(id: $0) }
        }
        if !settings.undistort || settings.mode == .cloud { setState(.undistort, .skipped) }
        if !settings.buildsCloud { setState(.dense, .skipped); setState(.files, .skipped) }
        if settings.mode != .cloud || !settings.cloud.mesh { setState(.mesh, .skipped) }
        if !settings.maskPeople { setState(.masks, .skipped) }
        if !settings.buildBlend || ToolLocator.blender() == nil { setState(.blender, .skipped) }
        onPersist?()

        do {
            guard let colmap = ToolLocator.colmap() else { throw PipelineError("COLMAP is not installed.") }
            try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
            try acquireLock()
            defer { releaseLock() }
            emit(resuming ? "Resuming in \(projectDir.path)" : "Project folder: \(projectDir.path)")
            repairMissingOutputs()
            try prepareFolders(resetDatabase: !isDone(.features))

            if !isDone(.extract) { try await stage(.extract) { try await self.extractFrames() } }
            if settings.maskPeople && !isDone(.masks) { try await stage(.masks) { try await self.makeMasks() } }
            if !isDone(.features) { try await stage(.features) { try await self.featureExtraction(colmap) } }
            if !isDone(.matching) { try await stage(.matching) { try await self.matching(colmap) } }
            let best = isDone(.mapping)
                ? try bestModel()
                : try await stage(.mapping) { try await self.mapping(colmap) }
            if stages.first(where: { $0.id == .undistort })?.state == .pending {
                try await stage(.undistort) { try await self.undistort(colmap, model: best) }
            }
            if !isDone(.export) { try await stage(.export) { try await self.export(colmap, model: best) } }
            if settings.buildsCloud {
                if !isDone(.dense) { try await stage(.dense) { try await self.buildCloud(model: best) } }
                if !isDone(.files) { try await stage(.files) { try await self.writeCloudFiles(model: best) } }
            }
            if stages.first(where: { $0.id == .mesh })?.state == .pending {
                do {
                    try await stage(.mesh) { try await self.buildMesh(colmap) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch where !Task.isCancelled {
                    // The cloud is still good; carry on without the mesh.
                    emit("No surface mesh: \(error.localizedDescription)")
                    try? FileManager.default.removeItem(at: exportsDir.appendingPathComponent("\(name)_mesh.ply"))
                    markRunning(as: .failed("Couldn't build a mesh from this cloud"))
                }
            }
            if stages.first(where: { $0.id == .blender })?.state == .pending {
                try await stage(.blender) { try await self.buildBlend() }
            }
            if model == nil || footage == nil, let scene = await Task.detached(operation: { ColmapScene.load(from: best) }).value { await show(scene) }
            depthPreview = nil
            status = .finished
            emit("✓ Solve finished in \(Self.format(elapsed)).")
        } catch is CancellationError {
            status = .cancelled
            markRunning(as: .failed("Cancelled"))
            emit("Cancelled.")
        } catch {
            let msg = error.localizedDescription
            status = .failed(msg)
            markRunning(as: .failed(msg))
            emit("✗ \(msg)")
        }
        finishedAt = Date()
        onPersist?()
    }

    // MARK: Solve quality

    struct FrameQuality: Identifiable {
        let frame: Int          // plate frame number
        let error: Double?      // mean reprojection error in px; nil = frame did not solve
        let points: Int
        var id: Int { frame }
    }

    /// One entry per frame sent to COLMAP, in plate order, for the quality chart.
    var frameQuality: [FrameQuality] {
        guard let model else { return [] }
        let solved = Dictionary(model.cameras.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        return frameMap.sorted { $0.value < $1.value }.map { name, frame in
            let cam = solved[name]
            return FrameQuality(frame: frame, error: cam.flatMap { $0.meanError.map(Double.init) },
                                points: cam?.observations ?? 0)
        }
    }

    // MARK: Robustness

    @ObservationIgnored private var lockFD: Int32 = -1

    /// Only one GlassTrack process may work on a project folder at a time; a second instance
    /// resuming the same track would otherwise delete and rewrite files under the first one.
    private func acquireLock() throws {
        let path = projectDir.appendingPathComponent(".glasstrack.lock").path
        let fd = open(path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            throw PipelineError("This track is already being solved by another GlassTrack window or app instance.")
        }
        lockFD = fd
    }

    private func releaseLock() {
        if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD); lockFD = -1 }
    }

    /// Stages marked done whose files have gone missing are run again (with everything after them).
    private func repairMissingOutputs() {
        let fm = FileManager.default
        func redo(from id: StageID, because reason: String) {
            guard let start = StageID.allCases.firstIndex(of: id) else { return }
            emit("\(reason) — redoing from \(id.title).")
            for i in stages.indices where StageID.allCases.firstIndex(of: stages[i].id)! >= start
                && stages[i].state != .skipped {
                stages[i] = StageProgress(id: stages[i].id)
            }
        }
        let frames = ((try? fm.contentsOfDirectory(atPath: imagesDir.path)) ?? []).filter { !$0.hasPrefix(".") }
        if isDone(.extract) && frames.isEmpty {
            redo(from: .extract, because: "Extracted frames are missing")
        } else if settings.maskPeople && isDone(.masks) && !fm.fileExists(atPath: masksDir.path) {
            redo(from: .masks, because: "Masks are missing")
        } else if isDone(.features) && !fm.fileExists(atPath: databaseURL.path) {
            redo(from: .features, because: "The feature database is missing")
        } else if isDone(.mapping) && (try? bestModel()) == nil {
            redo(from: .mapping, because: "The solved model is missing")
        } else if isDone(.export) && !fm.fileExists(atPath: textModelDir.appendingPathComponent("images.txt").path) {
            redo(from: .export, because: "The exported model is missing")
        } else if isDone(.dense) && !fm.fileExists(atPath: cloudURL.path) {
            redo(from: .dense, because: "The point cloud is missing")
        }
    }

    /// Queues the cloud stages again: all of them after a settings change, or only the
    /// files, mesh and Blender scene after an edit in the viewer.
    func redoCloud(rebuild: Bool) {
        let redo: [StageID] = rebuild ? [.dense, .files, .mesh, .blender] : [.files, .mesh, .blender]
        for i in stages.indices where redo.contains(stages[i].id) { stages[i] = StageProgress(id: stages[i].id) }
        if rebuild { cloud = nil; cloudInfo = nil; cloudEdit = CloudEdit(); savedEdit = CloudEdit(); if shot.frame == nil { shot.forgetCameras() } }
        blendURL = nil
        status = .idle
    }

    /// Clears progress so the next start solves from scratch.
    func resetProgress() {
        status = .idle
        stages = StageID.allCases.map { StageProgress(id: $0) }
        stats = nil
        model = nil
        footage = nil
        cloud = nil
        cloudInfo = nil
        cloudEdit = CloudEdit()
        savedEdit = CloudEdit()
        shot.forgetCameras()
        blendURL = nil
    }

    @discardableResult
    private func stage<T>(_ id: StageID, _ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        update(id) { $0.state = .running; $0.fraction = 0; $0.startedAt = Date(); $0.detail = "" }
        emit("── \(id.title) ──")
        let result = try await body()
        update(id) { $0.state = .done; $0.fraction = 1; $0.finishedAt = Date() }
        onPersist?()
        return result
    }

    private func prepareFolders(resetDatabase: Bool) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: sparseDir, withIntermediateDirectories: true)
        if resetDatabase { try? fm.removeItem(at: databaseURL) }
    }

    // 1. Frames

    private func extractFrames() async throws {
        if inputKind == .imageFolder {
            let imgs = inputImages
            guard !imgs.isEmpty else { throw PipelineError("No images found in the folder.") }
            if let gone = imgs.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
                throw PipelineError("\(gone.lastPathComponent) is no longer where it was (\(gone.deletingLastPathComponent().path)).")
            }
            let limit = settings.maxFrames > 0 ? min(settings.maxFrames, imgs.count) : imgs.count
            var frames: [String: Int] = [:], converted = 0
            for (i, src) in imgs.prefix(limit).enumerated() {
                try Task.checkCancellation()
                let convert = await Task.detached { PhotoReader.needsConversion(src) }.value
                let name = String(format: "frame_%06d.%@", i + 1, convert ? "jpg" : src.pathExtension.lowercased())
                let dst = imagesDir.appendingPathComponent(name)
                try? FileManager.default.removeItem(at: dst)
                if convert { try await Task.detached { try PhotoReader.convert(src, to: dst) }.value; converted += 1 }
                else { try FileManager.default.createSymbolicLink(at: dst, withDestinationURL: src) }
                frames[name] = i + 1
                if i % 20 == 0 { update(.extract) { $0.fraction = Double(i) / Double(limit); $0.detail = "\(i)/\(limit) images" } }
            }
            imageCount = limit
            frameMap = frames
            if let v = videoInfo { extractSize = (v.width, v.height) }
            if converted > 0 { emit("Converted \(converted) of \(limit) photos to upright JPEGs.") }
            update(.extract) { $0.detail = converted > 0 ? "\(limit) photos, \(converted) converted" : "\(limit) images linked" }
            return
        }

        do {
            try await extractWithAVFoundation()
            return
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            emit("AVFoundation couldn't read this file (\(error.localizedDescription)); using FFmpeg.")
            platePath = nil
        }

        guard let ffmpeg = ToolLocator.ffmpeg(), let ffprobe = ToolLocator.ffprobe() else {
            throw PipelineError("FFmpeg is not installed.")
        }
        let info: VideoInfo
        if let v = videoInfo { info = v } else {
            info = try await Self.probe(inputURL, ffprobe: ffprobe)
            videoInfo = info
        }

        var filters: [String] = []
        switch settings.sampling {
        case .everyNth:
            let n = max(1, settings.frameStep)
            if n > 1 { filters.append("select=not(mod(n\\,\(n)))") }
        case .targetFPS:
            filters.append("fps=\(settings.targetFPS)")
        }
        var outW = info.width, outH = info.height
        let edge = settings.quality.frameMaxEdge
        if edge > 0, max(info.width, info.height) > edge {
            let s = Double(edge) / Double(max(info.width, info.height))
            outW = Int((Double(info.width) * s / 2).rounded()) * 2
            outH = Int((Double(info.height) * s / 2).rounded()) * 2
            filters.append("scale=\(outW):\(outH):flags=lanczos")
        }
        extractSize = (outW, outH)

        let expected = max(1, estimatedFrames)
        var args = ["-hide_banner", "-nostdin", "-y", "-i", inputURL.path, "-map", "0:v:0"]
        if !filters.isEmpty { args += ["-vf", filters.joined(separator: ",")] }
        args += ["-fps_mode", "passthrough", "-q:v", "\(settings.jpegQuality)", "-start_number", "1"]
        if settings.maxFrames > 0 { args += ["-frames:v", "\(settings.maxFrames)"] }
        args += ["-progress", "pipe:1", "-nostats", "-loglevel", "error",
                 imagesDir.appendingPathComponent("frame_%06d.jpg").path]

        try await exec(ffmpeg, args, stage: .extract) { line, job in
            if line.hasPrefix("frame="), let n = Int(line.dropFirst(6)) {
                job.update(.extract) {
                    $0.fraction = min(1, Double(n) / Double(expected))
                    $0.detail = "\(n) / ~\(expected) frames"
                }
                return true
            }
            return line.contains("=") && !line.contains(" ")  // hide other progress keys
        }

        let files = (try? FileManager.default.contentsOfDirectory(atPath: imagesDir.path))?
            .filter { $0.hasSuffix(".jpg") }.sorted() ?? []
        guard !files.isEmpty else { throw PipelineError("FFmpeg produced no frames.") }
        imageCount = files.count

        var frames: [String: Int] = [:]
        for (i, f) in files.enumerated() {
            switch settings.sampling {
            case .everyNth: frames[f] = i * max(1, settings.frameStep) + 1
            case .targetFPS: frames[f] = Int((Double(i) * info.fps / settings.targetFPS).rounded()) + 1
            }
        }
        frameMap = frames
        update(.extract) { $0.detail = "\(files.count) frames @ \(outW)×\(outH)" }
    }

    /// Normalised plate written for VFR / HDR / rotated sources (nil = use the original video).
    var platePath: String?

    private func extractWithAVFoundation() async throws {
        let jpegQ: Double = settings.jpegQuality <= 2 ? 0.95 : settings.jpegQuality <= 4 ? 0.9 : 0.8
        let plan = VideoFrameExtractor.Plan(sampling: settings.sampling, frameStep: settings.frameStep,
                                            targetFPS: settings.targetFPS, maxFrames: settings.maxFrames,
                                            maxEdge: settings.quality.frameMaxEdge, jpegQuality: jpegQ)
        let r = try await VideoFrameExtractor.extract(
            from: inputURL, imagesDir: imagesDir,
            plateURL: projectDir.appendingPathComponent("plate.mp4"), plan: plan
        ) { [weak self] fraction, detail in
            self?.update(.extract) { $0.fraction = fraction; $0.detail = detail }
        }
        for note in r.notes { emit(note) }
        frameMap = r.frames
        imageCount = r.frames.count
        extractSize = (r.extractWidth, r.extractHeight)
        platePath = r.plateURL?.path
        videoInfo = VideoInfo(width: r.sourceWidth, height: r.sourceHeight, fps: r.fps,
                              frameCount: r.frameCount, duration: r.duration)
        var detail = "\(r.frames.count) frames @ \(r.extractWidth)×\(r.extractHeight)"
        if !r.notes.isEmpty { detail += " · " + r.notes.map { $0.components(separatedBy: " →").first ?? $0 }.joined(separator: ", ") }
        update(.extract) { $0.detail = detail }
    }

    @ObservationIgnored private(set) var frameMap: [String: Int] = [:]

    // 1b. Masks

    private func makeMasks() async throws {
        let r = try await PersonMasker.makeMasks(imagesDir: imagesDir, masksDir: masksDir) { [weak self] fraction, detail in
            self?.update(.masks) { $0.fraction = fraction; $0.detail = detail }
        }
        emit("Masked people in \(r.framesWithPeople) of \(r.written) frames.")
        update(.masks) {
            $0.detail = r.framesWithPeople == 0 ? "No people found" : "People masked in \(r.framesWithPeople) of \(r.written) frames"
        }
        // Features must be recomputed with the new masks.
        update(.features) { $0 = StageProgress(id: .features) }
    }

    // 2. Features

    private func featureExtraction(_ colmap: String) async throws {
        let q = settings.quality
        let total = imageCount
        var args = ["feature_extractor",
                    "--database_path", databaseURL.path,
                    "--image_path", imagesDir.path,
                    "--ImageReader.camera_model", settings.cameraModel.rawValue,
                    "--ImageReader.single_camera", settings.singleCamera ? "1" : "0",
                    "--FeatureExtraction.use_gpu", settings.useGPU ? "1" : "0",
                    "--FeatureExtraction.max_image_size", "\(q.maxImageSize)",
                    "--SiftExtraction.max_num_features", "\(q.maxFeatures)"]
        if q == .high || q == .ultra {
            args += ["--SiftExtraction.estimate_affine_shape", "0", "--SiftExtraction.domain_size_pooling", "1"]
        }
        if settings.maskPeople && FileManager.default.fileExists(atPath: masksDir.path) {
            args += ["--ImageReader.mask_path", masksDir.path]
        }
        try await exec(colmap, args + Self.logArgs, stage: .features) { line, job in
            if let (i, n) = Self.bracketProgress(line) {
                job.update(.features) {
                    $0.fraction = Double(i) / Double(max(n, 1))
                    $0.detail = "Image \(i) of \(n)"
                }
                return line.contains("Processed file")
            }
            _ = total
            return false
        }
    }

    // 3. Matching

    private func matching(_ colmap: String) async throws {
        let sequential = settings.matcher == .sequential
        var args: [String]
        if sequential {
            args = ["sequential_matcher",
                    "--database_path", databaseURL.path,
                    "--SequentialMatching.overlap", "\(settings.quality.sequentialOverlap)",
                    "--SequentialMatching.quadratic_overlap", "1",
                    "--SequentialMatching.loop_detection", settings.loopDetection ? "1" : "0",
                    "--FeatureMatching.use_gpu", settings.useGPU ? "1" : "0"]
        } else {
            args = ["exhaustive_matcher",
                    "--database_path", databaseURL.path,
                    "--FeatureMatching.use_gpu", settings.useGPU ? "1" : "0"]
        }
        do {
            try await match(colmap, args, sequential: sequential)
        } catch let error as ProcessError where !Task.isCancelled {
            // COLMAP's default CPU matcher searches with faiss, and some faiss versions crash it
            // (Homebrew's 1.16.1 does). The brute-force matcher is slower but doesn't use faiss.
            emit("Matching failed (\(error.tool) exited with code \(error.code)). Trying again with the slower built-in matcher.")
            update(.matching) { $0.fraction = 0; $0.detail = "Trying the slower matcher…" }
            try await match(colmap, args + ["--SiftMatching.cpu_brute_force_matcher", "1"], sequential: sequential)
        }
    }

    private func match(_ colmap: String, _ args: [String], sequential: Bool) async throws {
        try await exec(colmap, args + Self.logArgs, stage: .matching) { line, job in
            if sequential, let (i, n) = Self.bracketProgress(line) {
                job.update(.matching) { $0.fraction = Double(i) / Double(max(n, 1)); $0.detail = "Image \(i) of \(n)" }
            } else if let r = line.range(of: #"block \[(\d+)/(\d+), (\d+)/(\d+)\]"#, options: .regularExpression) {
                let nums = line[r].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
                if nums.count == 4 {
                    let done = Double((nums[0] - 1) * nums[3] + nums[2])
                    let all = Double(nums[1] * nums[3])
                    job.update(.matching) { $0.fraction = done / max(all, 1); $0.detail = "Block \(Int(done)) of \(Int(all))" }
                }
            }
            return false
        }
    }

    // 4. Mapping

    private func mapping(_ colmap: String) async throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: imagesDir.path) else {
            throw PipelineError("The extracted frames folder disappeared (\(imagesDir.path)). Press Try Again to re-extract.")
        }
        try? fm.removeItem(at: sparseDir)
        try fm.createDirectory(at: sparseDir, withIntermediateDirectories: true)
        let total = imageCount

        if settings.mapper == .global {
            let args = ["global_mapper",
                        "--database_path", databaseURL.path,
                        "--image_path", imagesDir.path,
                        "--output_path", sparseDir.path,
                        "--GlobalMapper.gp_use_gpu", "0",
                        "--GlobalMapper.ba_ceres_use_gpu", "0"]
            update(.mapping) { $0.fraction = -1; $0.detail = "Global solve…" }
            try await exec(colmap, args + Self.logArgs, stage: .mapping) { line, job in
                for (key, label) in [("rotation", "Rotation averaging"), ("track", "Building tracks"),
                                     ("position", "Global positioning"), ("bundle", "Bundle adjustment"),
                                     ("triangulat", "Retriangulation")]
                where line.lowercased().contains(key) {
                    job.update(.mapping) { $0.detail = label }
                    break
                }
                return false
            }
        } else {
            var args = ["mapper",
                        "--database_path", databaseURL.path,
                        "--image_path", imagesDir.path,
                        "--output_path", sparseDir.path,
                        "--Mapper.ba_refine_principal_point", "0",
                        "--Mapper.ba_refine_focal_length", "1",
                        "--Mapper.ba_refine_extra_params", settings.cameraModel == .pinhole || settings.cameraModel == .simplePinhole ? "0" : "1"]
            // COLMAP can write the model while it grows, which the 3D view shows live.
            let live = projectDir.appendingPathComponent("sparse_live", isDirectory: true)
            try? fm.removeItem(at: live)
            defer { try? fm.removeItem(at: live) }
            var watcher: Task<Void, Never>?
            defer { watcher?.cancel() }
            if let option = await Self.snapshotOption(colmap) {
                try fm.createDirectory(at: live, withIntermediateDirectories: true)
                args += ["--Mapper.snapshot_path", live.path, option, "\(max(4, total / 15))"]
                watcher = Task { [weak self] in await self?.watchSnapshots(in: live) }
            }
            do {
              try await exec(colmap, args + Self.logArgs, stage: .mapping) { line, job in
                // COLMAP 3: "Registering image #42 (17)"; COLMAP 4: "Registering image #229 (num_reg_frames=90)"
                if line.contains("Registering image #"),
                   let open = line.lastIndex(of: "("), let close = line.lastIndex(of: ")"), open < close,
                   let n = Int(line[line.index(after: open)..<close].split(separator: "=").last ?? "") {
                    job.update(.mapping) {
                        $0.fraction = Double(n) / Double(max(total, 1))
                        $0.detail = "Registered \(n) of \(total) frames"
                    }
                } else if line.contains("Initializing with image pair") || line.contains("initial image pair") {
                    job.update(.mapping) { $0.detail = "Finding initial pair…" }
                } else if line.lowercased().contains("global bundle adjustment") || line.contains("Bundle adjustment report") {
                    job.update(.mapping) { if !$0.detail.contains("bundle") { $0.detail += $0.detail.isEmpty ? "Bundle adjustment" : " · bundle adjust" } }
                }
                return false
              }
            } catch is CancellationError {
                throw CancellationError()
            } catch where !Task.isCancelled {
                // COLMAP exits with an error when it finds no starting pair, typically because the
                // camera mostly moves forward. The relaxed attempt below handles those shots.
                emit("The first attempt found no solution: \(error.localizedDescription)")
            }
        }

        var best = try? bestModel()
        let firstCount = best.map(registeredImageCount(inBinaryModel:)) ?? 0
        if settings.mapper == .incremental && Double(firstCount) < Double(total) * 0.9 {
            // Partial solve: try once more with more forgiving settings and keep the better result.
            emit("Only \(firstCount) of \(total) frames solved — retrying with relaxed settings.")
            update(.mapping) { $0.fraction = 0; $0.detail = "Retrying with relaxed settings…" }
            let retryDir = projectDir.appendingPathComponent("sparse_retry", isDirectory: true)
            try? fm.removeItem(at: retryDir)
            try fm.createDirectory(at: retryDir, withIntermediateDirectories: true)
            let args = ["mapper",
                        "--database_path", databaseURL.path,
                        "--image_path", imagesDir.path,
                        "--output_path", retryDir.path,
                        "--Mapper.ba_refine_principal_point", "0",
                        "--Mapper.init_min_tri_angle", "2",
                        "--Mapper.init_max_forward_motion", "1",
                        "--Mapper.init_min_num_inliers", "50",
                        "--Mapper.min_num_matches", "10",
                        "--Mapper.abs_pose_min_num_inliers", "15",
                        "--Mapper.filter_max_reproj_error", "6"]
            do {
                try await exec(colmap, args + Self.logArgs, stage: .mapping) { line, job in
                    if line.contains("Registering image #"),
                       let open = line.lastIndex(of: "("), let close = line.lastIndex(of: ")"), open < close,
                       let n = Int(line[line.index(after: open)..<close].split(separator: "=").last ?? "") {
                        job.update(.mapping) {
                            $0.fraction = Double(n) / Double(max(total, 1))
                            $0.detail = "Retry: registered \(n) of \(total) frames"
                        }
                    }
                    return false
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch where !Task.isCancelled {
                // A failed retry must not lose what the first attempt solved.
                emit("The relaxed attempt found no solution: \(error.localizedDescription)")
            }
            let retryModels = ((try? fm.contentsOfDirectory(at: retryDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { fm.fileExists(atPath: $0.appendingPathComponent("images.bin").path) }
            if let retryBest = retryModels.max(by: { registeredImageCount(inBinaryModel: $0) < registeredImageCount(inBinaryModel: $1) }),
               registeredImageCount(inBinaryModel: retryBest) > firstCount {
                emit("Relaxed solve registered \(registeredImageCount(inBinaryModel: retryBest)) frames; using it.")
                try? fm.removeItem(at: sparseDir)
                try fm.moveItem(at: retryDir, to: sparseDir)
                best = try? bestModel()
            } else {
                emit("Relaxed solve wasn't better; keeping the first result.")
                try? fm.removeItem(at: retryDir)
            }
        }
        guard let best else {
            throw PipelineError.unsolved
        }
        let models = ((try? fm.contentsOfDirectory(at: sparseDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("images.bin").path) }
        let reg = registeredImageCount(inBinaryModel: best)
        if models.count > 1 {
            emit("COLMAP produced \(models.count) partial models; using the largest (\(reg) frames).")
        }
        update(.mapping) { $0.detail = "Solved \(reg) of \(total) frames" }
        return best
    }

    /// The mapper's snapshot option, whose name depends on the COLMAP version; nil if it has none.
    private static func snapshotOption(_ colmap: String) async -> String? {
        let out = OutputBox()
        _ = try? await ProcessRunner.run(colmap, ["mapper", "-h"]) { out.append($0) }
        return ["--Mapper.snapshot_frames_freq", "--Mapper.snapshot_images_freq"].first { out.text.contains($0) }
    }

    /// Shows each new snapshot until cancelled.
    private func watchSnapshots(in dir: URL) async {
        var shown: String?
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
            // The newest one may still be written; loading fails then and it is tried again.
            guard let name = names.last, name != shown,
                  let scene = await Task.detached(operation: { ColmapScene.load(from: dir.appendingPathComponent(name)) }).value,
                  !Task.isCancelled, status == .running else { continue }
            shown = name
            await show(scene)
        }
    }

    /// The sub-model with the most registered frames.
    private func bestModel() throws -> URL {
        let fm = FileManager.default
        let models = ((try? fm.contentsOfDirectory(at: sparseDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("images.bin").path) }
        guard let best = models.max(by: { registeredImageCount(inBinaryModel: $0) < registeredImageCount(inBinaryModel: $1) })
        else {
            throw PipelineError.unsolved
        }
        return best
    }

    // 5. Undistort

    private func undistort(_ colmap: String, model: URL) async throws {
        try? FileManager.default.removeItem(at: undistortedDir)
        let total = imageCount
        let args = ["image_undistorter",
                    "--image_path", imagesDir.path,
                    "--input_path", model.path,
                    "--output_path", undistortedDir.path,
                    "--output_type", "COLMAP"]
        var count = 0
        try await exec(colmap, args + Self.logArgs, stage: .undistort) { line, job in
            if line.contains("Undistorting image") {
                count += 1
                let c = count
                job.update(.undistort) { $0.fraction = Double(c) / Double(max(total, 1)); $0.detail = "\(c) frames" }
            } else if let (i, n) = Self.bracketProgress(line) {
                job.update(.undistort) { $0.fraction = Double(i) / Double(max(n, 1)); $0.detail = "Frame \(i) of \(n)" }
            }
            return false
        }
    }

    // 6. Export

    private func export(_ colmap: String, model: URL) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: textModelDir)
        try fm.createDirectory(at: textModelDir, withIntermediateDirectories: true)
        try await exec(colmap, ["model_converter", "--input_path", model.path,
                                "--output_path", textModelDir.path, "--output_type", "TXT"] + Self.logArgs,
                       stage: .export) { _, _ in false }
        update(.export) { $0.fraction = 0.4; $0.detail = "Analyzing solve…" }

        var s = SolveStats(totalImages: imageCount)
        try await exec(colmap, ["model_analyzer", "--path", model.path] + Self.logArgs, stage: .export) { line, _ in
            func value(_ key: String) -> Double? {
                guard let r = line.range(of: key + ":") else { return nil }
                let rest = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                return Double(rest.prefix { $0.isNumber || $0 == "." })
            }
            if let v = value("Registered images") { s.registeredImages = Int(v) }
            if let v = value("Points") { s.points = Int(v) }
            if let v = value("Mean track length") { s.meanTrackLength = v }
            if let v = value("Mean reprojection error") { s.meanReprojectionError = v }
            return false
        }
        stats = s

        var modelForBlender = "sparse_txt"
        if settings.undistort {
            let undistTxt = projectDir.appendingPathComponent("undistorted_txt")
            try? fm.removeItem(at: undistTxt)
            try fm.createDirectory(at: undistTxt, withIntermediateDirectories: true)
            try await exec(colmap, ["model_converter", "--input_path", undistortedDir.appendingPathComponent("sparse").path,
                                    "--output_path", undistTxt.path, "--output_type", "TXT"] + Self.logArgs,
                           stage: .export) { _, _ in false }
            modelForBlender = "undistorted_txt"
        }

        update(.export) { $0.fraction = 0.7; $0.detail = "Writing Blender script…" }
        try writeBlenderFiles(modelDir: modelForBlender)
        if let scene = await Task.detached(operation: { ColmapScene.load(from: model) }).value { await show(scene) }
        update(.export) { $0.detail = "\(s.registeredImages) cameras · \(s.points.formatted()) points" }
    }

    private func writeBlenderFiles(modelDir: String) throws {
        let v = videoInfo
        var meta: [String: Any] = [
            "name": name,
            "model": modelDir,
            "frames": frameMap,
            "fps": v?.fps ?? 24,
            "frameCount": inputKind == .video ? (v?.frameCount ?? 0) : imageCount,
            "sourceWidth": v?.width ?? 0,
            "sourceHeight": v?.height ?? 0,
            "extractWidth": extractSize?.0 ?? v?.width ?? 0,
            "extractHeight": extractSize?.1 ?? v?.height ?? 0,
            "undistorted": settings.undistort,
            "targetSceneSize": 8.0,
            "detectGround": settings.detectGround,
            "cameraHeight": settings.detectGround ? settings.cameraHeight : 0,
            "maxPoints": 300_000,
        ]
        if settings.buildsCloud, let info = cloudInfo {
            let edited = !cloudEdit.isIdentity && FileManager.default.fileExists(atPath: editedCloudURL.path)
            meta["mode"] = settings.mode.rawValue
            meta["cloud"] = "dense/" + (edited ? editedCloudURL : cloudURL).lastPathComponent
            meta["cloudSpacing"] = info.solveSpacing
            meta["transform"] = info.transform
            meta["levelled"] = info.levelled
            if settings.mode == .cloud && settings.cloud.mesh { meta["mesh"] = "exports/\(name)_mesh.ply" }
        }
        if settings.undistort && (inputKind == .imageFolder || settings.frameStep == 1 && settings.sampling == .everyNth) {
            // Every frame was undistorted, so the undistorted sequence is a full plate.
            meta["plate"] = "undistorted/images/" + (frameMap.keys.sorted().first ?? "frame_000001.jpg")
        } else if inputKind == .video {
            meta["plate"] = platePath ?? inputURL.path
            meta["undistorted"] = false
            if settings.undistort { meta["model"] = "sparse_txt" }  // keep plate & lens consistent
        } else {
            meta["plate"] = "images/" + (frameMap.keys.sorted().first ?? "frame_000001.jpg")
        }
        let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: projectDir.appendingPathComponent("track_meta.json"))
        try BlenderScript.source.write(to: projectDir.appendingPathComponent(BlenderScript.fileName),
                                       atomically: true, encoding: .utf8)
    }

    // 7. Dense point cloud

    private func buildCloud(model: URL) async throws {
        update(.dense) { $0.detail = "Loading the solve…" }
        guard let scene = await Task.detached(operation: { ColmapScene.load(from: model) }).value else {
            throw PipelineError("The solved model couldn't be read.")
        }
        var options = settings.cloud.engineOptions
        if settings.maskPeople && FileManager.default.fileExists(atPath: masksDir.path) { options.masksDir = masksDir }
        let images = imagesDir, opts = options
        // Hops to the main actor in order, a few times a second at most.
        let (updates, feed) = AsyncStream.makeStream(of: DenseReconstructor.Update.self, bufferingPolicy: .bufferingNewest(4))
        let (lines, logFeed) = AsyncStream.makeStream(of: String.self)
        let watcher = Task { for await u in updates {
            update(.dense) { $0.fraction = u.fraction; $0.detail = u.detail }
            if let p = u.preview { depthPreview = NSImage(cgImage: p, size: .zero) }
        } }
        let logger = Task { for await l in lines { emit(l) } }
        defer { feed.finish(); logFeed.finish() }
        let result = try await DenseReconstructor().run(scene: scene, imagesDir: images, options: opts,
                                                        log: { logFeed.yield($0) }, progress: { feed.yield($0) })
        feed.finish(); logFeed.finish()
        await watcher.value
        await logger.value
        update(.dense) { $0.detail = "Saving…" }
        let dir = denseDir, url = cloudURL
        try await Task.detached {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try result.writePLY(to: url)
        }.value
        cloud = result
        cloudEdit = CloudEdit()
        update(.dense) { $0.detail = "\(result.count.formatted()) points" }
    }

    // 8. Cloud files

    /// Levels the cloud, applies the viewer's edits and writes the files for other apps.
    private func writeCloudFiles(model: URL) async throws {
        let s = settings, edit = cloudEdit, url = cloudURL, edited = editedCloudURL, dense = denseDir, out = exportsDir, name = name
        let loaded = cloud, spacing = Float(cloudInfo?.solveSpacing ?? 0), known = cloudInfo
        update(.files) { $0.fraction = -1; $0.detail = "Levelling the scene…" }
        let (all, info, written) = try await Task.detached { () -> (DenseCloud, CloudInfo, Int) in
            guard let cloud = loaded ?? DenseCloud(ply: url, spacing: spacing) else { throw PipelineError("The point cloud couldn't be read.") }
            var info: CloudInfo
            if let known { info = known } else {
                guard let scene = ColmapScene.load(from: model) else { throw PipelineError("The solved model couldn't be read.") }
                let a = CloudAligner.transform(cloud: cloud, scene: scene, detectGround: s.detectGround, cameraHeight: s.cameraHeight)
                let scale = simd_length(SIMD3(a.matrix[0].x, a.matrix[0].y, a.matrix[0].z))
                info = CloudInfo(points: cloud.count, spacing: Double(cloud.spacing * scale), solveSpacing: Double(cloud.spacing),
                                 transform: a.matrix.rowMajor, levelled: a.ground)
            }
            let fm = FileManager.default
            var final = cloud
            try? fm.removeItem(at: edited)
            if !edit.isIdentity {
                let r = CloudInfo.viewer * info.matrix.rotationOnly
                final = cloud.subset(cloud.indices(for: edit, rotation: r, bounds: CloudBounds(cloud, rotation: r)))
                guard final.count > 0 else { throw PipelineError("The edits remove every point. Widen the crop or lower the filters.") }
                try final.writePLY(to: edited)
            }
            info.points = final.count
            try fm.createDirectory(at: out, withIntermediateDirectories: true)
            let zUp = info.matrix
            var m = zUp
            if s.cloud.yUp { m = simd_float4x4(rows: [SIMD4(1, 0, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, -1, 0, 0), SIMD4(0, 0, 0, 1)]) * zUp }
            let base = out.appendingPathComponent(name + "_cloud").path
            try final.writePLY(to: URL(fileURLWithPath: base + ".ply"), transform: m)
            for (on, ext) in [(s.cloud.exportLAS, "las"), (s.cloud.exportXYZ, "xyz")] {
                let u = URL(fileURLWithPath: base + "." + ext)
                if !on { try? fm.removeItem(at: u) } else if ext == "las" { try final.writeLAS(to: u, transform: m) } else { try final.writeXYZ(to: u, transform: m) }
            }
            if s.mode == .cloud && s.cloud.mesh { try final.writePLY(to: dense.appendingPathComponent("aligned.ply"), transform: zUp) }
            return (cloud, info, final.count)
        }.value
        cloud = all
        cloudInfo = info
        savedEdit = edit
        emit(info.levelled ? "Levelled on the ground plane." : "No clear ground plane; levelled from the camera's own angle.")
        update(.files) { $0.detail = "\(written.formatted()) points written" }
    }

    // 9. Surface mesh

    private func buildMesh(_ colmap: String) async throws {
        update(.mesh) { $0.fraction = -1; $0.detail = "Wrapping a surface around the points…" }
        let input = denseDir.appendingPathComponent("aligned.ply"), out = exportsDir.appendingPathComponent("\(name)_mesh.ply")
        defer { try? FileManager.default.removeItem(at: input) }
        try? FileManager.default.removeItem(at: out)
        try await exec(colmap, ["poisson_mesher", "--input_path", input.path, "--output_path", out.path,
                                "--PoissonMeshing.depth", "\(settings.cloud.meshDetail)",
                                "--PoissonMeshing.trim", "\(max(5, settings.cloud.meshDetail - 3))",
                                // The mesher crashes at random when it uses several threads.
                                "--PoissonMeshing.num_threads", "1"] + Self.logArgs, stage: .mesh) { _, _ in false }
        guard FileManager.default.fileExists(atPath: out.path) else { throw PipelineError("COLMAP could not build a mesh from this cloud.") }
        update(.mesh) { $0.detail = out.lastPathComponent }
    }

    // 10. Blender

    private func buildBlend() async throws {
        guard let blender = ToolLocator.blender() else { return }
        let out = projectDir.appendingPathComponent("\(name)_\(settings.mode.rawValue).blend")
        try writeBlenderFiles(modelDir: settings.undistort && settings.mode == .track ? "undistorted_txt" : "sparse_txt")
        update(.blender) { $0.fraction = -1; $0.detail = "Launching Blender in background…" }
        try await exec(blender, ["--background", "--factory-startup",
                                 "--python", projectDir.appendingPathComponent(BlenderScript.fileName).path,
                                 "--", "--meta", projectDir.appendingPathComponent("track_meta.json").path,
                                 "--out", out.path],
                       stage: .blender) { line, job in
            if line.hasPrefix("GlassTrack:") {
                job.update(.blender) { $0.detail = String(line.dropFirst(11)).trimmingCharacters(in: .whitespaces) }
            }
            return false
        }
        guard FileManager.default.fileExists(atPath: out.path) else {
            throw PipelineError("Blender did not write the scene file.")
        }
        blendURL = out
        update(.blender) { $0.detail = out.lastPathComponent }
    }

    // MARK: Helpers

    static let logArgs = ["--log_target", "stderr", "--log_color", "0"]

    /// Runs a tool, piping lines to the log. `parse` returns true to hide a line from the log.
    private func exec(_ tool: String, _ args: [String], stage: StageID,
                      parse: @escaping (String, TrackJob) -> Bool) async throws {
        emit("$ \(URL(fileURLWithPath: tool).lastPathComponent) \(args.prefix(1).joined())")
        // Tools like COLMAP print many lines per second; hand them to the UI in batches
        // (~10 per second) so the screen isn't redrawn for every line.
        let batcher = LineBatcher { [weak self] lines in
            MainActor.assumeIsolated {
                guard let self else { return }
                for line in lines where !parse(line, self) {
                    self.emit(Self.cleanLog(line))
                }
            }
        }
        try await ProcessRunner.run(tool, args, workingDirectory: projectDir) { line in
            batcher.add(line)
        }
        // Deliver whatever is still queued before the stage completes.
        await withCheckedContinuation { c in
            DispatchQueue.main.async {
                batcher.flush()
                c.resume()
            }
        }
    }

    func update(_ id: StageID, _ change: (inout StageProgress) -> Void) {
        guard let i = stages.firstIndex(where: { $0.id == id }) else { return }
        change(&stages[i])
    }

    private func setState(_ id: StageID, _ state: StageState) { update(id) { $0.state = state } }

    private func markRunning(as state: StageState) {
        for i in stages.indices where stages[i].state == .running {
            stages[i].state = state
            stages[i].finishedAt = Date()
        }
    }

    func emit(_ line: String) {
        log.append(line)
        if log.count > 4000 { log.removeFirst(log.count - 4000) }
        onLog?(line)
    }

    /// Strips the glog prefix: "I20261016 11:37:24.353671 0x208b44f80 file.cc:123] message"
    static func cleanLog(_ line: String) -> String {
        if let r = line.range(of: "] "), line.first.map({ "IWEF".contains($0) }) == true,
           line.distance(from: line.startIndex, to: r.lowerBound) < 80 {
            return String(line[r.upperBound...])
        }
        return line
    }

    static func bracketProgress(_ line: String) -> (Int, Int)? {
        guard let r = line.range(of: #"\[(\d+)/(\d+)\]"#, options: .regularExpression) else { return nil }
        let nums = line[r].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        return nums.count == 2 ? (nums[0], nums[1]) : nil
    }

    static func listImages(in dir: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.filter(PhotoReader.isPhoto)
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    static func probe(_ url: URL, ffprobe: String) async throws -> VideoInfo {
        let out = OutputBox()
        try await ProcessRunner.run(ffprobe, ["-v", "error", "-select_streams", "v:0",
                                              "-show_entries", "stream=width,height,r_frame_rate,avg_frame_rate,nb_frames,duration:stream_side_data=rotation:format=duration",
                                              "-of", "json", url.path]) { out.append($0) }
        guard let data = out.text.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stream = (json["streams"] as? [[String: Any]])?.first,
              var w = stream["width"] as? Int, var h = stream["height"] as? Int
        else { throw PipelineError("Could not read the video file.") }

        func rate(_ s: Any?) -> Double? {
            guard let s = s as? String else { return nil }
            let p = s.split(separator: "/").compactMap { Double($0) }
            guard p.count == 2, p[1] > 0, p[0] > 0 else { return nil }
            return p[0] / p[1]
        }
        let fps = rate(stream["avg_frame_rate"]) ?? rate(stream["r_frame_rate"]) ?? 24
        let duration = Double(stream["duration"] as? String ?? "")
            ?? Double((json["format"] as? [String: Any])?["duration"] as? String ?? "") ?? 0
        let frames = Int(stream["nb_frames"] as? String ?? "") ?? Int((duration * fps).rounded())
        if let side = stream["side_data_list"] as? [[String: Any]],
           let rot = side.compactMap({ $0["rotation"] as? Int ?? ($0["rotation"] as? Double).map(Int.init) }).first,
           abs(rot) % 180 == 90 {
            swap(&w, &h)
        }
        return VideoInfo(width: w, height: h, fps: fps, frameCount: frames, duration: duration)
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Collects lines from a background reader and delivers them on the main queue at most every 0.1 s.
private final class LineBatcher: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [String] = []
    private var scheduled = false
    private let deliver: ([String]) -> Void

    init(deliver: @escaping ([String]) -> Void) { self.deliver = deliver }

    func add(_ line: String) {
        lock.lock()
        pending.append(line)
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        if schedule {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.flush() }
        }
    }

    /// Must be called on the main queue.
    func flush() {
        lock.lock()
        let lines = pending
        pending.removeAll()
        scheduled = false
        lock.unlock()
        if !lines.isEmpty { deliver(lines) }
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var text: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}

