import Foundation
import Metal
import MetalPerformanceShaders
import simd

/// Draws a point cloud as film: square points of mixed size, surfaces breaking into loose drifting
/// points, lens blur, glow and a graded finish. Used live in the window and for video export.
final class CloudRenderer: @unchecked Sendable {
    struct Vertex { var x, y, z: Float; var color: SIMD4<UInt8> }

    private struct Uniforms {
        var view: simd_float4x4
        var eye: SIMD4<Float>          // w = time
        var lens: SIMD4<Float>         // focus, blur in pixels, biggest blur, pixels per unit at distance 1
        var points: SIMD4<Float>       // size, variation, scatter, drift
        var extra: SIMD4<Float>        // breakup, sweep strength, sweep position, sweep width
        var anchor: SIMD4<Float>       // where floating points gather; w = exposure multiplier
        var grade: SIMD4<Float>        // contrast, saturation, warmth, grain
        var frame: SIMD4<Float>        // width, height, share of points that float free, glow
        var region: SIMD4<Float>       // the picture inside the view: centre offset, width, height, in pixels
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let solid, soft, lens, finish: MTLRenderPipelineState
    private let bright: MTLComputePipelineState
    private let depthState: MTLDepthStencilState

    private var vertices: MTLBuffer?
    private(set) var count = 0
    private var spacing: Float = 0.01
    private var sample: [SIMD3<Float>] = []        // for autofocus and picking
    private(set) var home = CloudCamera()
    /// Distance from the middle within which most points lie.
    private(set) var reach: Float = 5
    private var range: SIMD2<Float> = SIMD2(1, 20)

    private struct Targets { var size: SIMD2<Int>; var color, depth, linear, blurred: MTLTexture; var glow, scratch: [MTLTexture] }
    private var targets: Targets?
    private var smoothFocus: Float?
    private var lastTime: Float = 0

    init(outputFormat: MTLPixelFormat = .bgra8Unorm) throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw PipelineError("The cinematic view needs a Mac with Metal support.") }
        device = d; queue = q
        let lib = try d.makeLibrary(source: Self.source, options: nil)
        func pipeline(_ v: String, _ f: String, _ formats: [MTLPixelFormat], depth: Bool = false, blend: Bool = false) throws -> MTLRenderPipelineState {
            let p = MTLRenderPipelineDescriptor()
            p.vertexFunction = lib.makeFunction(name: v); p.fragmentFunction = lib.makeFunction(name: f)
            for (i, x) in formats.enumerated() { p.colorAttachments[i].pixelFormat = x }
            if depth { p.depthAttachmentPixelFormat = .depth32Float }
            if blend, let a = p.colorAttachments[0] {
                a.isBlendingEnabled = true
                a.sourceRGBBlendFactor = .one; a.destinationRGBBlendFactor = .oneMinusSourceAlpha
                a.sourceAlphaBlendFactor = .one; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try d.makeRenderPipelineState(descriptor: p)
        }
        solid = try pipeline("solidVertex", "solidFragment", [.rgba16Float, .r32Float], depth: true)
        soft = try pipeline("softVertex", "softFragment", [.rgba16Float], blend: true)
        lens = try pipeline("screenVertex", "lensFragment", [.rgba16Float])
        finish = try pipeline("screenVertex", "finishFragment", [outputFormat])
        bright = try d.makeComputePipelineState(function: lib.makeFunction(name: "brightPass")!)
        let s = MTLDepthStencilDescriptor()
        s.depthCompareFunction = .less; s.isDepthWriteEnabled = true
        depthState = d.makeDepthStencilState(descriptor: s)!
    }

    // MARK: Content

    /// Packs a cloud for drawing. Safe to call off the main thread.
    static func pack(_ cloud: DenseCloud, edit: CloudEdit, frame: CloudFrame, limit: Int = 4_000_000) -> [Vertex] {
        let keep = cloud.indices(for: edit, rotation: frame.rotation, bounds: CloudBounds(cloud, rotation: frame.rotation))
        let step = max(1, (keep.count + limit - 1) / limit)
        return stride(from: 0, to: keep.count, by: step).map { j in
            let i = Int(keep[j]), p = frame.place(cloud.positions[i]), c = cloud.colors[i]
            return Vertex(x: p.x, y: p.y, z: p.z, color: SIMD4(c.x, c.y, c.z, 255))
        }
    }

