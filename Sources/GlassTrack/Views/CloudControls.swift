import SwiftUI

/// How the point cloud is built. Used for new clouds and when building again.
struct CloudSettingsForm: View {
    @Binding var cloud: CloudSettings
    var allowsMesh = true
    @State private var more = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelSection("Detail") {
                PresetList(selection: $cloud.detail, options: CloudDetail.allCases) { ($0.title, $0.subtitle, $0.symbol) }
            }
            Rule()
            VStack(spacing: 10) {
                SettingRow("Point limit") {
                    Picker("Point limit", selection: $cloud.maxPoints) {
                        ForEach([250_000, 500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000], id: \.self) { Text(Self.short($0)).tag($0) }
                    }
                    .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
                }
                MenuRow(title: "Keep", note: Self.reachNote(cloud.reach), selection: $cloud.reach, options: CloudReach.allCases) { $0.title }
                MenuRow(title: "Stray point removal", selection: $cloud.cleanup, options: CloudCleanup.allCases) { $0.title }
                ToggleRow("Skip plain areas", note: "Leaves out sky. Turn off to fill smooth walls and floors.", isOn: $cloud.trimFlat)
            }
            Rule()
            MoreRow(title: "Matching and accuracy", open: $more) {
                VStack(spacing: 10) {
                    StepperRow(title: "Frames that must agree", note: "Higher is cleaner, lower is fuller.", value: $cloud.minViews, range: 2...8)
                    StepperRow(title: "Frames compared", value: $cloud.neighbours, range: 4...16)
                    MenuRow(title: "Depth tolerance", selection: $cloud.precision, options: CloudPrecision.allCases) { $0.title }
                    SliderRow(title: "Point spacing", value: $cloud.spacing, range: 0.5...4,
                              text: abs(cloud.spacing - 1) < 0.05 ? "Automatic" : String(format: "%.1f×", cloud.spacing))
                    ToggleRow("Second pass", note: "Checks depth maps against each other. Slower, more accurate.", isOn: $cloud.refine)
                }
            }
            Rule()
            PanelSection("Files") {
                Text("A coloured PLY with normals is always written.").font(.caption).foregroundStyle(.secondary)
                ToggleRow("LAS", isOn: $cloud.exportLAS)
                ToggleRow("XYZ text", isOn: $cloud.exportXYZ)
                if allowsMesh {
                    ToggleRow("Surface mesh", note: cloud.mesh ? "PLY, and GLB when Blender is installed." : nil, isOn: $cloud.mesh.animation(.snappy))
                    if cloud.mesh {
                        StepperRow(title: "Mesh detail", value: $cloud.meshDetail, range: 7...12) { ["Low", "Low", "Medium", "High", "Very high", "Highest"][$0 - 7] }
                    }
                }
                SettingRow("Up axis", note: "For the files. Blender scenes are always Z up.") {
                    Picker("Up axis", selection: $cloud.yUp) { Text("Z").tag(false); Text("Y").tag(true) }.pickerStyle(.segmented).fixedSize()
                }
            }
        }
    }

    static func short(_ n: Int) -> String { n >= 1_000_000 ? "\(n / 1_000_000) million" : "\(n / 1000)k" }
    private static func reachNote(_ r: CloudReach) -> String {
        switch r {
        case .everything: "All distances, near to far."
        case .scene: "Drops the far background."
        case .subject: "Only what's close to the camera."
        }
    }
}

/// Look and clean-up controls for a finished cloud. Nothing on disk changes until edits are saved.
struct CloudEditor: View {
    @Bindable var job: TrackJob
    @Bindable var viewer: Viewer
    let cloud: DenseCloud
    @Environment(JobStore.self) private var store

    var body: some View {
        PanelSection("Look") {
            MenuRow(title: "Colour", selection: $viewer.coloring, options: CloudColoring.allCases) { $0.title }
            SliderRow(title: "Point size", value: $viewer.pointScale, range: 0.3...4, text: String(format: "%.1f×", viewer.pointScale))
        }
        Rule()
        PanelSection("Clean up") {
            StepperRow(title: "Seen by at least", value: Binding(get: { max(job.cloudEdit.minViews, job.settings.cloud.minViews) },
                                                                 set: { job.cloudEdit.minViews = $0 <= job.settings.cloud.minViews ? 0 : $0 }),
                       range: job.settings.cloud.minViews...17) { "\($0) frames" }
            SliderRow(title: "Points kept", value: $job.cloudEdit.keep, range: 0.02...1, text: "\(Int((job.cloudEdit.keep * 100).rounded()))%")
            MoreRow(title: "Crop", open: $viewer.cropping) {
                VStack(spacing: 6) {
                    RangeRow(title: "Width", low: $job.cloudEdit.cropLow.x, high: $job.cloudEdit.cropHigh.x)
                    RangeRow(title: "Height", low: $job.cloudEdit.cropLow.y, high: $job.cloudEdit.cropHigh.y)
                    RangeRow(title: "Depth", low: $job.cloudEdit.cropLow.z, high: $job.cloudEdit.cropHigh.z)
                }
            }
            if job.cloudEdit != job.savedEdit || !job.cloudEdit.isIdentity {
                HStack(spacing: 8) {
                    Button("Reset") { withAnimation(.snappy) { job.cloudEdit = CloudEdit() } }.disabled(job.cloudEdit.isIdentity)
                    Button("Save Edits") { store.redoCloud(job, rebuild: false) }.disabled(job.cloudEdit == job.savedEdit)
                        .help("Writes the edited cloud to the export files and the Blender scene. The full cloud is kept.")
                }
                .buttonStyle(.quiet)
            }
        }
    }
}

/// Sheet for building the cloud of a solved job, for the first time or again.
struct CloudSheet: View {
    @Bindable var job: TrackJob
    @Environment(JobStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft = CloudSettings()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(job.cloudInfo == nil ? "Add a point cloud" : "Build the cloud again").font(.title2.weight(.semibold))
                Text("Uses the finished solve, so only the cloud steps run.").foregroundStyle(.secondary)
            }
            .padding(20)
            ScrollView { CloudSettingsForm(cloud: $draft, allowsMesh: job.settings.mode == .cloud).padding(.horizontal, 20).padding(.bottom, 12) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Build") {
                    job.settings.cloud = draft
                    if job.settings.mode == .track { job.settings.denseCloud = true }
                    store.redoCloud(job, rebuild: true)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding(20)
        }
        .frame(width: 400, height: 620)
        .onAppear { draft = job.settings.cloud }
    }
}
