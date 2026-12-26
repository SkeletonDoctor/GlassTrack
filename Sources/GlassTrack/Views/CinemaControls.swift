import simd
import SwiftUI

/// Look, camera and export settings of the cinematic view.
struct CinemaControls: View {
    @Bindable var job: TrackJob
    @Bindable var session: CinemaSession
    @State private var lens = false
    @State private var colour = false

    var body: some View {
        Picker("Settings", selection: $session.tab) { ForEach(CinemaTab.allCases) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden()
        switch session.tab {
        case .look: look
        case .camera: camera
        case .export: export
        }
    }

    // MARK: Look

    private var preset: Binding<CloudPreset?> {
        Binding(get: { var s = job.shot.style; s.focus = nil; return CloudPreset.allCases.first { $0.style == s } },
                set: { if let p = $0 { let f = job.shot.style.focus; job.shot.style = p.style; job.shot.style.focus = f } })
    }

    @ViewBuilder private var look: some View {
        VStack(alignment: .leading, spacing: 8) {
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
    }

    // MARK: Camera

    @ViewBuilder private var camera: some View {
        PanelSection("Position") {
            CameraMap(job: job, session: session)
            CameraFields(session: session)
            HStack(spacing: 8) {
                Menu("View From") {
                    ForEach(CinemaAngle.allCases) { a in Button(a.rawValue) { session.look(from: a) } }
                }
                .menuStyle(.button).buttonStyle(.quiet).menuIndicator(.hidden)
                Button("Reset") { session.resetCamera() }.buttonStyle(.quiet).help("Back to the automatic framing")
            }
            SettingRow("Dragging", note: "Click the picture, then fly with W A S D, and Q E for down and up. Shift is faster, Option slower.") {
                Picker("Dragging", selection: $session.dragTurns) { Text("Orbits").tag(false); Text("Looks").tag(true) }.pickerStyle(.segmented).fixedSize()
            }
            ToggleRow("Stay aimed at one point", note: job.shot.aim != nil ? "The camera keeps facing the crosshair on the map." : nil,
                      isOn: Binding(get: { job.shot.aim != nil }, set: { session.setAim($0) }))
        }
        Rule()
        PanelSection("Move") {
            SettingRow("Camera move") {
                Picker("Camera move", selection: Binding(get: { job.shot.move }, set: { session.choose($0) })) {
                    Section { ForEach(CloudMove.simple) { Text($0.title).tag($0) } }
                    Section { ForEach(CloudMove.around) { Text($0.title).tag($0) } }
                    Section {
                        if !session.take.poses.isEmpty || job.shot.move == .original { Text(CloudMove.original.title).tag(CloudMove.original) }
                        Text(CloudMove.path.title).tag(CloudMove.path)
                    }
                }
                .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
            }
            if job.shot.move.isPreset, job.shot.move != .still {
                if job.shot.move == .turntable {
                    ToggleRow("Turn the other way", isOn: Binding(get: { job.shot.moveAmount < 0 }, set: { job.shot.moveAmount = abs(job.shot.moveAmount) * ($0 ? -1 : 1) }))
                } else { slider("Amount", $job.shot.moveAmount, -1...1, percent(job.shot.moveAmount)) }
            }
            if job.shot.move == .original { amount("Steadiness", $job.shot.steady) }
            if job.shot.move == .path {
                MenuRow(title: "Speed", selection: $job.shot.flow, options: CloudFlow.allCases) { $0.title }
                KeyList(job: job, session: session)
            } else if job.shot.move != .still {
                MenuRow(title: "Speed", selection: $job.shot.ease, options: CloudEase.allCases) { $0.title }
            }
            amount("Handheld shake", $job.shot.shake)
            LengthRow(job: job, session: session)
            if job.shot.move != .path {
                Button("Edit as Keyframes") { session.makeKeys() }.buttonStyle(.quiet).help("Turns this move into a custom path you can change point by point")
            }
        }
    }

    // MARK: Export

    @ViewBuilder private var export: some View {
        PanelSection("Picture") {
            Picker("Camera held", selection: Binding(get: { job.shot.size.height > job.shot.size.width || (job.shot.shape != .custom && job.shot.portrait) }, set: hold)) {
                Label("Landscape", systemImage: "rectangle").tag(false)
                Label("Portrait", systemImage: "rectangle.portrait").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().disabled(job.shot.shape == .square)
            SettingRow("Shape") {
                Picker("Shape", selection: $job.shot.shape) { ForEach(CloudShape.allCases) { Text($0.title(portrait: job.shot.portrait)).tag($0) } }
                    .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
            }
            if job.shot.shape == .custom {
                HStack(spacing: 8) {
                    NumberField("Width", value: whole($job.shot.customWidth), range: edges, digits: 0, unit: "px", step: 2)
                    Text("×").foregroundStyle(.secondary)
                    NumberField("Height", value: whole($job.shot.customHeight), range: edges, digits: 0, unit: "px", step: 2)
                }
            } else {
                SettingRow("Size") {
                    Picker("Size", selection: $job.shot.resolution) { ForEach(CloudResolution.allCases) { Text($0.title).tag($0) } }.pickerStyle(.segmented).fixedSize()
                }
            }
            MenuRow(title: "Guides", selection: $session.guide, options: CinemaGuide.allCases) { $0.rawValue }
        }
        Rule()
        PanelSection("Movie") {
            LengthRow(job: job, session: session)
            MenuRow(title: "File", note: job.shot.file.note, selection: $job.shot.file, options: CloudFile.allCases) { $0.title }
            SettingRow("Frame rate") {
                Picker("Frame rate", selection: $job.shot.fps) { ForEach([24, 25, 30, 50, 60], id: \.self) { Text("\($0) fps").tag($0) } }
                    .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
            }
            if let used = job.shot.usedBitRate {
                SettingRow("Bit rate") {
                    Picker("Bit rate", selection: Binding(get: { job.shot.bitRate != nil }, set: { job.shot.bitRate = $0 ? used : nil })) {
                        Text("Automatic (\(Int(job.shot.autoBitRate)) Mbps)").tag(false)
                        Text("Custom").tag(true)
                    }
                    .pickerStyle(.menu).buttonStyle(.borderless).tint(.primary).fixedSize()
                }
                if job.shot.bitRate != nil {
                    HStack(spacing: 10) {
                        // Even steps along the slider feel like even steps in quality.
                        Slider(value: Binding(get: { log(used) }, set: { job.shot.bitRate = exp($0).rounded() }), in: log(CloudShot.bitRates.lowerBound)...log(CloudShot.bitRates.upperBound)) { Text("Bit rate") }
                            .labelsHidden().controlSize(.small)
                        NumberField("Megabits per second", value: Binding(get: { used }, set: { job.shot.bitRate = $0 }), range: CloudShot.bitRates, digits: 0, unit: "Mbps", step: 0.5).frame(width: 96)
                    }
                }
            }
            Text("\(String(job.shot.size.width)) × \(String(job.shot.size.height)), \(job.shot.frames) frames" + (job.shot.expectedBytes.map { ", about " + Int64($0).formatted(.byteCount(style: .file)) } ?? ""))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            if let p = session.exportProgress {
                HStack(spacing: 10) {
                    ProgressView(value: p)
                    Button("Cancel") { session.cancelExport() }.buttonStyle(.quietCompact)
                }
            } else {
                Button(job.shot.file == .png ? "Export Pictures" : "Export Movie") { session.export() }.buttonStyle(.primary)
                    .disabled(session.loading || session.shown == nil || job.shot.sizeProblem != nil)
            }
            Button("Save Still") { session.saveStill() }.buttonStyle(.quiet).disabled(session.loading || session.shown == nil)
                .help("Saves the view on screen as a PNG at this size")
            if let m = job.shot.sizeProblem ?? session.exportMessage { Text(m).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private let edges = Double(CloudShot.edges.lowerBound)...Double(CloudShot.edges.upperBound)
    private func whole(_ b: Binding<Int>) -> Binding<Double> { Binding(get: { Double(b.wrappedValue) }, set: { b.wrappedValue = Int($0.rounded()) }) }

    private func hold(_ portrait: Bool) {
        job.shot.portrait = portrait
        if job.shot.shape == .custom, (job.shot.customHeight > job.shot.customWidth) != portrait { swap(&job.shot.customWidth, &job.shot.customHeight) }
    }

    private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
    private func amount(_ t: String, _ b: Binding<Double>) -> some View { slider(t, b, 0...1, percent(b.wrappedValue)) }
    private func slider(_ t: String, _ b: Binding<Double>, _ r: ClosedRange<Double>, _ text: String) -> some View {
        SliderRow(title: t, value: b, range: r, text: text)
    }
}

// MARK: - Position

/// Exact position, angle and lens of the camera on screen.
private struct CameraFields: View {
    let session: CinemaSession

    var body: some View {
        // Follows the camera while a preview plays.
        TimelineView(.animation(minimumInterval: 1 / 15, paused: !session.previewing)) { _ in
            let c = session.pose.camera, a = session.axes, eye = c.eye
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    NumberField("Side", value: along(a.right, eye), digits: 2, step: 0.02, caption: true)
                    NumberField("Height", value: along(SIMD3(0, 1, 0), eye), digits: 2, step: 0.02, caption: true)
                    NumberField("Forward", value: along(a.forward, eye), digits: 2, step: 0.02, caption: true)
                }
                HStack(spacing: 8) {
                    NumberField("Pan", value: Binding(get: { degrees(CloudCamera.near(c.yaw - session.home.yaw, 0)) }, set: { v in
                        session.edit { $0.turn(yaw: CloudCamera.near(session.home.yaw + radians(v), $0.yaw) - $0.yaw) }
                    }), range: -360...360, digits: 1, unit: "°", step: 0.5, caption: true)
                    NumberField("Tilt", value: Binding(get: { degrees(c.pitch) }, set: { v in session.edit { $0.turn(pitch: radians(v) - $0.pitch) } }),
                                range: -90...90, digits: 1, unit: "°", step: 0.5, caption: true)
                    NumberField("Roll", value: Binding(get: { degrees(CloudCamera.near(c.roll, 0)) }, set: { v in session.edit(keepsAim: true) { $0.roll = radians(v) } }),
                                range: -180...180, digits: 1, unit: "°", step: 0.5, caption: true)
                }
                SliderRow(title: "Lens", value: Binding(get: { log(Double(c.focalLength)) }, set: { v in session.edit(keepsAim: true) { $0.focalLength = Float(exp(v)) } }),
                          range: log(10)...log(200), text: "\(Int(c.focalLength.rounded())) mm")
            }
        }
    }

    private func along(_ axis: SIMD3<Float>, _ eye: SIMD3<Float>) -> Binding<Double> {
        Binding(get: { Double(simd_dot(eye, axis)) }, set: { v in
            session.edit(keepsAim: true) { $0.place(at: $0.eye + axis * (Float(v) - simd_dot($0.eye, axis))) }
        })
    }
    private func degrees(_ r: Float) -> Double { Double(r) * 180 / .pi }
    private func radians(_ d: Double) -> Float { Float(d * .pi / 180) }
}

/// A number to type, or to drag sideways on its caption or unit.
struct NumberField: View {
    let title: String
    @Binding var value: Double
    var range: ClosedRange<Double> = -9999...9999
    var digits = 2
    var unit = ""
    var step = 0.01
    var caption = false
    @State private var text = ""
    @State private var before = ""        // what the field said when editing began
    @State private var from: Double?
    @FocusState private var focused: Bool

    init(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = -9999...9999, digits: Int, unit: String = "", step: Double, caption: Bool = false) {
        self.title = title; _value = value; self.range = range; self.digits = digits; self.unit = unit; self.step = step; self.caption = caption
    }

    /// A value that rounds to nothing is shown without a minus sign.
    private var shown: String { String(format: "%.\(digits)f", abs(value) < 0.5 * pow(10, -Double(digits)) ? 0 : value) }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if caption { grip(Text(title).font(.caption).foregroundStyle(.secondary)) }
            HStack(spacing: 2) {
                TextField(title, text: Binding(get: { focused ? text : shown }, set: { text = $0 }))
                    .textFieldStyle(.plain).monospacedDigit().focused($focused).labelsHidden()
                    .onSubmit { focused = false }
                if !unit.isEmpty { grip(Text(unit).foregroundStyle(.secondary)) }
            }
            .padding(.horizontal, 8).frame(height: 26)
            .background(.white.opacity(focused ? 0.18 : 0.09), in: .rect(cornerRadius: 7, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: focused) { was, now in if now { text = shown; before = text } else if was { commit() } }
        .accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private func grip(_ label: some View) -> some View {
        label.contentShape(.rect).pointerStyle(.frameResize(position: .trailing))
            .gesture(DragGesture(minimumDistance: 2).onChanged { v in
                if from == nil { from = value }
                set(from! + v.translation.width * step)
            }.onEnded { _ in from = nil })
            .help("Drag sideways to change")
    }

    private func set(_ v: Double) { value = max(range.lowerBound, min(range.upperBound, v)) }

    private func commit() {
        // Accept both decimal signs, whatever the keyboard has.
        let t = text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: CharacterSet(charactersIn: "0123456789.-").inverted)
        if text != before, let v = Double(t), v.isFinite { set(v) }
    }
}

/// The keyframes of a custom path.
private struct KeyList: View {
    @Bindable var job: TrackJob
    let session: CinemaSession

    var body: some View {
        let on = session.free == nil && !session.previewing ? job.shot.key(at: session.playhead) : nil
        VStack(spacing: 2) {
            ForEach(Array(job.shot.keys.enumerated()), id: \.element.id) { i, k in
                HStack(spacing: 8) {
                    Button { session.seek(k.t) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "diamond.fill").font(.caption).foregroundStyle(on == i ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                            Text("Keyframe \(i + 1)")
                            Spacer(minLength: 0)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(on == i ? .isSelected : [])
                    NumberField("Time", value: Binding(get: { k.t * job.shot.seconds }, set: { session.moveKey(k.id, to: $0 / job.shot.seconds) }),
                                range: 0...job.shot.seconds, digits: 1, unit: "s", step: 0.05).frame(width: 66)
                    Button { session.removeKey(k.id) } label: { Image(systemName: "trash").frame(width: 22, height: 22).contentShape(.rect) }
                        .buttonStyle(.plain).foregroundStyle(.secondary).disabled(job.shot.keys.count < 2).help("Delete keyframe").accessibilityLabel("Delete keyframe \(i + 1)")
                }
                .padding(.horizontal, 8).frame(height: 32).rowHighlight(on == i)
            }
            Button("Add Keyframe") { session.addKey() }.buttonStyle(.quiet).padding(.top, 6)
            if job.shot.keys.count < 2 {
                Text("Frame the first view, add a keyframe, then frame the next one.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
            }
        }
        .padding(.horizontal, -8)
    }
}

// MARK: - Map

/// The cloud from above or from the side, with the camera, what it aims at and its path. Both can be dragged.
private struct CameraMap: View {
    @Bindable var job: TrackJob
    let session: CinemaSession
    @State private var side = false
    @State private var held: Handle?
    @State private var frozen: CGRect?

    private enum Handle { case eye, target }
    private let size = CGSize(width: 264, height: 178)

    var body: some View {
        let area = frozen ?? bounds
        ZStack(alignment: .topTrailing) {
            Canvas { g, _ in
                for d in session.dots { g.fill(Path(CGRect(origin: point(d.p, area), size: CGSize(width: 1.6, height: 1.6))), with: .color(d.color)) }
            }
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !session.previewing)) { _ in
                let c = session.pose.camera
                Canvas { g, _ in overlay(&g, c, area) }
            }
            Picker("Map", selection: $side) { Text("Top").tag(false); Text("Side").tag(true) }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize().padding(6)
        }
        .frame(width: size.width, height: size.height)
        .background(.black.opacity(0.35)).clipShape(.rect(cornerRadius: 10, style: .continuous))
        .contentShape(.rect)
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in drag(v, area) }.onEnded { _ in held = nil; frozen = nil })
        .help("Drag the camera or the crosshair it aims at")
        .accessibilityElement().accessibilityLabel("Map of the camera position").accessibilityHint("The fields below set the same position")
    }

    /// Side view looks across the scene, with forward to the right.
    private func flat(_ p: SIMD3<Float>) -> CGPoint {
        let a = session.axes
        return side ? CGPoint(x: Double(simd_dot(p, a.forward)), y: Double(-p.y)) : CGPoint(x: Double(simd_dot(p, a.right)), y: Double(-simd_dot(p, a.forward)))
    }

    private var bounds: CGRect {
        let pts = session.dots.map { flat($0.p) }
        guard pts.count > 20 else { return CGRect(x: -6, y: -6, width: 12, height: 12) }
        let x = pts.map(\.x).sorted(), y = pts.map(\.y).sorted(), a = pts.count / 40, b = pts.count - 1 - a
        var r = CGRect(x: x[a], y: y[a], width: x[b] - x[a], height: y[b] - y[a])
        var show = [session.pose.camera.eye, session.pose.camera.target]
        if job.shot.move == .path { show += job.shot.keys.map(\.camera.eye) }
        // A camera far outside would shrink the scene to a dot, so the map stops growing at some point.
        let most = r.insetBy(dx: -r.width * 1.5 - 4, dy: -r.height * 1.5 - 4)
        for p in show.map(flat) { r = r.union(CGRect(x: min(most.maxX, max(most.minX, p.x)), y: min(most.maxY, max(most.minY, p.y)), width: 0.001, height: 0.001)) }
        return r
    }

    private func scale(_ a: CGRect) -> CGFloat { min((size.width - 36) / max(a.width, 0.01), (size.height - 36) / max(a.height, 0.01)) }
    private func point(_ p: SIMD3<Float>, _ a: CGRect) -> CGPoint {
        let f = flat(p), k = scale(a)
        return CGPoint(x: size.width / 2 + (f.x - a.midX) * k, y: size.height / 2 + (f.y - a.midY) * k)
    }

    private func overlay(_ g: inout GraphicsContext, _ c: CloudCamera, _ area: CGRect) {
        let shot = job.shot
        if shot.move != .still {
            var path = Path()
            for i in 0...60 {
                let p = point(shot.pose(at: Double(i) / 60, home: session.home, take: session.take).camera.eye, area)
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            g.stroke(path, with: .color(Theme.accent.opacity(0.8)), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
        }
        if shot.move == .path {
            for k in shot.keys { let p = point(k.camera.eye, area); g.fill(Path(ellipseIn: CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)), with: .color(.white)) }
        }
        let eye = point(c.eye, area), aim = point(c.target, area)
        // What the lens sees, out to the aim point.
        let half = side ? c.halfHeight(shot.aspect) : c.halfHeight(shot.aspect) * shot.aspect, across = side ? c.up : c.right
        var cone = Path()
        cone.move(to: eye)
        for s in [Float(-1), 1] { cone.addLine(to: point(c.target + across * half * c.distance * s, area)) }
        cone.closeSubpath()
        g.fill(cone, with: .color(.white.opacity(0.13))); g.stroke(cone, with: .color(.white.opacity(0.4)), lineWidth: 1)
        var cross = Path(ellipseIn: CGRect(x: aim.x - 5, y: aim.y - 5, width: 10, height: 10))
        for (dx, dy) in [(8.0, 0.0), (0, 8)] { cross.move(to: CGPoint(x: aim.x - dx, y: aim.y - dy)); cross.addLine(to: CGPoint(x: aim.x + dx, y: aim.y + dy)) }
        g.stroke(cross, with: .color(shot.aim != nil ? Theme.accent : .white), lineWidth: 1.5)
        let dot = Path(ellipseIn: CGRect(x: eye.x - 6, y: eye.y - 6, width: 12, height: 12))
        g.fill(dot, with: .color(Theme.accent)); g.stroke(dot, with: .color(.black.opacity(0.6)), lineWidth: 1)
    }

    private func drag(_ v: DragGesture.Value, _ area: CGRect) {
        if held == nil {
            session.play(false)
            let c = session.pose.camera, e = point(c.eye, area), t = point(c.target, area)
            func far(_ p: CGPoint) -> CGFloat { hypot(p.x - v.startLocation.x, p.y - v.startLocation.y) }
            guard min(far(e), far(t)) < 22 else { return }
            held = far(e) <= far(t) ? .eye : .target
            frozen = area
        }
        guard let held else { return }
        let a = session.axes, k = scale(area)
        let x = Float((v.location.x - size.width / 2) / k + area.midX), y = Float((v.location.y - size.height / 2) / k + area.midY)
        // Only the two directions the map shows change; the third stays.
        func moved(_ p: SIMD3<Float>) -> SIMD3<Float> {
            side ? p + a.forward * (x - simd_dot(p, a.forward)) + SIMD3(0, -y - p.y, 0)
                 : p + a.right * (x - simd_dot(p, a.right)) + a.forward * (-y - simd_dot(p, a.forward))
        }
        switch held {
        case .eye: session.edit(keepsAim: true) { $0.place(at: moved($0.eye)) }
        case .target: session.edit { $0.look(at: moved($0.target)) }
        }
    }
}