    func load(_ v: [Vertex], spacing: Float, home: CloudCamera) {
        count = v.count
        vertices = v.isEmpty ? nil : device.makeBuffer(bytes: v, length: v.count * MemoryLayout<Vertex>.stride)
        self.spacing = spacing
        self.home = home
        sample = stride(from: 0, to: v.count, by: max(1, v.count / 30_000)).map { SIMD3(v[$0].x, v[$0].y, v[$0].z) }
        let d = sample.map { simd_length($0 - home.eye) }.sorted()
        if !d.isEmpty { range = SIMD2(d[d.count / 50], d[d.count * 9 / 10]) }
        let out = sample.map { simd_length($0) }.sorted()
        if !out.isEmpty { reach = out[out.count * 8 / 10] }
        smoothFocus = nil
    }

    /// Uses the points another renderer has already loaded, so a movie can render while the window stays live.
    func share(_ o: CloudRenderer) {
        (vertices, count, spacing, sample, home, range, reach, smoothFocus) = (o.vertices, o.count, o.spacing, o.sample, o.home, o.range, o.reach, nil)
    }

    // MARK: Focus

    /// Distance to what fills the centre of the picture, preferring the nearest solid surface there.
    func automaticFocus(_ cam: CloudCamera, aspect: Float) -> Float {
        // The same share of the picture's short side whichever way the camera is held.
        distance(cam, at: .zero, aspect: aspect, radius: 0.35 * min(1, aspect)) ?? cam.distance
    }

    /// Distance along the view axis at a screen position (-1…1), or nil when nothing is there. `radius` is in half picture heights.
    func distance(_ cam: CloudCamera, at p: SIMD2<Float>, aspect: Float, radius: Float) -> Float? {
        let e = cam.eye, f = cam.forward, r = cam.right, u = cam.up, h = cam.halfHeight(aspect)
        let hits = sample.compactMap { q -> Float? in
            let d = q - e, z = simd_dot(d, f)
            guard z > 0.05 else { return nil }
            let x = simd_dot(d, r) / z / h, y = simd_dot(d, u) / z / h
            return simd_length(SIMD2(x - p.x * aspect, y - p.y)) < radius ? z : nil
        }.sorted()
        return hits.count < 3 ? nil : hits[hits.count / 4]
    }

    // MARK: Drawing

