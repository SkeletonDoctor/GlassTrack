import SwiftUI

/// Settings for footage that hasn't been started yet.
struct DraftPanel: View {
    @Bindable var job: TrackJob
    var onCancel: () -> Void
    var onStart: () -> Void
    @Environment(JobStore.self) private var store
    @State private var moreSolve = false
    @State private var moreOutput = false

    private var cloud: Bool { job.settings.mode == .cloud }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    Picker("Make", selection: $job.settings.mode.animation(.smooth(duration: 0.25))) {
                        ForEach(JobMode.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.large)
                    Text(cloud ? "A dense, coloured 3D scan of the scene. The result has no camera and no footage."
                               : "A solved camera that matches your footage, ready for 3D.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if cloud {
                        CloudSettingsForm(cloud: $job.settings.cloud)
                    } else {
                        PanelSection("Quality") {
                            PresetList(selection: $job.settings.quality, options: QualityPreset.allCases) { ($0.title, $0.subtitle, $0.symbol) }
                        }
                    }
                    Rule()
                    frames
                    Rule()
                    MoreRow(title: cloud ? "Camera solve" : "Lens and solver", open: $moreSolve) { solve }
                    Rule()
                    MoreRow(title: "Scene and output", open: $moreOutput) { output }
                }
                .padding(18)
            }
            .scrollIndicators(.never)
            PrimaryButton("\(cloud ? "Build from" : "Track") \(job.estimatedFrames) \(job.inputKind == .video ? "Frames" : "Photos")", action: onStart)
                .keyboardShortcut(.defaultAction)
                .disabled(job.videoInfo == nil && job.imageCount == 0)
                .padding(.horizontal, 18).padding(.bottom, 18).padding(.top, 10)
        }
        .glassPanel(width: 300)
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(.title2.weight(.semibold)).lineLimit(2).truncationMode(.middle)
                Text(clip).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            }
            Spacer(minLength: 6)
            Button(action: onCancel) { Image(systemName: "xmark").frame(width: 24, height: 24).background(.white.opacity(0.12), in: .circle).contentShape(.circle) }
                .buttonStyle(.plain).keyboardShortcut(.cancelAction).help("Choose different footage").accessibilityLabel("Choose different footage")
        }
    }

    private var clip: String {
        guard let v = job.videoInfo else { return "Reading…" }
        return job.inputKind == .video ? "\(v.width) × \(v.height)  ·  \(String(format: "%.3g", v.fps)) fps  ·  \(v.frameCount) frames"
                                       : "\(v.width) × \(v.height)  ·  \(job.imageCount) photos"
    }

    private var frames: some View {
        VStack(spacing: 10) {
            if job.inputKind == .video {
                if job.settings.sampling == .everyNth {
                    StepperRow(title: "Use every", value: $job.settings.frameStep, range: 1...30) { $0 == 1 ? "frame" : "\($0) frames" }
                } else {
                    StepperRow(title: "Frames per second", value: Binding(get: { Int(job.settings.targetFPS) }, set: { job.settings.targetFPS = Double($0) }), range: 1...30)
                }
            }
            ToggleRow("Mask people", note: job.settings.maskPeople ? "Moving people are ignored in every step." : nil, isOn: $job.settings.maskPeople)
            if !cloud { ToggleRow("Dense point cloud", note: "Adds a detailed scan of the set. Takes longer.", isOn: $job.settings.denseCloud) }
        }
    }

    private var solve: some View {
        VStack(spacing: 10) {
            if cloud { MenuRow(title: "Quality", selection: $job.settings.quality, options: QualityPreset.allCases) { $0.title } }
            MenuRow(title: "Lens", note: "How distortion is modelled.", selection: $job.settings.cameraModel, options: CameraModel.allCases) {
                switch $0 {
                case .simpleRadial: "Standard"
                case .radial: "Radial"
                case .opencv: "Wide, action cam"
                case .pinhole: "No distortion"
                case .simplePinhole: "Simple pinhole"
                }
            }
            MenuRow(title: "Matching", selection: $job.settings.matcher, options: MatcherKind.allCases) { $0 == .sequential ? "Neighbours (video)" : "All pairs (photos)" }
            MenuRow(title: "Solver", selection: $job.settings.mapper, options: MapperKind.allCases) { $0 == .incremental ? "Robust" : "Fast (GLOMAP)" }
            ToggleRow("Fixed zoom", note: "All frames share one lens.", isOn: $job.settings.singleCamera)
            if job.inputKind == .video {
                MenuRow(title: "Sample by", selection: $job.settings.sampling, options: FrameSampling.allCases) { $0 == .everyNth ? "Frame step" : "Frames per second" }
                SettingRow("Frame images") {
                    Picker("Frame images", selection: $job.settings.jpegQuality) { Text("Best").tag(2); Text("High").tag(4); Text("Smaller").tag(7) }
                        .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
                }
            }
            ToggleRow("Limit frame count", isOn: Binding(get: { job.settings.maxFrames > 0 }, set: { on in withAnimation(.snappy) { job.settings.maxFrames = on ? 300 : 0 } }))
            if job.settings.maxFrames > 0 { StepperRow(title: "Stop after", value: $job.settings.maxFrames, range: 10...5000, step: 10) { "\($0) frames" } }
        }
    }

    private var output: some View {
        VStack(spacing: 10) {
            ToggleRow("Level on the ground", isOn: $job.settings.detectGround)
            ToggleRow("Real-world scale", note: job.settings.cameraHeight > 0 ? "Set how high the camera was above the ground." : nil,
                      isOn: Binding(get: { job.settings.cameraHeight > 0 }, set: { on in withAnimation(.snappy) { job.settings.cameraHeight = on ? 1.5 : 0 } }))
                .disabled(!job.settings.detectGround)
            if job.settings.cameraHeight > 0 {
                StepperRow(title: "Camera height", value: Binding(get: { Int((job.settings.cameraHeight * 100).rounded()) }, set: { job.settings.cameraHeight = Double($0) / 100 }),
                           range: 10...30000, step: 5) { String(format: "%.2f m", Double($0) / 100) }
            }
            if !cloud { ToggleRow("Undistorted frames", note: "Also saves lens-corrected images.", isOn: $job.settings.undistort) }
            ToggleRow("Blender scene", note: ToolLocator.blender() == nil ? "Blender isn't installed." : nil, isOn: $job.settings.buildBlend)
                .disabled(ToolLocator.blender() == nil)
            SettingRow("Save to", note: job.outputRoot.path(percentEncoded: false)) { Button("Change…", action: chooseOutput).buttonStyle(.quietCompact) }
        }
    }

    private func chooseOutput() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        if panel.runModal() == .OK, let url = panel.url { job.outputRoot = url; store.outputRoot = url }
    }
}
