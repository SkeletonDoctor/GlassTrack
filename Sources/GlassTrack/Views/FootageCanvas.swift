import SwiftUI

/// One frame of the shot filling the window, with its tracked points and their recent motion.
struct FootageCanvas: View {
    let track: FootageTrack
    var frame: Int
    var points = true

    var body: some View {
        GeometryReader { geo in
            let k = max(geo.size.width / track.size.width, geo.size.height / track.size.height)
            let ox = (geo.size.width - track.size.width * k) / 2, oy = (geo.size.height - track.size.height * k) / 2
            ZStack {
                if let im = track.image(frame) {
                    Image(nsImage: im).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height).clipped()
                }
                if points, track.frames.indices.contains(frame) {
                    Canvas { ctx, _ in
                        func at(_ x: Float, _ y: Float) -> CGPoint { CGPoint(x: CGFloat(x) * k + ox, y: CGFloat(y) * k + oy) }
                        let marks = track.frames[frame].marks, thin = Int64(max(1, marks.count / Int(min(900, max(60, geo.size.width)))))
                        for m in marks where m.id % thin == 0 {
                            let color = Theme.error(Double(m.error)), here = at(m.x, m.y)
                            var path = Path()
                            path.move(to: here)
                            var drawn = false
                            for back in 1...7 {
                                guard frame - back >= 0, let q = track.positions[frame - back][m.id] else { break }
                                path.addLine(to: at(q.x, q.y)); drawn = true
                            }
                            if drawn { ctx.stroke(path, with: .color(color.opacity(0.55)), lineWidth: 1) }
                            ctx.fill(Path(ellipseIn: CGRect(x: here.x - 1.8, y: here.y - 1.8, width: 3.6, height: 3.6)), with: .color(color))
                        }
                    }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Footage, frame \(track.frames.indices.contains(frame) ? track.frames[frame].number : 0)")
    }
}

/// Playback, filmstrip and the error of every frame. Drag to scrub.
struct Timeline: View {
    let job: TrackJob
    let track: FootageTrack
    @Bindable var viewer: Viewer

    private var current: FootageTrack.Frame? { track.frames.indices.contains(viewer.frame) ? track.frames[viewer.frame] : nil }

    var body: some View {
        let quality = job.frameQuality
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                Button { viewer.playing.toggle() } label: {
                    Image(systemName: viewer.playing ? "pause.fill" : "play.fill").font(.title3)
                        .frame(width: 24, height: 24).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(viewer.playing ? "Pause" : "Play")
                Text("Frame \(current?.number ?? 0)").fontWeight(.medium)
                if let c = current {
                    Text(c.solved ? "\(c.marks.count.formatted()) points" : "Not solved")
                        .foregroundStyle(c.solved ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                }
                Spacer(minLength: 8)
                if quality.indices.contains(viewer.frame), let e = quality[viewer.frame].error {
                    Text("Error").foregroundStyle(.secondary)
                    Text(String(format: "%.2f px", e)).fontWeight(.medium).foregroundStyle(Theme.error(e))
                }
            }
            .font(.callout).monospacedDigit().lineLimit(1)

            GeometryReader { g in
                let count = max(track.frames.count, 1), cells = max(4, Int(g.size.width / 62)), w = g.size.width / CGFloat(cells)
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 0) {
                        ForEach(0..<cells, id: \.self) { i in
                            FilmCell(track: track, index: min(count - 1, Int((Double(i) + 0.5) / Double(cells) * Double(count)))).frame(width: w, height: 42)
                        }
                    }
                    .clipShape(.rect(cornerRadius: 8, style: .continuous))
                    ErrorStrip(quality: quality).frame(height: 24).offset(y: 46)
                    Capsule().fill(.white).frame(width: 3, height: 76).shadow(color: .black.opacity(0.5), radius: 3)
                        .offset(x: g.size.width * (Double(viewer.frame) + 0.5) / Double(count) - 1.5, y: -3)
                }
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                    viewer.playing = false
                    viewer.frame = max(0, min(count - 1, Int(v.location.x / g.size.width * CGFloat(count))))
                })
            }
            .frame(height: 72)
            .accessibilityElement()
            .accessibilityLabel("Timeline")
            .accessibilityValue("Frame \(current?.number ?? 0)")
            .accessibilityAdjustableAction { viewer.step($0 == .increment ? 1 : -1) }
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 22, style: .continuous))
    }
}

private struct FilmCell: View {
    let track: FootageTrack
    let index: Int
    @State private var image: NSImage?

    var body: some View {
        Color.white.opacity(0.06)
            .overlay { if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) } }
            .clipped()
            .task(id: index) { image = await Task.detached { track.thumb(index) }.value }
    }
}

/// Bars, one per frame: height is the error, red means the frame didn't solve.
struct ErrorStrip: View {
    let quality: [TrackJob.FrameQuality]
    var body: some View {
        Canvas { ctx, size in
            guard !quality.isEmpty else { return }
            let top = max(quality.compactMap(\.error).max() ?? 1, 1), w = size.width / CGFloat(quality.count)
            for (i, q) in quality.enumerated() {
                let h = q.error.map { max(2, size.height * $0 / top) } ?? size.height
                ctx.fill(Path(CGRect(x: CGFloat(i) * w, y: size.height - h, width: max(w - (w > 4 ? 1 : 0), 0.5), height: h)),
                         with: .color(q.error.map { Theme.error($0).opacity(0.75) } ?? .red.opacity(0.7)))
            }
        }
        .accessibilityHidden(true)
    }
}