    /// Renders one frame. `time` drives the drifting points and the light, in seconds.
    func draw(to pass: MTLRenderPassDescriptor, width: Int, height: Int, pose: CloudPose, style s: CloudStyle, time: Float,
              region: CGRect? = nil, present: MTLDrawable? = nil, done: (() -> Void)? = nil) {
        guard width > 0, height > 0, let t = prepare(width, height), let cb = queue.makeCommandBuffer() else { done?(); return }
        let camera = pose.camera
        let full = CGRect(x: 0, y: 0, width: width, height: height), pic = region ?? full
        let H = Float(pic.height), aspect = Float(pic.width / max(pic.height, 1)), px = H / 2 / camera.halfHeight(aspect)
        let size0 = max(Float(pic.width), H) * 9 / 16       // blur and glow scale with the long edge, like the lens
        var focus = Float(pose.focus ?? 0)
        if pose.focus == nil {
            // Settles over half a second; a jump in time is a cut.
            let wanted = automaticFocus(camera, aspect: aspect), dt = time - lastTime
            focus = smoothFocus.map { dt >= 0 && dt < 0.5 ? $0 + (wanted - $0) * (1 - exp(-dt / 0.5)) : wanted } ?? wanted
            smoothFocus = focus
        } else { smoothFocus = focus }
        lastTime = time
        // The light travels from in front of the lens to the far end, then rests a moment.
        let phase = (time / 5).truncatingRemainder(dividingBy: 1) * 1.35
        let near = max(0, range.x * 0.4), span = max(range.y - near, 0.1)
        var u = Uniforms(view: camera.view, eye: SIMD4(camera.eye, time),
                         lens: SIMD4(focus, Float(s.blur * s.blur) * size0 * 0.06, size0 * 0.028, px),
                         points: SIMD4(spacing * Float(s.pointSize) * 1.15, Float(s.variation), Float(s.scatter), Float(s.drift)),
                         extra: SIMD4(Float(s.breakup), Float(s.sweep), near + span * phase, span * 0.09),
                         anchor: SIMD4(home.eye + home.forward * home.distance * 0.25, exp2(Float(s.exposure))),
                         grade: SIMD4(Float(s.contrast), Float(s.saturation), Float(s.warmth), Float(s.grain)),
                         frame: SIMD4(Float(width), Float(height), min(0.02, 2200 / Float(max(count, 1))), Float(s.glow)),
                         region: SIMD4(Float(pic.midX - full.midX), Float(full.midY - pic.midY), Float(pic.width), H))
        let size = MemoryLayout<Uniforms>.stride

        // 1. Everything in focus or behind it, solid.
        let p1 = MTLRenderPassDescriptor()
        p1.colorAttachments[0].texture = t.color; p1.colorAttachments[0].loadAction = .clear; p1.colorAttachments[0].storeAction = .store
        p1.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        p1.colorAttachments[1].texture = t.linear; p1.colorAttachments[1].loadAction = .clear; p1.colorAttachments[1].storeAction = .store
        p1.colorAttachments[1].clearColor = MTLClearColor(red: 1e4, green: 0, blue: 0, alpha: 0)
        p1.depthAttachment.texture = t.depth; p1.depthAttachment.loadAction = .clear; p1.depthAttachment.storeAction = .dontCare
        p1.depthAttachment.clearDepth = 1
        if let e = cb.makeRenderCommandEncoder(descriptor: p1) {
            if let v = vertices {
                e.setRenderPipelineState(solid); e.setDepthStencilState(depthState)
                e.setVertexBuffer(v, offset: 0, index: 0); e.setVertexBytes(&u, length: size, index: 1)
                e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count)
            }
            e.endEncoding()
        }
        // 2. Blur what is behind the focus, then lay the soft foreground points over it.
        let p2 = MTLRenderPassDescriptor()
        p2.colorAttachments[0].texture = t.blurred; p2.colorAttachments[0].loadAction = .dontCare; p2.colorAttachments[0].storeAction = .store
        if let e = cb.makeRenderCommandEncoder(descriptor: p2) {
            e.setRenderPipelineState(lens)
            e.setFragmentTexture(t.color, index: 0); e.setFragmentTexture(t.linear, index: 1); e.setFragmentBytes(&u, length: size, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            if let v = vertices, s.blur > 0 {
                e.setRenderPipelineState(soft)
                e.setVertexBuffer(v, offset: 0, index: 0); e.setVertexBytes(&u, length: size, index: 1)
                e.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count)
            }
            e.endEncoding()
        }
        // 3. Glow at three sizes.
        if s.glow > 0 {
            var from = t.blurred
            for (i, g) in t.glow.enumerated() {
                if let e = cb.makeComputeCommandEncoder() {
                    var first: UInt32 = i == 0 ? 1 : 0
                    e.setComputePipelineState(bright)
                    e.setTexture(from, index: 0); e.setTexture(t.scratch[i], index: 1); e.setBytes(&first, length: 4, index: 0)
                    e.dispatchThreads(MTLSize(width: g.width, height: g.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
                    e.endEncoding()
                }
                let blur = MPSImageGaussianBlur(device: device, sigma: max(1, size0 * Float(g.height) / Float(height) * 0.018))
                blur.edgeMode = .clamp
                blur.encode(commandBuffer: cb, sourceTexture: t.scratch[i], destinationTexture: g)
                from = g
            }
        }
        // 4. Grade.
        if let e = cb.makeRenderCommandEncoder(descriptor: pass) {
            e.setRenderPipelineState(finish)
            e.setFragmentTexture(t.blurred, index: 0)
            for (i, g) in t.glow.enumerated() { e.setFragmentTexture(g, index: i + 1) }
            e.setFragmentBytes(&u, length: size, index: 1)
            e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            e.endEncoding()
        }
        if let present { cb.present(present) }
        if let done { cb.addCompletedHandler { _ in done() } }
        cb.commit()
    }

    private func prepare(_ w: Int, _ h: Int) -> Targets? {
        if let t = targets, t.size == SIMD2(w, h) { return t }
        func make(_ f: MTLPixelFormat, _ w: Int, _ h: Int, _ usage: MTLTextureUsage) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: max(1, w), height: max(1, h), mipmapped: false)
            d.usage = usage; d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        let rw: MTLTextureUsage = [.shaderRead, .shaderWrite], rt: MTLTextureUsage = [.renderTarget, .shaderRead]
        let sizes = [4, 8, 16]
        guard let c = make(.rgba16Float, w, h, rt), let d = make(.depth32Float, w, h, .renderTarget),
              let l = make(.r32Float, w, h, rt), let b = make(.rgba16Float, w, h, rt) else { return nil }
        let g = sizes.compactMap { make(.rgba16Float, w / $0, h / $0, rw) }, s = sizes.compactMap { make(.rgba16Float, w / $0, h / $0, rw) }
        guard g.count == 3, s.count == 3 else { return nil }
        targets = Targets(size: SIMD2(w, h), color: c, depth: d, linear: l, blurred: b, glow: g, scratch: s)
        return targets
    }

