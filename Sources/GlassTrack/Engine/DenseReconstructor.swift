import CoreGraphics
import Foundation
import ImageIO
import Metal
import simd

/// Builds a dense point cloud from a solved COLMAP model on the GPU: a depth map per frame
/// (PatchMatch stereo), then fusion of the depths that several frames agree on.
final class DenseReconstructor: @unchecked Sendable {
    struct Options {
        var maxEdge = 960
        var iterations = 5
        var sourceCount = 8
        var minViews = 3
        var maxCost: Float = 0.45
        var maxDepthError: Float = 0.01
        var maxPixelError: Float = 2
        var minNormalDot: Float = 0.8
        var geometric = true
        var minTexture: Float = 0            // variance a pixel's surroundings need; drops sky and its edges
        var maxPoints = 2_000_000
        var spacing: Float = 1               // multiple of the automatic spacing
        var farLimit: Float?                 // multiple of the median depth; nil = keep all
        var minNeighbours = 10               // 0 = no stray-point removal
        var maxFrames = 0                    // 0 = as many as memory allows
        var masksDir: URL?
    }

    struct Update { var fraction: Double; var detail: String; var preview: CGImage? }

    // Mirrors of the Metal structs.
    private struct View { var r0, r1, r2, K, range: SIMD4<Float> }
    private struct UndistortArgs { var K, srcK, dist: SIMD4<Float>; var srcSize: SIMD2<Float>; var lod: Float; var slice, hasMask: UInt32 }
    private typealias Sources = (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
                                 UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)
    private struct StereoArgs { var ref, count, best, iteration, phase, geometric, seed: UInt32; var minTexture: Float; var sources: Sources }
    private struct FuseArgs { var ref, count, minViews, trimRims: UInt32; var maxCost, maxDepthError, maxPixelError, minNormalDot: Float; var sources: Sources }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipelines: [String: MTLComputePipelineState] = [:]

