import MetalKit
import simd
import SwiftUI

/// The cloud drawn as film. The outlined area is exactly what an exported movie shows.
struct CinemaCanvas: View {
    @Bindable var job: TrackJob
    @Bindable var session: CinemaSession
    var insets: EdgeInsets

    private struct Key: Equatable { var cloud: UUID?; var edit: CloudEdit }

    var body: some View {
        GeometryReader { g in
            let pic = picture(in: g.size)
            ZStack(alignment: .topLeading) {
                if session.shown != nil, session.shown == job.cloud?.id { CinemaView(job: job, session: session, picture: pic, size: g.size) }
                RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(session.previewing ? 0.12 : 0.28), lineWidth: 1)
                    .frame(width: pic.width, height: pic.height).offset(x: pic.minX, y: pic.minY).allowsHitTesting(false)
                if !session.previewing { GuideLines(guide: session.guide, portrait: pic.height > pic.width).frame(width: pic.width, height: pic.height).offset(x: pic.minX, y: pic.minY).allowsHitTesting(false) }
                if session.loading || session.problem != nil {
                    Group { if let p = session.problem { Text(p) } else { ProgressView().controlSize(.large) } }
                        .frame(width: pic.width, height: pic.height).offset(x: pic.minX, y: pic.minY)
                }
            }
        }
        .task(id: Key(cloud: job.cloud?.id, edit: job.cloudEdit)) { await session.load(job) }
        .onDisappear { session.play(false) }
    }

    private func picture(in size: CGSize) -> CGRect {
        let area = CGRect(x: insets.leading, y: insets.top, width: max(50, size.width - insets.leading - insets.trailing), height: max(50, size.height - insets.top - insets.bottom))
        let (w, h) = job.shot.size, k = min(area.width / CGFloat(w), area.height / CGFloat(h))
        let s = CGSize(width: CGFloat(w) * k, height: CGFloat(h) * k)
        return CGRect(x: area.midX - s.width / 2, y: area.midY - s.height / 2, width: s.width, height: s.height)
    }
}

private struct CinemaView: NSViewRepresentable {
    let job: TrackJob
    let session: CinemaSession
    var picture: CGRect
    var size: CGSize

    func makeNSView(context: Context) -> CinemaMTKView {
        let v = CinemaMTKView(frame: .zero, device: session.renderer?.device)
        v.colorPixelFormat = .bgra8Unorm
        v.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        v.preferredFramesPerSecond = 60
        v.autoResizeDrawable = false
        v.delegate = v
        v.setAccessibilityElement(true)
        v.setAccessibilityLabel("Cinematic view of the point cloud")
        v.setAccessibilityHelp("Drag to orbit, scroll to pan, pinch to zoom, click to focus, W A S D to fly")
        updateNSView(v, context: context)
        return v
    }

    func updateNSView(_ v: CinemaMTKView, context: Context) {
        (v.job, v.session, v.picture, v.fullSize) = (job, session, picture, size)
    }
}