    // MARK: Shaders

    private static let source = #"""
#include <metal_stdlib>
using namespace metal;

constant float kNear = 0.03;
struct Point { packed_float3 p; uchar4 c; };
struct U { float4x4 view; float4 eye, lens, points, extra, anchor, grade, frame, region; };
struct Out { float4 position [[position]]; float size [[point_size]]; float3 color [[flat]]; float z [[flat]]; float alpha [[flat]]; float2 edge [[flat]]; };

static uint h1(uint x) { x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16; return x; }
static float4 rnd(uint i) { uint a = h1(i + 1), b = h1(a + 0x9e3779b9u), c = h1(b + 0x9e3779b9u), d = h1(c + 0x9e3779b9u); return float4(a >> 8, b >> 8, c >> 8, d >> 8) / 16777216.0; }
static float lattice(int3 p) { return float(h1(uint(p.x) * 73856093u ^ uint(p.y) * 19349663u ^ uint(p.z) * 83492791u) >> 8) / 16777216.0; }
static float noise(float3 p) {
    float3 f = floor(p), t = p - f; t = t * t * (3 - 2 * t); int3 i = int3(f);
    float4 x = mix(float4(lattice(i), lattice(i + int3(0,1,0)), lattice(i + int3(0,0,1)), lattice(i + int3(0,1,1))),
                   float4(lattice(i + int3(1,0,0)), lattice(i + int3(1,1,0)), lattice(i + int3(1,0,1)), lattice(i + int3(1,1,1))), t.x);
    float2 y = mix(x.xz, x.yw, t.y); return mix(y.x, y.y, t.z);
}

struct Moved { float3 p; float size; float3 color; bool gone; };

static Moved place(Point pt, uint id, constant U& u) {
    Moved m; float4 r = rnd(id), q = rnd(id ^ 0x5bd1e995u); float3 p = pt.p; float t = u.eye.w;
    float breakup = u.extra.x, scatter = u.points.z, drift = u.points.w;
    float3 dir = normalize(q.xyz * 2 - 1 + 1e-4);
    // Patches of the surface come apart while others hold together.
    float patch = noise(p * 0.9 + 7) * 0.65 + noise(p * 2.6) * 0.35;
    float loose = smoothstep(0.70 - breakup * 0.55, 0.86 - breakup * 0.5, patch) * step(0.001, breakup);
    m.gone = q.w < loose * 0.72;
    float lift = loose * (0.02 + pow(r.y, 7.0) * 0.55) * (0.25 + scatter) + pow(r.z, 60.0) * scatter * 0.9;
    float3 sway = float3(sin(t * 0.50 + r.x * 40), sin(t * 0.37 + r.y * 40) + 0.3, cos(t * 0.43 + r.z * 40));
    p += dir * lift + sway * drift * lift * 0.45;
    // Points with less to hold on to are bigger; most stay near the point spacing.
    float big = pow(r.w, 14.0) * u.points.y;
    m.size = u.points.x * (0.75 + 0.5 * r.x) * (1 + 5 * big * (0.35 + loose));
    // A few leave the surface altogether and hang between it and the lens.
    if (r.y > 1 - u.frame.z * scatter * (0.5 + scatter)) {
        float along = 0.25 + 0.7 * q.x;
        p = mix(float3(pt.p), u.anchor.xyz + dir * float3(1.6, 1.1, 1.6), along) + sway * drift * 0.25;
        m.size = u.points.x * (1.2 + 9 * pow(q.y, 5.0) * (0.3 + u.points.y)); m.gone = false;
    }
    float3 c = float3(pt.c.rgb) / 255; c = c * c * (c * 0.305306 + 0.682171) + c * 0.012522;      // to linear
    // The light: a shell that grows from the lens outwards and sets some points alight.
    if (u.extra.y > 0) {
        float d = length(p - u.anchor.xyz) - u.extra.z; d += (noise(p * 1.5) - 0.5) * u.extra.w * 2;
        float hit = exp(-d * d / (u.extra.w * u.extra.w)) * u.extra.y;
        c += (c * 3 + float3(0.55, 0.62, 0.72) * (0.15 + 5 * pow(q.y, 10.0))) * hit;
        m.size *= 1 + hit * 0.5 * q.y;
    }
    m.color = c * u.anchor.w; m.p = p;
    return m;
}

static float circle(float z, constant U& u) { return min(u.lens.y * abs(z - u.lens.x) / max(z, 0.02), u.lens.z); }
static float4 clip(float3 v, constant U& u) {
    float z = -v.z, n = kNear;
    float2 shift = u.region.xy * 2 / u.frame.xy * z;
    return float4(v.x * u.lens.w * 2 / u.frame.x + shift.x, v.y * u.lens.w * 2 / u.frame.y + shift.y, z - n, z);
}
constant float4 kNowhere = float4(0, 0, -1, 1);

vertex Out solidVertex(uint id [[vertex_id]], const device Point* pts [[buffer(0)]], constant U& u [[buffer(1)]]) {
    Out o; Moved m = place(pts[id], id, u); float4 v = u.view * float4(m.p, 1); float z = -v.z;
    bool ahead = z < u.lens.x && circle(z, u) > 1.2;
    if (m.gone || z < kNear || ahead) { o.position = kNowhere; o.size = 1; return o; }
    o.position = clip(v.xyz, u); o.size = clamp(m.size * u.lens.w / z, 1.0, 500.0); o.color = m.color; o.z = z; o.alpha = 1;
    return o;
}
struct Solid { float4 color [[color(0)]]; float z [[color(1)]]; };
fragment Solid solidFragment(Out in [[stage_in]]) { return { float4(in.color, 1), in.z }; }

vertex Out softVertex(uint id [[vertex_id]], const device Point* pts [[buffer(0)]], constant U& u [[buffer(1)]]) {
    Out o; Moved m = place(pts[id], id, u); float4 v = u.view * float4(m.p, 1); float z = -v.z, c = circle(z, u);
    if (m.gone || z < kNear * 4 || z >= u.lens.x || c <= 1.2) { o.position = kNowhere; o.size = 1; return o; }
    float a = max(m.size * u.lens.w / z, 1.0) * 0.5;
    o.position = clip(v.xyz, u); o.size = min(2 * (a + c), 500.0); o.color = m.color; o.z = z;
    // A point smaller than its blur spreads the same light over more pixels.
    float keep = min(1.0, a / c); o.alpha = keep * keep * smoothstep(kNear * 4, kNear * 12, z);
    float k = 2 / o.size; o.edge = float2(max(a - c, 0.0), a + c) * k;
    return o;
}
fragment float4 softFragment(Out in [[stage_in]], float2 at [[point_coord]]) {
    float2 d = abs(at * 2 - 1), s = 1 - smoothstep(in.edge.x, max(in.edge.y, in.edge.x + 1e-3), d);
    float a = s.x * s.y * in.alpha; return float4(in.color * a, a);
}

struct Screen { float4 position [[position]]; float2 uv; };
vertex Screen screenVertex(uint i [[vertex_id]]) { float2 p = float2((i << 1) & 2, i & 2); return { float4(p * 2 - 1, 0, 1), float2(p.x, 1 - p.y) }; }
constexpr sampler smooth_(filter::linear, address::clamp_to_edge);
constexpr sampler point_(filter::nearest, address::clamp_to_edge);

/// Blur behind the focus distance: gathers neighbours whose own blur reaches this pixel.
fragment float4 lensFragment(Screen in [[stage_in]], texture2d<float> color [[texture(0)]], texture2d<float> depth [[texture(1)]], constant U& u [[buffer(1)]]) {
    float z = depth.sample(point_, in.uv).r; float3 base = color.sample(point_, in.uv).rgb;
    float c = z > u.lens.x ? circle(z, u) : 0;
    if (c < 0.7) return float4(base, 1);
    float3 sum = base; float w = 1; const int n = 44; float spin = fract(sin(dot(in.position.xy, float2(12.9898, 78.233))) * 43758.5453) * 6.2832;
    for (int i = 1; i <= n; ++i) {
        float r = sqrt(float(i) / n) * c, a = i * 2.39996 + spin; float2 uv = in.uv + float2(cos(a), sin(a)) * r / u.frame.xy;
        float zs = depth.sample(point_, uv).r; float cs = zs > u.lens.x ? circle(zs, u) : 0;
        float k = saturate(cs - r + 1) + 0.0001; float3 s = color.sample(point_, uv).rgb;
        k *= 1 + min(4.0, dot(s, float3(0.33))) * 2;                                  // highlights dominate, as in a real lens
        sum += s * k; w += k;
    }
    return float4(sum / w, 1);
}

kernel void brightPass(texture2d<float> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]], constant uint& first [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    float2 s = float2(dst.get_width(), dst.get_height()), uv = (float2(id) + 0.5) / s, o = 0.25 / s;
    float3 c = (src.sample(smooth_, uv + o).rgb + src.sample(smooth_, uv - o).rgb + src.sample(smooth_, uv + float2(o.x, -o.y)).rgb + src.sample(smooth_, uv + float2(-o.x, o.y)).rgb) * 0.25;
    if (first) { float l = max(c.r, max(c.g, c.b)); c *= smoothstep(0.18, 0.9, l); c = min(c, 12.0); }
    dst.write(float4(c, 1), id);
}

