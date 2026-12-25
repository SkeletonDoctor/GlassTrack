/// Metal kernels for dense reconstruction: PatchMatch multi-view stereo with a plane per pixel
/// (weighted NCC, checkerboard propagation, geometric consistency), then depth-map fusion.
/// Compiled at run time because the command line toolchain has no Metal compiler.
enum DenseShaders {
    static let source = #"""
#include <metal_stdlib>
using namespace metal;

struct View { float4 r0, r1, r2; float4 K; float4 range; };   // r* = rows of [R|t], world -> camera

struct UndistortArgs { float4 K, srcK, dist; float2 srcSize; float lod; uint slice; uint hasMask; };

struct StereoArgs {
    uint ref, count, best, iteration, phase, geometric, seed; float minTexture;
    uint sources[16];
};

struct FuseArgs {
    uint ref, count, minViews, trimRims;
    float maxCost, maxDepthError, maxPixelError, minNormalDot;
    uint sources[16];
};

struct Fused { packed_float3 position; uint color; packed_half3 normal; ushort views; };

constexpr sampler linearClamp(coord::pixel, filter::linear, address::clamp_to_edge);
constexpr sampler mipClamp(coord::normalized, filter::linear, mip_filter::linear, address::clamp_to_edge);

// MARK: Lens correction

kernel void undistort(texture2d<float> src [[texture(0)]], texture2d<float> mask [[texture(1)]],
                      texture2d_array<float, access::write> gray [[texture(2)]],
                      texture2d_array<float, access::write> color [[texture(3)]],
                      constant UndistortArgs& a [[buffer(0)]], uint2 id [[thread_position_in_grid]]) {
    float2 n = (float2(id) + 0.5 - a.K.zw) / a.K.xy;
    float r2 = dot(n, n), radial = 1 + a.dist.x * r2 + a.dist.y * r2 * r2;
    float2 d = n * radial + float2(2 * a.dist.z * n.x * n.y + a.dist.w * (r2 + 2 * n.x * n.x),
                                   2 * a.dist.w * n.x * n.y + a.dist.z * (r2 + 2 * n.y * n.y));
    float2 uv = (d * a.srcK.xy + a.srcK.zw) / a.srcSize;
    bool ok = all(uv > 0.001) && all(uv < 0.999);
    float4 c = ok ? src.sample(mipClamp, uv, level(a.lod)) : float4(0);
    if (ok && a.hasMask && mask.sample(mipClamp, uv).r < 0.5) ok = false;
    gray.write(float4(dot(c.rgb, float3(0.299, 0.587, 0.114)), ok ? 1 : 0, 0, 0), id, a.slice);
    color.write(float4(c.rgb, 1), id, a.slice);
}

// MARK: Geometry

static float3 toCamera(constant View& v, float3 p) {
    float4 h = float4(p, 1);
    return float3(dot(v.r0, h), dot(v.r1, h), dot(v.r2, h));
}
static float3 toWorld(constant View& v, float3 c) {
    c -= float3(v.r0.w, v.r1.w, v.r2.w);
    return v.r0.xyz * c.x + v.r1.xyz * c.y + v.r2.xyz * c.z;
}
static float3 rotateToWorld(constant View& v, float3 n) { return v.r0.xyz * n.x + v.r1.xyz * n.y + v.r2.xyz * n.z; }
static float3 ray(constant View& v, float2 px) { return float3((px - v.K.zw) / v.K.xy, 1); }
static float2 project(constant View& v, float3 c) { return c.xy / c.z * v.K.xy + v.K.zw; }

static uint nextRandom(thread uint& s) { s ^= s << 13; s ^= s >> 17; s ^= s << 5; return s; }
static float uniform01(thread uint& s) { return float(nextRandom(s) >> 8) / 16777216.0; }
static uint seedFor(uint2 p, uint k) {
    uint h = p.x * 73856093u ^ p.y * 19349663u ^ k * 83492791u;
    h ^= h >> 16; h *= 0x85ebca6bu; h ^= h >> 13; h *= 0xc2b2ae35u; h ^= h >> 16;
    return h | 1u;
}
static float3 randomNormal(thread uint& s, float3 r) {
    float z = uniform01(s) * 2 - 1, a = uniform01(s) * 2 * M_PI_F, q = sqrt(max(0.0, 1 - z * z));
    float3 n = float3(q * cos(a), q * sin(a), z);
    return dot(n, r) > 0 ? -n : n;                 // face the camera
}

// MARK: Matching cost

constant int kHalf = 5, kStep = 2, kSamples = 36;

struct Patch { float value[kSamples]; float weight[kSamples]; float mean, variance, total; bool ok; };

static Patch referencePatch(texture2d_array<float> gray, uint ref, float2 c, float minTexture) {
    Patch p; float centre = gray.sample(linearClamp, c, ref).r;
    float sw = 0, sv = 0, svv = 0, iv = 0, ivv = 0, fn = 0, fv = 0, fvv = 0; int k = 0;
    for (int y = -kHalf; y <= kHalf; y += kStep) for (int x = -kHalf; x <= kHalf; x += kStep, ++k) {
        float2 g = gray.sample(linearClamp, c + float2(x, y), ref).rg;
        float w = exp(-abs(g.r - centre) / 0.12 - length(float2(x, y)) / 7.0) * step(0.99, g.g);
        if (max(abs(x), abs(y)) <= 3) { iv += g.r / 16; ivv += g.r * g.r / 16; }
        if (abs(g.r - centre) < 0.04) { ++fn; fv += g.r; fvv += g.r * g.r; }
        p.value[k] = g.r; p.weight[k] = w; sw += w; sv += w * g.r; svv += w * g.r * g.r;
    }
    p.total = max(sw, 1e-6); p.mean = sv / p.total; p.variance = svv / p.total - p.mean * p.mean;
    // Flat pixels beside an edge (sky along a ridge) would otherwise borrow the edge's depth.
    bool flat = fn >= 17 && fvv / fn - (fv / fn) * (fv / fn) < minTexture;
    p.ok = ivv - iv * iv >= minTexture && !flat && gray.sample(linearClamp, c, ref).g > 0.99 && p.variance > 6e-6;
    return p;
}

static float viewCost(texture2d_array<float> gray, texture2d_array<float> depths, constant View* views,
                      constant StereoArgs& a, thread const Patch& p, uint src, float2 px, float3 n, float d) {
    constant View& R = views[a.ref]; constant View& S = views[src];
    float3 r = ray(R, px); float plane = d * dot(n, r);
    if (plane > -1e-7) return 2;
    // Relative pose reference -> source, then the plane's homography applied to pixel steps.
    float3 a0 = R.r0.xyz, a1 = R.r1.xyz, a2 = R.r2.xyz;
    float3 rt = float3(R.r0.w, R.r1.w, R.r2.w);
    float3x3 M;                                     // columns: S.R * (R.R)^T
    M[0] = float3(dot(S.r0.xyz, a0), dot(S.r1.xyz, a0), dot(S.r2.xyz, a0));
    M[1] = float3(dot(S.r0.xyz, a1), dot(S.r1.xyz, a1), dot(S.r2.xyz, a1));
    M[2] = float3(dot(S.r0.xyz, a2), dot(S.r1.xyz, a2), dot(S.r2.xyz, a2));
    float3 t = float3(S.r0.w, S.r1.w, S.r2.w) - M * rt;
    float3 k = n / plane;
    float3 v0 = M * r + t * dot(k, r);
    float3 vx = (M[0] + t * k.x) / R.K.x, vy = (M[1] + t * k.y) / R.K.y;
    if (v0.z <= 1e-6) return 2;
    float2 size = float2(gray.get_width(), gray.get_height());
    float2 centre = project(S, v0);
    if (any(centre < 1) || any(centre > size - 1)) return 2;

    float sw = 0, sv = 0, svv = 0, srv = 0; int i = 0;
    for (int y = -kHalf; y <= kHalf; y += kStep) for (int x = -kHalf; x <= kHalf; x += kStep, ++i) {
        float w = p.weight[i];
        if (w < 0.004) continue;
        float3 v = v0 + vx * x + vy * y;
        if (v.z <= 1e-6) return 2;
        float2 g = gray.sample(linearClamp, project(S, v), src).rg;
        w *= g.g;
        sw += w; sv += w * g.r; svv += w * g.r * g.r; srv += w * g.r * p.value[i];
    }
    if (sw < p.total * 0.6) return 2;
    float ms = sv / sw, vs = svv / sw - ms * ms;
    if (vs < 4e-6) return 2;
    float cost = clamp(1 - (srv / sw - ms * p.mean) / sqrt(vs * p.variance), 0.0, 2.0);

    if (a.geometric) {
        float3 X = toWorld(R, r * d);
        float2 q = project(S, toCamera(S, X));
        float ds = depths.read(uint2(clamp(q, float2(0), size - 1)), src).r;
        float gap = 3;
        if (ds > 0) {
            float3 back = toCamera(R, toWorld(S, ray(S, floor(q) + 0.5) * ds));
            // Compare depths as well as pixels: the source sample sits up to half a pixel away.
            if (back.z > 0) gap = min(3.0, max(0.0, length(project(R, back) - px) - 0.5) + abs(back.z - d) / d * 100);
        }
        cost += 0.08 * gap;
    }
    return cost;
}

static float planeCost(texture2d_array<float> gray, texture2d_array<float> depths, constant View* views,
                       constant StereoArgs& a, thread const Patch& p, float2 px, float3 n, float d) {
    constant View& R = views[a.ref];
    if (!(d > R.range.x && d < R.range.y)) return 3;
    float best[16]; uint m = 0;
    for (uint s = 0; s < a.count; ++s) {
        float c = viewCost(gray, depths, views, a, p, a.sources[s], px, n, d);
        uint k = min(m, a.best);                     // keep the lowest `best` costs, sorted
        if (k == a.best && c >= best[k - 1]) continue;
        if (k == a.best) --k; else ++m;
        while (k > 0 && best[k - 1] > c) { best[k] = best[k - 1]; --k; }
        best[k] = c;
    }
    float sum = 0; for (uint k = 0; k < m; ++k) sum += best[k];
    return m ? sum / m : 3;
}

// MARK: PatchMatch

kernel void initialise(texture2d_array<float> gray [[texture(0)]], texture2d_array<float> depths [[texture(1)]],
                       texture2d_array<float> normals [[texture(2)]],
                       constant View* views [[buffer(0)]], constant StereoArgs& a [[buffer(1)]],
                       device float4* planes [[buffer(2)]], device float* costs [[buffer(3)]],
                       uint2 id [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    constant View& R = views[a.ref];
    float2 px = float2(id) + 0.5; uint i = id.y * size.x + id.x;
    uint s = seedFor(id, a.seed);
    float3 n; float d;
    if (a.geometric) {                               // warm start from the first pass
        d = depths.read(id, a.ref).r;
        float3 w = normals.read(id, a.ref).xyz;
        n = normalize(float3(dot(R.r0.xyz, w), dot(R.r1.xyz, w), dot(R.r2.xyz, w)));
        if (!(d > 0) || dot(n, ray(R, px)) > -1e-3) { d = 0.5 * (R.range.x + R.range.y); n = float3(0, 0, -1); }
    } else {
        d = 1 / mix(1 / R.range.y, 1 / R.range.x, uniform01(s));
        n = randomNormal(s, ray(R, px));
    }
    Patch p = referencePatch(gray, a.ref, px, a.minTexture);
    planes[i] = float4(n, d);
    costs[i] = p.ok ? planeCost(gray, depths, views, a, p, px, n, d) : 4;
}

kernel void propagate(texture2d_array<float> gray [[texture(0)]], texture2d_array<float> depths [[texture(1)]],
                      constant View* views [[buffer(0)]], constant StereoArgs& a [[buffer(1)]],
                      device float4* planes [[buffer(2)]], device float* costs [[buffer(3)]],
                      uint2 half_id [[thread_position_in_grid]]) {
    int W = gray.get_width(), H = gray.get_height();
    uint2 id = uint2(half_id.x * 2 + ((half_id.y + a.phase) & 1), half_id.y);
    if (int(id.x) >= W) return;
    uint i = id.y * W + id.x;
    float cost = costs[i];
    if (cost >= 4) return;                           // no texture or masked out
    constant View& R = views[a.ref];
    float2 px = float2(id) + 0.5; float3 r = ray(R, px);
    Patch p = referencePatch(gray, a.ref, px, a.minTexture);
    float4 plane = planes[i];

    // Neighbours of the other colour: the closest one and the best of a longer arm, per direction.
    const int2 dirs[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
    for (int k = 0; k < 8; ++k) {
        int2 dir = dirs[k & 3]; int pick = -1; float low = 4;
        int from = k < 4 ? 1 : 3, to = k < 4 ? 1 : 21;
        for (int step = from; step <= to; step += 2) {
            int2 q = int2(id) + dir * step;
            if (q.x < 0 || q.y < 0 || q.x >= W || q.y >= H) break;
            int j = q.y * W + q.x; float c = costs[j];
            if (c < low) { low = c; pick = j; }
        }
        if (pick < 0) continue;
        float4 cand = planes[pick];
        float3 rq = ray(R, float2(pick % W, pick / W) + 0.5);
        float denom = dot(cand.xyz, r);
        if (denom > -1e-4) continue;
        float d = cand.w * dot(cand.xyz, rq) / denom;
        float c = planeCost(gray, depths, views, a, p, px, cand.xyz, d);
        if (c < cost) { cost = c; plane = float4(cand.xyz, d); }
    }

    // Refinement: shrinking random steps around the current plane, plus one fresh guess early on.
    uint s = seedFor(id, a.seed + a.iteration * 31 + 7);
    float scale = exp2(-float(a.iteration));
    for (int k = 0; k < 4; ++k) {
        float span = scale * (k == 3 ? 0.02 : 0.25);
        float inv = 1 / plane.w * (1 + (uniform01(s) * 2 - 1) * span);
        float3 n = normalize(plane.xyz + randomNormal(s, r) * uniform01(s) * (k == 3 ? 0.15 : 0.9) * max(scale, 0.15));
        float d = 1 / inv;
        if (k == 0) n = plane.xyz;
        if (k == 1) d = plane.w;
        if (k == 2 && a.iteration < 3 && !a.geometric) {
            d = 1 / mix(1 / R.range.y, 1 / R.range.x, uniform01(s)); n = randomNormal(s, r);
        }
        if (dot(n, r) > -0.05) continue;
        float c = planeCost(gray, depths, views, a, p, px, n, d);
        if (c < cost) { cost = c; plane = float4(n, d); }
    }
    planes[i] = plane; costs[i] = cost;
}

kernel void store(texture2d_array<float, access::write> depths [[texture(0)]],
                  texture2d_array<float, access::write> normals [[texture(1)]],
                  constant View* views [[buffer(0)]], constant StereoArgs& a [[buffer(1)]],
                  device const float4* planes [[buffer(2)]], device const float* costs [[buffer(3)]],
                  uint2 id [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint i = id.y * size.x + id.x; float4 p = planes[i];
    bool ok = costs[i] < 2;
    depths.write(float4(ok ? p.w : 0), id, a.ref);
    normals.write(float4(rotateToWorld(views[a.ref], p.xyz), ok ? saturate(costs[i] * 0.5) : 1), id, a.ref);
}

// MARK: Fusion

/// Matching windows straddle outlines, so a strip of sky beside an edge is given the edge's depth.
/// Such a pixel looks like the skipped, uniform area right next to it.
static bool isRim(texture2d_array<float> depths, texture2d_array<float> color, uint2 id, uint layer) {
    int2 size = int2(depths.get_width(), depths.get_height()); float3 own = color.read(id, layer).rgb;
    const int2 way[8] = { int2(1,0), int2(-1,0), int2(0,1), int2(0,-1), int2(1,1), int2(-1,1), int2(1,-1), int2(-1,-1) };
    for (int k = 0; k < 8; ++k) for (int r = 3; r <= 9; r += 3) {
        int2 a = int2(id) + way[k] * r, b = a + way[k] * 3;
        if (any(b < 0) || any(b >= size)) break;
        if (depths.read(uint2(a), layer).r > 0 || depths.read(uint2(b), layer).r > 0) continue;
        float3 ca = color.read(uint2(a), layer).rgb, cb = color.read(uint2(b), layer).rgb;
        if (length(ca - cb) < 0.04 && length(ca - own) < 0.03 + 0.3 * length(ca)) return true;
    }
    return false;
}

kernel void fuse(texture2d_array<float> depths [[texture(0)]], texture2d_array<float> normals [[texture(1)]],
                 texture2d_array<float> color [[texture(2)]],
                 constant View* views [[buffer(0)]], constant FuseArgs& a [[buffer(1)]],
                 device uchar* used [[buffer(2)]], device Fused* out [[buffer(3)]],
                 uint2 id [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint i = id.y * size.x + id.x; ulong layer = ulong(size.x) * size.y;
    out[i].views = 0;
    if (used[layer * a.ref + i]) return;
    float d = depths.read(id, a.ref).r; float4 nc = normals.read(id, a.ref);
    if (!(d > 0) || nc.a * 2 > a.maxCost) return;
    if (a.trimRims && isRim(depths, color, id, a.ref)) return;
    constant View& R = views[a.ref];
    float2 px = float2(id) + 0.5;
    float3 X = toWorld(R, ray(R, px) * d), n = normalize(nc.xyz);
    float3 sumX = X, sumN = n, sumC = color.read(id, a.ref).rgb; uint views_ = 1;
    ulong seen[16]; uint marks = 0;
    for (uint s = 0; s < a.count; ++s) {
        uint src = a.sources[s]; constant View& S = views[src];
        float3 c = toCamera(S, X);
        if (c.z <= 0) continue;
        float2 q = project(S, c);
        if (any(q < 0) || any(q >= float2(size))) continue;
        uint2 qi = uint2(q); float ds = depths.read(qi, src).r;
        if (!(ds > 0) || abs(ds - c.z) / c.z > a.maxDepthError) continue;
        float4 ns = normals.read(qi, src);
        if (dot(normalize(ns.xyz), n) < a.minNormalDot) continue;
        float3 Y = toWorld(S, ray(S, float2(qi) + 0.5) * ds);
        if (length(project(R, toCamera(R, Y)) - px) > a.maxPixelError) continue;
        if (a.trimRims && isRim(depths, color, qi, src)) continue;
        // Move along the reference ray only, so averaging doesn't slide points sideways.
        sumX += toWorld(R, ray(R, px) * toCamera(R, Y).z);
        sumN += ns.xyz; sumC += color.read(qi, src).rgb;
        seen[marks++] = layer * src + qi.y * size.x + qi.x; ++views_;
    }
    if (views_ < a.minViews) return;
    for (uint k = 0; k < marks; ++k) used[seen[k]] = 1;
    out[i].position = sumX / views_;
    out[i].normal = packed_half3(half3(normalize(sumN)));
    out[i].color = pack_float_to_unorm4x8(float4(sumC / views_, 1));
    out[i].views = views_;
}

/// Colour-coded depth map of the frame being worked on, for the live preview.
kernel void preview(device const float4* planes [[buffer(0)]], device const float* costs [[buffer(1)]],
                    constant float4& range [[buffer(2)]], device uchar4* out [[buffer(3)]],
                    uint2 id [[thread_position_in_grid]], uint2 size [[threads_per_grid]]) {
    uint i = id.y * size.x + id.x;
    float t = saturate((1 / planes[i].w - 1 / range.w) / (1 / range.z - 1 / range.w));
    float3 far = float3(0.09, 0.10, 0.20), mid = float3(0.72, 0.24, 0.32), near = float3(1.0, 0.82, 0.45);
    float3 c = t < 0.5 ? mix(far, mid, t * 2) : mix(mid, near, t * 2 - 1);
    out[i] = uchar4(uchar3((costs[i] < 0.7 ? c : c * 0.25) * 255), 255);
}
"""#
}