final class CinemaMTKView: MTKView, MTKViewDelegate {
    var job: TrackJob?
    var session: CinemaSession?
    var picture = CGRect.zero
    var fullSize = CGSize.zero
    private var held: Set<UInt16> = []        // flying keys that are down
    private var dragged = false
    private var lastDraw = 0.0

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let job, let session, let renderer = session.renderer, fullSize.width > 1 else { return }
        // A covered window only needs a picture to show when it comes back.
        let now = CACurrentMediaTime()
        if window?.occlusionState.contains(.visible) != true, now - lastDraw < 1 { return }
        fly(min(now - lastDraw, 0.1), renderer)
        lastDraw = now
        // Full Retina is wasted on soft, moving points; cap the width to keep playback smooth.
        let scale = min(window?.backingScaleFactor ?? 2, max(1, 2400 / fullSize.width))
        let wanted = CGSize(width: (fullSize.width * scale).rounded(), height: (fullSize.height * scale).rounded())
        if drawableSize != wanted { drawableSize = wanted }
        guard let drawable = currentDrawable, let pass = currentRenderPassDescriptor else { return }
        let region = CGRect(x: picture.minX * scale, y: picture.minY * scale, width: picture.width * scale, height: picture.height * scale)
        renderer.draw(to: pass, width: drawable.texture.width, height: drawable.texture.height, pose: session.pose, style: job.shot.style,
                      time: session.clock, region: region, present: drawable)
    }

    // MARK: Camera

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in if let self, let w = window, !(w.firstResponder is NSTextView) { w.makeFirstResponder(self) } }
    }

    // By position on the keyboard, so other layouts keep the same shape.
    private enum Key { static let w: UInt16 = 13, a: UInt16 = 0, s: UInt16 = 1, d: UInt16 = 2, q: UInt16 = 12, e: UInt16 = 14, k: UInt16 = 40 }

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control]) else { return super.keyDown(with: event) }
        switch event.keyCode {
        case Key.w, Key.a, Key.s, Key.d, Key.q, Key.e: held.insert(event.keyCode)
        case Key.k: if !event.isARepeat { session?.addKey() }
        default: super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) { if held.remove(event.keyCode) == nil { super.keyUp(with: event) } }
    override func resignFirstResponder() -> Bool { held = []; return super.resignFirstResponder() }

    private func fly(_ dt: Double, _ renderer: CloudRenderer) {
        guard !held.isEmpty, let session else { return }
        if window?.isKeyWindow != true { held = []; return }
        let c = session.pose.camera, flags = NSEvent.modifierFlags
        func on(_ plus: UInt16, _ minus: UInt16) -> Float { (held.contains(plus) ? 1 : 0) - (held.contains(minus) ? 1 : 0) }
        let ahead = c.forward * on(Key.w, Key.s), aside = c.right * on(Key.d, Key.a)
        let way = ahead + aside + SIMD3<Float>(0, on(Key.e, Key.q), 0)
        guard simd_length(way) > 0.01 else { return }
        let rate: Float = flags.contains(.shift) ? 1.2 : flags.contains(.option) ? 0.08 : 0.35
        let step = simd_normalize(way) * renderer.reach * rate * Float(dt)
        session.edit(keepsAim: true) { $0.place(at: $0.eye + step) }
    }

    override func mouseDown(with event: NSEvent) { dragged = false; window?.makeFirstResponder(self) }

    override func mouseDragged(with event: NSEvent) {
        dragged = true
        if event.modifierFlags.contains(.shift) || event.modifierFlags.contains(.option) { pan(event.deltaX, event.deltaY); return }
        let x = Float(event.deltaX) * 0.005, y = Float(event.deltaY) * 0.005
        if session?.dragTurns == true { session?.edit { $0.turn(yaw: -x * 0.6, pitch: y * 0.6) } }
        else { session?.edit { $0.yaw += x; $0.pitch -= y } }
    }

    override func rightMouseDragged(with event: NSEvent) { pan(event.deltaX, event.deltaY) }

    private func pan(_ dx: CGFloat, _ dy: CGFloat) {
        let height = Float(max(picture.height, 1)), aspect = Float(picture.width) / height
        session?.edit { c in
            let unit = 2 * c.halfHeight(aspect) * c.distance / height
            c.target += (c.up * Float(dy) - c.right * Float(dx)) * unit
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) { pan(event.scrollingDeltaX, event.scrollingDeltaY) }
        else { zoom(Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.005 : 0.05)) }
    }

    override func magnify(with event: NSEvent) { zoom(Float(event.magnification)) }
    private func zoom(_ amount: Float) { session?.edit { $0.distance *= exp(-amount) } }

    /// A click focuses the lens on what is under the pointer.
    override func mouseUp(with event: NSEvent) {
        guard !dragged, let session, let renderer = session.renderer else { return }
        let p = convert(event.locationInWindow, from: nil)
        let x = Float((p.x - picture.midX) / (picture.width / 2)), y = Float((p.y - (bounds.height - picture.midY)) / (picture.height / 2))
        if let d = renderer.distance(session.pose.camera, at: SIMD2(x, y), aspect: Float(picture.width / picture.height), radius: 0.08) {
            session.focus(Double(d))
        }
    }
}

/// Composition help drawn over the picture. Never exported.
private struct GuideLines: View {
    let guide: CinemaGuide
    let portrait: Bool
    var body: some View {
        Canvas { g, size in
            let p = lines(size)
            g.stroke(p, with: .color(.black.opacity(0.35)), lineWidth: 2.5)
            g.stroke(p, with: .color(.white.opacity(0.65)), lineWidth: 1)
        }
    }

    private func lines(_ size: CGSize) -> Path {
        var p = Path()
        func line(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) {
            p.move(to: CGPoint(x: x0 * size.width, y: y0 * size.height)); p.addLine(to: CGPoint(x: x1 * size.width, y: y1 * size.height))
        }
        switch guide {
        case .none: break
        case .thirds: for k in [CGFloat(1) / 3, CGFloat(2) / 3] { line(k, 0, k, 1); line(0, k, 1, k) }
        case .centre: line(0.5, 0, 0.5, 1); line(0, 0.5, 1, 0.5)
        case .safe:
            // Upright: roughly what the buttons and captions of social apps leave clear. Level: the usual 5 % margin.
            let left: CGFloat = portrait ? 0.06 : 0.05, top: CGFloat = portrait ? 0.14 : 0.05
            let right: CGFloat = portrait ? 0.14 : 0.05, bottom: CGFloat = portrait ? 0.2 : 0.05
            let box = CGRect(x: left * size.width, y: top * size.height, width: (1 - left - right) * size.width, height: (1 - top - bottom) * size.height)
            p.addRoundedRect(in: box, cornerSize: CGSize(width: 6, height: 6))
        }
        return p
    }
}