    init() throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else {
            throw PipelineError("Dense point clouds need a Mac with Metal support.")
        }
        device = d; queue = q
        let library = try d.makeLibrary(source: DenseShaders.source, options: nil)
        for name in ["undistort", "initialise", "propagate", "store", "fuse", "preview"] {
            pipelines[name] = try d.makeComputePipelineState(function: library.makeFunction(name: name)!)
        }
    }

    // MARK: Run

    func run(scene: ColmapScene, imagesDir: URL, options o: Options,
             log: @escaping (String) -> Void, progress: @escaping (Update) -> Void) async throws -> DenseCloud {
        guard scene.images.count >= 3, !scene.points.isEmpty else {
            throw PipelineError("Too few frames solved to build a point cloud.")
        }
        // Working size, the same for every frame.
        let biggest = scene.cameras.values.max { max($0.width, $0.height) < max($1.width, $1.height) }!
        let shrink = min(1, Double(o.maxEdge) / Double(max(biggest.width, biggest.height)))
        let W = max(64, Int((Double(biggest.width) * shrink / 2).rounded()) * 2)
        let H = max(64, Int((Double(biggest.height) * shrink / 2).rounded()) * 2)

        // Frames: evenly spaced, as many as fit in memory.
        let perFrame = W * H * 15
        let budget = Int(Double(device.recommendedMaxWorkingSetSize) * 0.4)
        var limit = min(2048, max(8, budget / perFrame))
        if o.maxFrames > 0 { limit = min(limit, max(3, o.maxFrames)) }
        var frames = scene.images.filter { scene.cameras[$0.camera] != nil }
        if frames.count > limit {
            let all = frames
            frames = (0..<limit).map { all[$0 * all.count / limit] }
            log("Using \(limit) of \(all.count) solved frames, evenly spaced.")
        }
        let n = frames.count
        log("Depth maps: \(n) frames at \(W)×\(H), \(min(o.sourceCount, 16)) neighbours each.")

        let (sources, ranges) = Self.chooseViews(scene, frames, count: min(o.sourceCount, 16), farLimit: o.farLimit)
        var fits: [(scale: Float, cam: ColmapScene.Camera)] = []
        let views: [View] = frames.enumerated().map { i, f in
            let cam = scene.cameras[f.camera]!, r = f.rotation, t = f.translation
            let s = min(Float(W) / Float(cam.width), Float(H) / Float(cam.height)); fits.append((s, cam))
            let k = cam.pinhole
            func row(_ j: Int) -> SIMD4<Float> { SIMD4(r[0][j], r[1][j], r[2][j], t[j]) }
            return View(r0: row(0), r1: row(1), r2: row(2), K: SIMD4(k.x * s, k.y * s, Float(W) / 2, Float(H) / 2),
                        range: SIMD4(ranges[i].x, ranges[i].y, ranges[i].x, ranges[i].y))
        }

        let gray = try texture(.rg8Unorm, W, H, n), color = try texture(.rgba8Unorm, W, H, n)
        let depth = try texture(.r32Float, W, H, n), normal = try texture(.rgba8Snorm, W, H, n)
        let viewBuffer = device.makeBuffer(bytes: views, length: MemoryLayout<View>.stride * n)!
        let planes = try buffer(W * H * 16, .storageModePrivate), costs = try buffer(W * H * 4, .storageModePrivate)

        // 1. Load and straighten the frames, decoding a few at a time.
        let lanes = 4
        for start in stride(from: 0, to: n, by: lanes) {
            try Task.checkCancellation()
            let group = start..<min(n, start + lanes)
            let loaded = await withTaskGroup(of: (Int, CGImage?, CGImage?).self) { g in
                for i in group {
                    let url = imagesDir.appendingPathComponent(frames[i].name), cam = fits[i].cam
                    let maskURL = o.masksDir?.appendingPathComponent(frames[i].name + ".png")
                    g.addTask { (i, Self.decode(url, cam.width, cam.height), maskURL.flatMap { Self.decode($0, cam.width, cam.height) }) }
                }
                var out: [(Int, CGImage?, CGImage?)] = []
                for await r in g { out.append(r) }
                return out
            }
            for (i, image, mask) in loaded {
                guard let image else { throw PipelineError("Couldn't read frame \(frames[i].name).") }
                let src = try upload(image), m = try mask.map(upload)
                let cam = fits[i].cam, sx = Float(image.width) / Float(cam.width), sy = Float(image.height) / Float(cam.height)
                var a = UndistortArgs(K: views[i].K, srcK: cam.pinhole * SIMD4(sx, sy, sx, sy), dist: cam.distortion,
                                      srcSize: SIMD2(Float(image.width), Float(image.height)),
                                      lod: max(0, log2(sx / fits[i].scale)), slice: UInt32(i), hasMask: m == nil ? 0 : 1)
                try await submit { cb in
                    let blit = cb.makeBlitCommandEncoder()!
                    for t in [src, m].compactMap({ $0 }) where t.mipmapLevelCount > 1 { blit.generateMipmaps(for: t) }
                    blit.endEncoding()
                    self.encode(cb, "undistort", W, H) { e in
                        e.setTexture(src, index: 0); e.setTexture(m ?? src, index: 1); e.setTexture(gray, index: 2); e.setTexture(color, index: 3)
                        e.setBytes(&a, length: MemoryLayout<UndistortArgs>.stride, index: 0)
                    }
                }
            }
            progress(Update(fraction: 0.05 * Double(group.upperBound) / Double(n), detail: "Loading frame \(group.upperBound) of \(n)"))
        }

        // 2. Depth maps, then a second pass that also rewards agreement between frames.
        let passes = o.geometric ? 2 : 1
        let pixels = try buffer(W * H * 4, .storageModeShared)
        var lastPreview = Date.distantPast
        for pass in 0..<passes {
            for i in 0..<n where !sources[i].isEmpty {
                try Task.checkCancellation()
                var args = StereoArgs(ref: UInt32(i), count: UInt32(sources[i].count), best: UInt32(max(2, (sources[i].count * 2 + 2) / 5)),
                                      iteration: 0, phase: 0, geometric: UInt32(pass), seed: UInt32(i * 977 + pass * 131 + 1), minTexture: o.minTexture,
                                      sources: Self.tuple(sources[i]))
                args.best = min(args.best, args.count)
                let bind = { (e: MTLComputeCommandEncoder) in
                    e.setTexture(gray, index: 0); e.setTexture(depth, index: 1); e.setTexture(normal, index: 2)
                    e.setBuffer(viewBuffer, offset: 0, index: 0); e.setBytes(&args, length: MemoryLayout<StereoArgs>.stride, index: 1)
                    e.setBuffer(planes, offset: 0, index: 2); e.setBuffer(costs, offset: 0, index: 3)
                }
                try await submit { cb in self.encode(cb, "initialise", W, H, bind) }
                // One command buffer per sweep keeps each one short, so the display stays smooth.
                for it in 0..<(pass == 0 ? o.iterations : 2) {
                    args.iteration = UInt32(it + pass * 2)
                    try await submit { cb in
                        for phase in 0..<2 {
                            args.phase = UInt32(phase)
                            self.encode(cb, "propagate", (W + 1) / 2, H, bind)
                        }
                    }
                }
                let show = Date().timeIntervalSince(lastPreview) > 0.7
                var range = views[i].range
                try await submit { cb in
                    self.encode(cb, "store", W, H) { e in
                        e.setTexture(depth, index: 0); e.setTexture(normal, index: 1)
                        e.setBuffer(viewBuffer, offset: 0, index: 0); e.setBytes(&args, length: MemoryLayout<StereoArgs>.stride, index: 1)
                        e.setBuffer(planes, offset: 0, index: 2); e.setBuffer(costs, offset: 0, index: 3)
                    }
                    if show {
                        self.encode(cb, "preview", W, H) { e in
                            e.setBuffer(planes, offset: 0, index: 0); e.setBuffer(costs, offset: 0, index: 1)
                            e.setBytes(&range, length: 16, index: 2); e.setBuffer(pixels, offset: 0, index: 3)
                        }
                    }
                }
                if show { lastPreview = Date() }
                let weight = passes == 1 ? 0.85 : (pass == 0 ? 0.55 : 0.3), base = pass == 0 ? 0.05 : 0.6
                progress(Update(fraction: base + weight * Double(i + 1) / Double(n),
                                detail: pass == 0 ? "Depth map \(i + 1) of \(n)" : "Refining depth map \(i + 1) of \(n)",
                                preview: show ? Self.image(pixels, W, H) : nil))
            }
        }

        // 3. Fusion.
        let used = try buffer(W * H * n, .storageModeShared)
        memset(used.contents(), 0, used.length)
        let fused = try buffer(W * H * 24, .storageModeShared)
        let footprint = (0..<n).map { ranges[$0].z / views[$0].K.x }.sorted()[n / 2]
        let center = scene.points.reduce(SIMD3<Float>.zero) { $0 + $1.position } / Float(scene.points.count)
        let grid = VoxelGrid(size: max(footprint * o.spacing, 1e-9), origin: center, limit: o.maxPoints)
        for i in 0..<n where !sources[i].isEmpty {
            try Task.checkCancellation()
            var a = FuseArgs(ref: UInt32(i), count: UInt32(sources[i].count), minViews: UInt32(o.minViews), trimRims: o.minTexture > 0 ? 1 : 0, maxCost: o.maxCost,
                             maxDepthError: o.maxDepthError, maxPixelError: o.maxPixelError, minNormalDot: o.minNormalDot,
                             sources: Self.tuple(sources[i]))
            try await submit { cb in
                self.encode(cb, "fuse", W, H) { e in
                    e.setTexture(depth, index: 0); e.setTexture(normal, index: 1); e.setTexture(color, index: 2)
                    e.setBuffer(viewBuffer, offset: 0, index: 0); e.setBytes(&a, length: MemoryLayout<FuseArgs>.stride, index: 1)
                    e.setBuffer(used, offset: 0, index: 2); e.setBuffer(fused, offset: 0, index: 3)
                }
            }
            grid.add(fused.contents(), count: W * H, camera: frames[i].center, focal: views[i].K.x)
            progress(Update(fraction: 0.9 + 0.07 * Double(i + 1) / Double(n), detail: "Fusing: \(grid.count.formatted()) points"))
        }
        progress(Update(fraction: 0.98, detail: "Removing stray points…"))
        let (cloud, removed) = grid.cloud(minNeighbours: o.minNeighbours)
        guard cloud.count > 0 else {
            throw PipelineError("No surface was seen clearly by enough frames. Lower “Frames that must agree”, or use footage with more texture and sideways movement.")
        }
        log("Point cloud: \(cloud.count.formatted()) points, \(removed.formatted()) stray points removed.")
        return cloud
    }

    // MARK: Choosing neighbours

    /// For each frame: the frames that see the same points from a usefully different angle, and
    /// the depth range (near, far, median) of its solved points.
    private static func chooseViews(_ scene: ColmapScene, _ frames: [ColmapScene.Image], count: Int,
                                    farLimit: Float?) -> ([[Int]], [SIMD3<Float>]) {
        let n = frames.count
        let index = Dictionary(uniqueKeysWithValues: frames.enumerated().map { ($1.id, $0) })
        let centers = frames.map(\.center)
        var score = [Float](repeating: 0, count: n * n)
        var depths = [[Float]](repeating: [], count: n)
        let step = max(1, scene.points.count / 40_000)
        for (k, p) in scene.points.enumerated() {
            let seen = p.images.compactMap { index[$0] }
            for i in seen {
                let d = simd_dot(SIMD3(frames[i].rotation[0].z, frames[i].rotation[1].z, frames[i].rotation[2].z), p.position) + frames[i].translation.z
                if d > 0 { depths[i].append(d) }
            }
            guard k % step == 0 else { continue }
            let some = seen.count > 40 ? stride(from: 0, to: seen.count, by: seen.count / 40 + 1).map { seen[$0] } : seen
            let rays = some.map { simd_normalize(centers[$0] - p.position) }
            for a in 0..<some.count {
                for b in (a + 1)..<max(some.count, a + 1) {
                    let deg = acos(min(1, max(-1, simd_dot(rays[a], rays[b])))) * 180 / .pi
                    let s: Float = deg < 6 ? 2 : 10
                    let w = exp(-(deg - 6) * (deg - 6) / (2 * s * s))
                    score[some[a] * n + some[b]] += w; score[some[b] * n + some[a]] += w
                }
            }
        }
        var sources: [[Int]] = [], ranges: [SIMD3<Float>] = []
        for i in 0..<n {
            let row = (0..<n).filter { $0 != i && score[i * n + $0] > 0 }.sorted { score[i * n + $0] > score[i * n + $1] }
            let d = depths[i].sorted()
            guard d.count >= 8, !row.isEmpty else { sources.append([]); ranges.append(SIMD3(0.1, 1, 0.5)); continue }
            sources.append(Array(row.prefix(count)))
            let mid = d[d.count / 2]
            var far = d[Int(Double(d.count - 1) * 0.99)] * 1.6
            if let farLimit { far = min(far, mid * farLimit) }
            ranges.append(SIMD3(d[Int(Double(d.count - 1) * 0.01)] * 0.6, far, mid))
        }
        return (sources, ranges)
    }

    private static func tuple(_ s: [Int]) -> Sources {
        let v = (0..<16).map { UInt32($0 < s.count ? s[$0] : 0) }
        return (v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9], v[10], v[11], v[12], v[13], v[14], v[15])
    }

    // MARK: Metal helpers

    private func texture(_ f: MTLPixelFormat, _ w: Int, _ h: Int, _ n: Int) throws -> MTLTexture {
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray; d.pixelFormat = f; d.width = w; d.height = h; d.arrayLength = n
        d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
        guard let t = device.makeTexture(descriptor: d) else { throw PipelineError("Not enough graphics memory. Choose a lower detail level.") }
        return t
    }

    private func buffer(_ length: Int, _ mode: MTLResourceOptions) throws -> MTLBuffer {
        guard let b = device.makeBuffer(length: length, options: mode) else { throw PipelineError("Not enough graphics memory. Choose a lower detail level.") }
        return b
    }

    private func upload(_ image: CGImage) throws -> MTLTexture {
        let w = image.width, h = image.height
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true)
        d.usage = [.shaderRead]
        guard let t = device.makeTexture(descriptor: d),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw PipelineError("Not enough memory to load the frames.") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: ctx.data!, bytesPerRow: w * 4)
        return t
    }

    /// Decodes an image; applies its orientation tag only if that is what matches the solved size.
    private static func decode(_ url: URL, _ w: Int, _ h: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let raw = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        guard (raw.width > raw.height) != (w > h) else { return raw }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(raw.width, raw.height),
        ] as CFDictionary) ?? raw
    }

    private func encode(_ cb: MTLCommandBuffer, _ name: String, _ w: Int, _ h: Int, _ bind: (MTLComputeCommandEncoder) -> Void) {
        let e = cb.makeComputeCommandEncoder()!, p = pipelines[name]!
        e.setComputePipelineState(p)
        bind(e)
        let tw = p.threadExecutionWidth
        e.dispatchThreads(MTLSize(width: w, height: h, depth: 1),
                          threadsPerThreadgroup: MTLSize(width: tw, height: max(1, p.maxTotalThreadsPerThreadgroup / tw), depth: 1))
        e.endEncoding()
    }

    private func submit(_ encode: (MTLCommandBuffer) -> Void) async throws {
        guard let cb = queue.makeCommandBuffer() else { throw PipelineError("The graphics processor is unavailable.") }
        encode(cb)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            cb.addCompletedHandler { _ in c.resume() }
            cb.commit()
        }
        if let e = cb.error { throw PipelineError("The graphics processor stopped: \(e.localizedDescription)") }
    }

    private static func image(_ b: MTLBuffer, _ w: Int, _ h: Int) -> CGImage? {
        let data = Data(bytes: b.contents(), count: w * h * 4)
        guard let p = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Merges fused points into evenly spaced cells. When the point limit is reached the cells grow,
/// so memory stays bounded and the whole scene stays covered.
private final class VoxelGrid {
    private struct Cell { var key: UInt64 = 0; var p = (Float(0), Float(0), Float(0)), n = (Float(0), Float(0), Float(0)), c = (Float(0), Float(0), Float(0)); var weight: Float = 0, footprint: Float = 0, views: Float = 0 }

    private(set) var size: Float
    private(set) var count = 0
    private let origin: SIMD3<Float>
    private let limit: Int
    private var cells: UnsafeMutablePointer<Cell>
    private var capacity: Int

    init(size: Float, origin: SIMD3<Float>, limit: Int) {
        self.size = size; self.origin = origin; self.limit = max(1000, limit)
        capacity = 1 << 20
        cells = .allocate(capacity: capacity); cells.initialize(repeating: Cell(), count: capacity)
    }
    deinit { cells.deallocate() }

    static func key(_ p: SIMD3<Float>, _ size: Float) -> UInt64 {
        let q = simd_clamp((p / size).rounded(.down), SIMD3(repeating: -1_048_575), SIMD3(repeating: 1_048_575)) + 1_048_576
        return 1 << 63 | UInt64(q.x) << 42 | UInt64(q.y) << 21 | UInt64(q.z)
    }
    static func hash(_ k: UInt64) -> UInt64 { let h = (k ^ (k >> 31)) &* 0x9E37_79B9_7F4A_7C15; return h ^ (h >> 29) }

    private func merge(_ c: Cell) {
        var i = Int(Self.hash(c.key) & UInt64(capacity - 1))
        while cells[i].key != 0 && cells[i].key != c.key { i = (i + 1) & (capacity - 1) }
        if cells[i].key == 0 { cells[i] = c; count += 1; return }
        cells[i].p = (cells[i].p.0 + c.p.0, cells[i].p.1 + c.p.1, cells[i].p.2 + c.p.2)
        cells[i].n = (cells[i].n.0 + c.n.0, cells[i].n.1 + c.n.1, cells[i].n.2 + c.n.2)
        cells[i].c = (cells[i].c.0 + c.c.0, cells[i].c.1 + c.c.1, cells[i].c.2 + c.c.2)
        cells[i].weight += c.weight
        cells[i].views = max(cells[i].views, c.views)
        cells[i].footprint = min(cells[i].footprint, c.footprint)
    }

    private func rebuild(capacity newCapacity: Int) {
        let old = cells, oldCapacity = capacity
        capacity = newCapacity; count = 0
        cells = .allocate(capacity: capacity); cells.initialize(repeating: Cell(), count: capacity)
        for i in 0..<oldCapacity where old[i].key != 0 {
            var c = old[i]
            c.key = Self.key(SIMD3(c.p.0, c.p.1, c.p.2) / c.weight, size)
            merge(c)
        }
        old.deallocate()
    }

    /// `raw` holds the Metal `Fused` struct: 3 floats, packed colour, 3 halves, view count.
    func add(_ raw: UnsafeRawPointer, count n: Int, camera: SIMD3<Float>, focal: Float) {
        for i in 0..<n {
            let r = raw + i * 24
            let views = r.load(fromByteOffset: 22, as: UInt16.self)
            guard views > 0 else { continue }
            let w = SIMD3(r.load(as: Float.self), r.load(fromByteOffset: 4, as: Float.self), r.load(fromByteOffset: 8, as: Float.self))
            guard w.x.isFinite, w.y.isFinite, w.z.isFinite else { continue }
            let p = w - origin, c = r.load(fromByteOffset: 12, as: SIMD4<UInt8>.self)
            let nx = Float(r.load(fromByteOffset: 16, as: Float16.self)), ny = Float(r.load(fromByteOffset: 18, as: Float16.self)), nz = Float(r.load(fromByteOffset: 20, as: Float16.self))
            merge(Cell(key: Self.key(p, size), p: (p.x, p.y, p.z), n: (nx, ny, nz), c: (Float(c.x), Float(c.y), Float(c.z)),
                       weight: 1, footprint: simd_length(w - camera) / focal, views: Float(views)))
            if count > limit {
                size *= 1.26
                rebuild(capacity: capacity)
            } else if count * 10 > capacity * 6 {
                rebuild(capacity: capacity * 2)
            }
        }
    }

    /// The merged points, without those that have too few neighbours for their distance.
    func cloud(minNeighbours: Int) -> (DenseCloud, removed: Int) {
        var out = DenseCloud(); out.spacing = size
        var keep: [Int] = []; keep.reserveCapacity(count)
        for i in 0..<capacity where cells[i].key != 0 { keep.append(i) }
        let pos = keep.map { i in SIMD3(cells[i].p.0, cells[i].p.1, cells[i].p.2) / cells[i].weight }
        var good = [Bool](repeating: true, count: keep.count)
        if minNeighbours > 0 {
            // Far surfaces are sampled more coarsely, so they are judged on a coarser grid.
            let level = keep.map { i in UInt8(max(0, min(10, ceil(log2(max(cells[i].footprint / size, 1)))))) }
            for l in Set(level).sorted() {
                let cell = size * 3 * exp2(Float(l))
                let counts = CountGrid(expected: keep.count)
                for p in pos { counts.add(Self.key(p, cell)) }
                for (j, p) in pos.enumerated() where level[j] == l {
                    var sum = 0
                    search: for x in -1...1 { for y in -1...1 { for z in -1...1 {
                        sum += counts[Self.key(p + SIMD3(Float(x), Float(y), Float(z)) * cell, cell)]
                        if sum > minNeighbours { break search }
                    } } }
                    good[j] = sum > minNeighbours
                }
            }
        }
        for (j, i) in keep.enumerated() where good[j] {
            let c = cells[i], n = SIMD3(c.n.0, c.n.1, c.n.2), l = simd_length(n)
            out.positions.append(pos[j] + origin)
            out.normals.append(l > 1e-6 ? n / l : SIMD3(0, 0, 1))
            func byte(_ v: Float) -> UInt8 { UInt8(min(255, max(0, (v / c.weight).rounded()))) }
            out.colors.append(SIMD4(byte(c.c.0), byte(c.c.1), byte(c.c.2), UInt8(min(255, c.views))))
        }
        return (out, keep.count - out.count)
    }

    private final class CountGrid {
        private var keys: UnsafeMutablePointer<UInt64>, values: UnsafeMutablePointer<Int32>
        private let mask: UInt64
        init(expected: Int) {
            var c = 1024
            while c < expected * 2 { c *= 2 }
            mask = UInt64(c - 1)
            keys = .allocate(capacity: c); keys.initialize(repeating: 0, count: c)
            values = .allocate(capacity: c); values.initialize(repeating: 0, count: c)
        }
        deinit { keys.deallocate(); values.deallocate() }
        private func slot(_ k: UInt64) -> Int {
            var i = VoxelGrid.hash(k) & mask
            while keys[Int(i)] != 0 && keys[Int(i)] != k { i = (i + 1) & mask }
            return Int(i)
        }
        func add(_ k: UInt64) { let s = slot(k); keys[s] = k; values[s] += 1 }
        subscript(_ k: UInt64) -> Int { let s = slot(k); return keys[s] == k ? Int(values[s]) : 0 }
    }
}
