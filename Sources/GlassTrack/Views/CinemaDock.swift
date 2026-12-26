import SwiftUI

/// Playback, the shot's timeline with its keyframes, and the camera's quick actions.
struct CinemaDock: View {
    @Bindable var job: TrackJob
    @Bindable var session: CinemaSession

    @State private var editingLength = false

    private var isPath: Bool { job.shot.move == .path }
    private var pending: Bool { session.free != nil }

    var body: some View {
        VStack(spacing: 8) {
            if pending {
                Text(isPath ? "This view isn’t on the path yet. Add a keyframe to keep it." : "Looking around. Play or scrub to return to the original camera.")
                    .font(.caption).padding(.horizontal, 12).frame(height: 24).glassEffect(.regular, in: .capsule).transition(.opacity)
            }
            HStack(spacing: 14) {
                Button { session.play(!session.previewing) } label: {
                    Image(systemName: session.previewing ? "pause.fill" : "play.fill").font(.title3).frame(width: 24, height: 32).contentShape(.rect)
                }
                .help("Preview the shot (Space)").accessibilityLabel(session.previewing ? "Pause" : "Play shot")
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !session.previewing)) { _ in
                    CinemaScrubber(job: job, session: session, now: session.now)
                }
                Button { editingLength.toggle() } label: {
                    HStack(spacing: 4) {
                        TimelineView(.animation(minimumInterval: 1 / 30, paused: !session.previewing)) { _ in
                            Text(String(format: "%.1f", session.now * job.shot.seconds)).foregroundStyle(.secondary).frame(minWidth: 26, alignment: .trailing)
                        }
                        Text("/").foregroundStyle(.secondary)
                        Text(String(format: "%.1f s", job.shot.seconds))
                        Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
                    }
                    .monospacedDigit().fixedSize().padding(.horizontal, 10).frame(height: 28)
                    .background(.white.opacity(0.09), in: .capsule).contentShape(.capsule)
                }
                .help("Change how long the shot is").accessibilityLabel("Length").accessibilityValue(String(format: "%.1f seconds", job.shot.seconds))
                .popover(isPresented: $editingLength, arrowEdge: .top) { LengthEditor(job: job, session: session).padding(16).frame(width: 280) }
                if isPath {
                    Button { session.addKey() } label: {
                        Label("Keyframe", systemImage: "diamond.fill").foregroundStyle(pending ? .black : .primary)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background(pending ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.white.opacity(0.12)), in: .capsule).contentShape(.capsule)
                    }
                    .help("Keep this view as a keyframe, or start the next one (K)")
                }
                Menu {
                    Button("Reset Camera") { session.resetCamera() }
                    Button("Auto Focus") { session.focus(nil) }.disabled(job.shot.style.focus == nil && !job.shot.keys.contains { $0.focus != nil })
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 32).contentShape(.rect) }
                    .menuStyle(.button).menuIndicator(.hidden).accessibilityLabel("Camera options")
            }
            .buttonStyle(.plain).lineLimit(1).padding(.horizontal, 18).frame(height: 48).frame(maxWidth: 640).glassEffect(.regular, in: .capsule)
        }
        .animation(.snappy(duration: 0.2), value: pending)
    }
}

/// The shot's length, typed or picked.
private struct LengthEditor: View {
    @Bindable var job: TrackJob
    let session: CinemaSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LengthRow(job: job, session: session)
            HStack(spacing: 6) {
                ForEach([5, 10, 15, 30, 60], id: \.self) { s in
                    let on = job.shot.seconds == Double(s)
                    Button { session.setLength(Double(s)) } label: {
                        Text("\(s) s").monospacedDigit().foregroundStyle(on ? .black : .primary).frame(maxWidth: .infinity).frame(height: 26)
                            .background(on ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary.opacity(0.1)), in: .capsule).contentShape(.capsule)
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            Text(job.shot.move == .path ? "Up to 3 minutes. Keyframes spread out to fit." : "Up to 3 minutes. A longer shot moves more slowly.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct LengthRow: View {
    @Bindable var job: TrackJob
    let session: CinemaSession
    var body: some View {
        SettingRow("Length") {
            NumberField("Length", value: Binding(get: { job.shot.seconds }, set: session.setLength), range: CloudShot.lengths, digits: 1, unit: "s", step: 0.05).frame(width: 74)
        }
    }
}

/// Drag to move through the shot. Keyframes are diamonds that can be dragged along the time.
private struct CinemaScrubber: View {
    @Bindable var job: TrackJob
    let session: CinemaSession
    let now: Double
    @State private var grabbed: UUID?
    @State private var dragging = false

    var body: some View {
        GeometryReader { g in
            let w = g.size.width - 16
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.16)).frame(height: 4).padding(.horizontal, 8)
                Capsule().fill(.white.opacity(0.45)).frame(width: max(0, now * w), height: 4).offset(x: 8)
                if job.shot.move == .path {
                    let on = session.previewing || session.free != nil ? nil : job.shot.key(at: session.playhead).map { job.shot.keys[$0].id }
                    ForEach(job.shot.keys) { k in
                        Image(systemName: "diamond.fill").font(.system(size: 12)).foregroundStyle(k.id == on ? Theme.accent : .white)
                            .shadow(radius: 1).frame(width: 16).offset(x: k.t * w)
                    }
                }
                Capsule().fill(Theme.accent).frame(width: 3, height: 22).offset(x: 6.5 + now * w)
            }
            .frame(maxHeight: .infinity).contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let t = (v.location.x - 8) / max(w, 1)
                if !dragging {
                    dragging = true
                    grabbed = job.shot.move == .path ? job.shot.keys.min { abs($0.t - t) < abs($1.t - t) }.flatMap { abs($0.t - t) * w < 9 ? $0.id : nil } : nil
                }
                if let grabbed, let k = job.shot.keys.first(where: { $0.id == grabbed }) {
                    // A click on a keyframe only goes there; a real drag retimes it.
                    if abs(v.translation.width) > 3 { session.moveKey(grabbed, to: t) } else { session.seek(k.t) }
                } else { session.seek(t) }
            }.onEnded { _ in dragging = false; grabbed = nil })
        }
        .frame(height: 32)
        .accessibilityRepresentation {
            Slider(value: Binding(get: { session.now }, set: { session.seek($0) }), in: 0...1) { Text("Position in the shot") }
        }
    }
}
