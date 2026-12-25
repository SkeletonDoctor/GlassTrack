import SwiftUI

/// Every track and cloud, newest first.
struct LibraryPanel: View {
    @Environment(JobStore.self) private var store
    @Environment(Updater.self) private var updater
    @Environment(Toolchain.self) private var toolchain

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color.clear.frame(height: 34)
            Text("Library").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 8).padding(.bottom, 2)
                .accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVStack(spacing: 2) { ForEach(store.jobs) { LibraryRow(job: $0) } }
                if store.jobs.isEmpty {
                    Text("Finished tracks and point clouds appear here.").font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                }
            }
            .scrollIndicators(.never)
            VStack(spacing: 8) {
                UpdateBanner()
                if !toolchain.isInstalled(.blender) {
                    SettingsLink { Label("Blender not found", systemImage: "exclamationmark.triangle") }
                        .buttonStyle(.quiet).help("Solves still work, but no Blender scene or camera exports are written. Set its location in Settings.")
                }
                Button { store.selection = nil } label: { Label("New", systemImage: "plus") }
                    .buttonStyle(.quiet).help("Track a camera or build a point cloud (⌘N)")
            }
            .animation(.smooth, value: updater.offered)
        }
        .padding(10)
        .glassPanel(width: 214)
    }
}

private struct LibraryRow: View {
    let job: TrackJob
    @Environment(JobStore.self) private var store

    var body: some View {
        let on = store.selection == job.id
        Button { store.selection = job.id } label: {
            HStack(spacing: 10) {
                Thumb(image: job.thumbnail, symbol: job.inputKind == .video ? "film" : "photo.stack")
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.name).font(.callout.weight(.medium)).lineLimit(1)
                    HStack(spacing: 4) {
                        Image(systemName: job.settings.mode.symbol).imageScale(.small).accessibilityLabel(job.settings.mode.title)
                        Text(status).monospacedDigit().lineLimit(1)
                    }
                    .font(.caption).foregroundStyle(failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                }
                Spacer(minLength: 0)
            }
            .padding(6).rowHighlight(on)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .contextMenu {
            if job.status == .finished, let blend = job.blendURL { Button("Open in Blender") { NSWorkspace.shared.open(blend) } }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([job.projectDir]) }
            if job.status == .running {
                Button("Stop") { job.cancel() }
            } else if job.status != .idle {
                Button(job.status == .finished ? "Solve Again" : "Try Again") { store.retry(job, fromScratch: job.status == .finished) }
            }
            Divider()
            Button("Remove from Library", role: .destructive) { store.remove(job) }
        }
    }

    private var failed: Bool { if case .failed = job.status { true } else { false } }

    private var status: String {
        switch job.status {
        case .idle: "Waiting"
        case .running: "\(Int(job.overallProgress * 100))%"
        case .failed: "Failed"
        case .cancelled: "Stopped"
        case .finished:
            if job.settings.mode == .cloud { job.cloudInfo.map { "\($0.points.formatted(.number.notation(.compactName))) points" } ?? "Done" }
            else { job.stats?.meanReprojectionError.map { String(format: "%.2f px", $0) } ?? "Solved" }
        }
    }
}
