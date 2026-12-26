import AppKit
import SwiftUI
import UserNotifications

@main
enum Entry {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--cli") {
            runCLI(Array(args[(i + 1)...]))
        } else if let i = args.firstIndex(of: "--densify") {
            runDensifyCLI(Array(args[(i + 1)...]))
        } else if let i = args.firstIndex(of: "--cloud-video") {
            runCloudVideoCLI(Array(args[(i + 1)...]))
        } else if args.contains("--check-update") || args.contains("--install-update") {
            runUpdateCLI(install: args.contains("--install-update"))
        } else {
            GlassTrackApp.main()
        }
    }

    /// Headless update: `--check-update` reports the latest release, `--install-update` also
    /// installs it (without relaunching).
    static func runUpdateCLI(install: Bool) {
        Task { @MainActor in
            do {
                let release = try await Updater.fetchLatest()
                let newer = Updater.isNewer(release.version, than: Updater.currentVersion)
                print("Installed: \(Updater.currentVersion)  Latest: \(release.version)"
                      + (newer ? "  (update available)" : "  (up to date)"))
                if install && newer {
                    try await Updater.shared.install(release)
                    print("Installed GlassTrack \(release.version) at \(Bundle.main.bundleURL.path)")
                }
                exit(0)
            } catch {
                print("Update failed: \(error.localizedDescription)")
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    /// Builds a point cloud from an existing project:
    /// GlassTrack --densify <project folder> <out.ply> [draft|standard|fine|maximum]
    static func runDensifyCLI(_ a: [String]) {
        guard a.count >= 2 else {
            print("usage: GlassTrack --densify <project folder> <out.ply> [draft|standard|fine|maximum]")
            exit(2)
        }
        let dir = URL(fileURLWithPath: a[0])
        var s = CloudSettings()
        if a.count > 2, let d = CloudDetail(rawValue: a[2]) { s.detail = d }
        let options = s.engineOptions
        Task.detached {
            do {
                let models = (try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("sparse"), includingPropertiesForKeys: nil)) ?? []
                guard let best = models.max(by: { registeredImageCount(inBinaryModel: $0) < registeredImageCount(inBinaryModel: $1) }),
                      let scene = ColmapScene.load(from: best) else { throw PipelineError("No solved model in \(dir.path).") }
                let start = Date()
                let cloud = try await DenseReconstructor().run(scene: scene, imagesDir: dir.appendingPathComponent("images"), options: options,
                                                               log: { print($0) }, progress: { _ in })
                print(String(format: "Built in %.1f s, spacing %.5f", Date().timeIntervalSince(start), cloud.spacing))
                try cloud.writePLY(to: URL(fileURLWithPath: a[1]))
                exit(0)
            } catch {
                print("Failed: \(error.localizedDescription)")
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    /// Renders a cinematic movie of a cloud:
    /// GlassTrack --cloud-video <project folder> <out.mp4|out.mov|out.png|folder> [preset] [move] [seconds] [cloud.ply] [shot.json]
    static func runCloudVideoCLI(_ a: [String]) {
        guard a.count >= 2 else {
            print("usage: GlassTrack --cloud-video <project folder> <out.mp4|out.mov> [\(CloudPreset.allCases.map(\.rawValue).joined(separator: "|"))] [\(CloudMove.allCases.map(\.rawValue).joined(separator: "|"))] [seconds] [cloud.ply] [shot.json]")
            exit(2)
        }
        let dir = URL(fileURLWithPath: a[0]), out = URL(fileURLWithPath: a[1])
        Task.detached {
            do {
                let ply = a.count > 5 ? URL(fileURLWithPath: a[5]) : dir.appendingPathComponent("dense/cloud.ply")
                let models = (try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("sparse"), includingPropertiesForKeys: nil)) ?? []
                guard let best = models.max(by: { registeredImageCount(inBinaryModel: $0) < registeredImageCount(inBinaryModel: $1) }),
                      let scene = ColmapScene.load(from: best), let cloud = DenseCloud(ply: ply, spacing: 0) else { throw PipelineError("No point cloud in \(dir.path).") }
                var shot = CloudShot()
                if a.count > 2, let p = CloudPreset(rawValue: a[2]) { shot.style = p.style }
                if a.count > 3, let m = CloudMove(rawValue: a[3]) { shot.move = m }
                if a.count > 4, let s = Double(a[4]) { shot.seconds = s }
                if out.pathExtension == "mov" { shot.file = .proRes } else if out.pathExtension.isEmpty { shot.file = .png }
                // A saved shot replaces all of the above.
                if a.count > 6 { shot = try JSONDecoder().decode(CloudShot.self, from: Data(contentsOf: URL(fileURLWithPath: a[6]))) }
                let model = scene.sparse, frame = CloudFrame(points: cloud.positions, rotation: model.alignment)
                let half = scene.images.first.flatMap { scene.cameras[$0.camera] }.map { Float(max($0.width, $0.height)) / 2 / $0.pinhole.x } ?? 0.64
                let camera = frame.camera(for: model, points: cloud.positions, halfLong: half)
                let take = frame.take(for: model, numbers: [:], fps: 24, halfLong: half, distance: camera.distance)
                let renderer = try CloudRenderer(), start = Date()
                renderer.load(CloudRenderer.pack(cloud, edit: CloudEdit(), frame: frame), spacing: cloud.estimatedSpacing * frame.scale, home: camera)
                if out.pathExtension == "png" { try await CloudVideo.still(renderer: renderer, shot: shot, pose: shot.pose(at: 0.5, home: camera, take: take), time: 0, to: out) }
                else { try await CloudVideo.export(renderer: renderer, shot: shot, home: camera, take: take, to: out) { _ in } }
                print(String(format: "Rendered %.0f s of video in %.1f s: %@", shot.seconds, Date().timeIntervalSince(start), out.path))
                exit(0)
            } catch {
                print("Failed: \(error.localizedDescription)")
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    /// Headless mode: GlassTrack --cli <video|folder> <outputDir> [preview|balanced|high|ultra] [step] [options]
    static func runCLI(_ a: [String]) {
        guard a.count >= 2 else {
            print("usage: GlassTrack --cli <video|folder> <outputDir> [quality] [frameStep] [mask] [height=<m>] [cloud|dense] [detail=draft|standard|fine|maximum] [mesh] [las] [xyz]")
            exit(2)
        }
        MainActor.assumeIsolated {
            var s = JobSettings()
            if a.count > 2, let q = QualityPreset(rawValue: a[2]) { s.quality = q }
            if a.count > 3, let n = Int(a[3]) { s.frameStep = n }
            if a.dropFirst(4).contains("mask") { s.maskPeople = true }
            if let h = a.dropFirst(4).first(where: { $0.hasPrefix("height=") }), let m = Double(h.dropFirst(7)) {
                s.cameraHeight = m
            }
            let extra = a.dropFirst(4)
            if extra.contains("cloud") { s.mode = .cloud }
            if extra.contains("dense") { s.denseCloud = true }
            if let d = extra.first(where: { $0.hasPrefix("detail=") }) { s.cloud.detail = CloudDetail(rawValue: String(d.dropFirst(7))) ?? .standard }
            s.cloud.mesh = extra.contains("mesh")
            s.cloud.exportLAS = extra.contains("las")
            s.cloud.exportXYZ = extra.contains("xyz")
            s.undistort = false
            let job = TrackJob(input: URL(fileURLWithPath: a[0]), settings: s,
                               outputRoot: URL(fileURLWithPath: a[1]))
            var lastPct = -1
            job.onLog = { line in
                let pct = Int(job.overallProgress * 100)
                if pct != lastPct { lastPct = pct; print(String(format: "[%3d%%]", pct)) }
                print("  " + line)
            }
            Task { @MainActor in
                await job.loadInputPreview()
                job.start()
                while job.status == .running || job.status == .idle {
                    try? await Task.sleep(for: .milliseconds(200))
                }
                for st in job.stages { print("\(st.id.title): \(st.state) — \(st.detail)") }
                if let s = job.stats {
                    print("Registered \(s.registeredImages)/\(s.totalImages), points \(s.points), reproj \(s.meanReprojectionError ?? -1)")
                }
                if let c = job.cloudInfo { print("Cloud: \(c.points) points, spacing \(c.spacing), levelled \(c.levelled)") }
                print("Project: \(job.projectDir.path)")
                exit(job.status == .finished ? 0 : 1)
            }
        }
        RunLoop.main.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            // SwiftUI's onOpenURL usually handles this; it can also call us with an empty list.
            if !urls.isEmpty { JobStore.shared.pendingOpen = urls }
        }
    }
}

struct GlassTrackApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = JobStore.shared
    @State private var toolchain = Toolchain()
    @State private var updater = Updater.shared

    var body: some Scene {
        WindowGroup("GlassTrack") {
            ContentView()
                .environment(store)
                .environment(toolchain)
                .environment(updater)
                .frame(minWidth: 1040, minHeight: 680)
                .onAppear { updater.startAutomaticChecks() }
                .onOpenURL { store.pendingOpen = [$0] }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        }
        .handlesExternalEvents(matching: ["*"])
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New…") { store.selection = nil }
                    .keyboardShortcut("n")
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await updater.check(manual: true) } }
                    .disabled(updater.isBusy)
            }
            CommandGroup(replacing: .undoRedo) {
                let history = Viewer.shared.history
                Button(history.undoTitle) { history.undo() }.keyboardShortcut("z")
                Button(history.redoTitle) { history.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(before: .sidebar) {
                let viewer = Viewer.shared
                Button("3D") { viewer.show(.scene) }.keyboardShortcut("1")
                Button("Footage") { viewer.show(.footage) }.keyboardShortcut("2")
                Button("Cinematic") { viewer.show(.cinema) }.keyboardShortcut("3")
                Divider()
                Button("Reset 3D View") { viewer.look(from: .overview) }.keyboardShortcut("0")
                Button("Look Through Solved Camera") { viewer.look(from: .camera) }.keyboardShortcut("4")
                Button(viewer.panelsHidden ? "Show Panels" : "Hide Panels") { withAnimation(.smooth) { viewer.panelsHidden.toggle() } }
                    .keyboardShortcut("\\")
                Divider()
            }
            CommandMenu("Playback") {
                let viewer = Viewer.shared
                Button(viewer.playing || viewer.cinema.previewing ? "Pause" : "Play") { viewer.togglePlayback() }.keyboardShortcut(.space, modifiers: [])
                Button("Next Frame") { viewer.step(1) }.keyboardShortcut(.rightArrow, modifiers: .command)
                Button("Previous Frame") { viewer.step(-1) }.keyboardShortcut(.leftArrow, modifiers: .command)
            }
            CommandGroup(replacing: .help) {
                Button("GlassTrack on GitHub") { NSWorkspace.shared.open(Updater.repoURL) }
                Button("Release Notes") { NSWorkspace.shared.open(Updater.releasesURL) }
                Button("Report a Problem…") { NSWorkspace.shared.open(Updater.issuesURL) }
            }
        }

        Settings {
            SettingsView()
                .environment(store)
                .environment(toolchain)
                .environment(updater)
        }
    }
}

/// Holds all jobs and runs them one at a time.
@MainActor
@Observable
final class JobStore {
    static let shared = JobStore()

    var jobs: [TrackJob] = []
    var selection: TrackJob.ID?
    @ObservationIgnored private var terminating = false

    init() {
        load()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { JobStore.shared.prepareForQuit() }
        }
    }
    /// Footage opened via Finder / Dock, picked up by the New Track screen.
    var pendingOpen: [URL] = [] {
        didSet { if !pendingOpen.isEmpty { selection = nil } }
    }

    var outputRoot: URL {
        get {
            if let p = UserDefaults.standard.string(forKey: "outputRoot") { return URL(fileURLWithPath: p) }
            return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("GlassTrack", isDirectory: true)
        }
        set { UserDefaults.standard.set(newValue.path, forKey: "outputRoot"); objectWillChangeToken += 1 }
    }
    private var objectWillChangeToken = 0

    var defaultSettings: JobSettings {
        get {
            _ = objectWillChangeToken
            guard let d = UserDefaults.standard.data(forKey: "defaultSettings"),
                  let s = try? JSONDecoder().decode(JobSettings.self, from: d) else { return JobSettings() }
            return s
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "defaultSettings")
            objectWillChangeToken += 1
        }
    }

    var selectedJob: TrackJob? { jobs.first { $0.id == selection } }

    func enqueue(_ job: TrackJob) {
        job.onPersist = { [weak self] in self?.save() }
        jobs.insert(job, at: 0)
        selection = job.id
        defaultSettings = job.settings
        // Ask once, at the moment it matters: a solve is about to run for a while.
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
        }
        save()
        pump()
    }

    func remove(_ job: TrackJob) {
        job.cancel()
        jobs.removeAll { $0.id == job.id }
        if selection == job.id { selection = nil }
        save()
    }

    /// Re-queues a track. Failed or cancelled tracks pick up from their last finished stage;
    /// `fromScratch` solves everything again.
    func retry(_ job: TrackJob, fromScratch: Bool = false) {
        if fromScratch {
            job.resetProgress()
        } else {
            job.status = .idle
        }
        save()
        pump()
    }

    /// Runs the cloud steps again on a finished job: everything, or only the files after an edit.
    func redoCloud(_ job: TrackJob, rebuild: Bool) {
        job.redoCloud(rebuild: rebuild)
        save()
        pump()
    }

    // MARK: Persistence

    private static var storeURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "GlassTrack",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tracks.json")
    }

    private struct Saved: Codable {
        var jobs: [JobSnapshot]
        var selection: UUID?
    }

    func save() {
        guard !terminating else { return }
        write()
    }

    private func write() {
        let saved = Saved(jobs: jobs.map(\.snapshot), selection: selection)
        do {
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            try enc.encode(saved).write(to: Self.storeURL, options: .atomic)
        } catch {
            NSLog("GlassTrack: could not save tracks: \(error)")
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.storeURL) else { return }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let saved = try? dec.decode(Saved.self, from: data) else { return }
        jobs = saved.jobs.map { snap in
            let job = TrackJob(snapshot: snap)
            job.onPersist = { [weak self] in self?.save() }
            Task { await job.loadThumbnail() }
            return job
        }
        selection = saved.selection.flatMap { id in jobs.contains { $0.id == id } ? id : nil }
        // Pick up queued or interrupted solves once the run loop is going.
        Task { @MainActor in
            if ToolLocator.colmap() != nil { self.pump() }
        }
    }

    /// Saves state with running solves still marked running (so they resume next launch),
    /// then stops their child processes.
    private func prepareForQuit() {
        write()
        terminating = true
        for job in jobs where job.status == .running { job.cancel() }
    }

    /// Starts the oldest waiting job when nothing is running.
    func pump() {
        guard !jobs.contains(where: { $0.status == .running }) else { return }
        guard let next = jobs.last(where: { $0.status == .idle }) else { return }
        next.start()
        Task { @MainActor in
            while next.status == .running || next.status == .idle {
                // Overall progress on the Dock icon, so a long solve can be watched from anywhere.
                let badge = next.status == .running ? "\(Int(next.overallProgress * 100))%" : nil
                if NSApp.dockTile.badgeLabel != badge { NSApp.dockTile.badgeLabel = badge }
                try? await Task.sleep(for: .milliseconds(500))
            }
            NSApp.dockTile.badgeLabel = nil
            notifyFinished(next)
            pump()
        }
    }

    private func notifyFinished(_ job: TrackJob) {
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        NSSound(named: job.status == .finished ? "Glass" : "Basso")?.play()
        guard !NSApp.isActive, job.status != .cancelled, Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        if job.status == .finished {
            content.title = "\(job.settings.mode.title) finished"
            content.body = job.blendURL != nil ? "\(job.name) is ready to open in Blender." : "\(job.name) is ready."
        } else {
            content.title = "\(job.settings.mode.title) failed"
            content.body = "\(job.name) couldn't be finished. Open GlassTrack for details."
        }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: job.id.uuidString, content: content, trigger: nil))
    }
}