fragment float4 finishFragment(Screen in [[stage_in]], texture2d<float> image [[texture(0)]], texture2d<float> g1 [[texture(1)]], texture2d<float> g2 [[texture(2)]], texture2d<float> g3 [[texture(3)]], constant U& u [[buffer(1)]]) {
    float2 uv = in.uv, off = (uv - 0.5 - float2(u.region.x, -u.region.y) / u.frame.xy) * u.frame.xy / u.region.zw;
    float grain = u.grade.w, k = min(dot(off, off), 0.7);
    float3 c = image.sample(smooth_, uv).rgb;
    c.r = mix(c.r, image.sample(smooth_, uv + off * k * 0.010).r, step(0.001, grain));   // slight lens fringing at the edges
    c.b = mix(c.b, image.sample(smooth_, uv - off * k * 0.010).b, step(0.001, grain));
    if (u.frame.w > 0) c += (g1.sample(smooth_, uv).rgb * 0.5 + g2.sample(smooth_, uv).rgb * 0.5 + g3.sample(smooth_, uv).rgb * 0.6) * u.frame.w;
    bool plain = u.grade.x < 0.15 && u.frame.w == 0;
    if (!plain) c = c * (2.51 * c + 0.03) / (c * (2.43 * c + 0.59) + 0.14) * 1.12;        // film shoulder
    float l = dot(c, float3(0.2126, 0.7152, 0.0722));
    c = max(0.0, mix(float3(l), c, 1 + u.grade.y * 0.7));
    float warm = u.grade.z; float3 hi = float3(1 + 0.22 * warm, 1 + 0.02 * abs(warm), 1 - 0.28 * warm), lo = float3(1 - 0.05 * abs(warm), 1 + 0.05 * abs(warm), 1 + 0.12 * abs(warm));
    c *= mix(lo, hi, smoothstep(0.02, 0.5, l));
    c = pow(saturate(c), 1 / 2.2);
    c = mix(c, c * c * (3 - 2 * c), u.grade.x);
    c *= 1 - k * 0.9 * min(1.0, u.grade.x * 1.6);                                          // vignette
    float n = fract(sin(dot(floor(in.position.xy) + fract(u.eye.w * 7.13) * 91.7, float2(12.9898, 78.233))) * 43758.5453) - 0.5;
    return float4(saturate(c + n * grain * 0.10 * (1 - l * 0.6)), 1);
}
"""#
}
