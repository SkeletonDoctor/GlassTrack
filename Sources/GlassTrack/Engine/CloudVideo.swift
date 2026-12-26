import AVFoundation
import CoreVideo
import ImageIO
import Metal
import UniformTypeIdentifiers

/// The picture's proportions, named with the camera held level.
enum CloudShape: String, CaseIterable, Identifiable, Codable {
    case wide, classic, fiveFour, square, flat, scope, custom
    var id: String { rawValue }
    var ratio: Double {
        switch self {
        case .wide: 16 / 9
        case .classic: 4 / 3
        case .fiveFour: 5 / 4
        case .square, .custom: 1
        case .flat: 1.85
        case .scope: 2.39
        }
    }
    func title(portrait: Bool) -> String {
        switch self {
        case .wide: portrait ? "9:16 (Reels, TikTok, Shorts)" : "16:9"
        case .classic: portrait ? "3:4" : "4:3"
        case .fiveFour: portrait ? "4:5 (Instagram post)" : "5:4"
        case .square: "1:1 Square"
        case .flat: portrait ? "1:1.85" : "1.85:1 Cinema"
        case .scope: portrait ? "1:2.39" : "2.39:1 Widescreen"
        case .custom: "Custom"
        }
    }
}

enum CloudResolution: String, CaseIterable, Identifiable, Codable {
    case hd, qhd, uhd
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hd: "1080p"
        case .qhd: "1440p"
        case .uhd: "4K"
        }
    }
    var lines: Double {
        switch self {
        case .hd: 1080
        case .qhd: 1440
        case .uhd: 2160
        }
    }
}

enum CloudFile: String, CaseIterable, Identifiable, Codable {
    case hevc, h264, proRes, png
    var id: String { rawValue }
    var title: String {
        switch self {
        case .hevc: "HEVC (.mp4)"
        case .h264: "H.264 (.mp4)"
        case .proRes: "ProRes 422 HQ (.mov)"
        case .png: "PNG sequence"
        }
    }
    var note: String? {
        switch self {
        case .hevc: nil
        case .h264: "Plays on older devices. Larger than HEVC."
        case .proRes: "Large files for editing and grading."
        case .png: "A folder with one lossless picture per frame."
        }
    }
    /// nil for a folder of pictures.
    var ext: String? {
        switch self {
        case .hevc, .h264: "mp4"
        case .proRes: "mov"
        case .png: nil
        }
    }
}

extension CloudShot {
    static let edges = 256...4096

    /// Exported size in pixels. Video needs even numbers.
    var size: (width: Int, height: Int) {
        func even(_ v: Double) -> Int { Int((v / 2).rounded()) * 2 }
        func edge(_ v: Int) -> Int { even(Double(max(Self.edges.lowerBound, min(Self.edges.upperBound, v)))) }
        if shape == .custom { return (edge(customWidth), edge(customHeight)) }
        // Shapes wider than 16:9 keep its width and lose height, as cinema formats do.
        let l = resolution.lines, w = shape.ratio > 16 / 9 ? l * 16 / 9 : l * shape.ratio, h = shape.ratio > 16 / 9 ? w / shape.ratio : l
        return portrait ? (even(h), even(w)) : (even(w), even(h))
    }

    var aspect: Float { Float(size.width) / Float(size.height) }
    var frames: Int { max(1, Int((seconds * Double(fps)).rounded())) }

    /// Megabits per second. Grain and thousands of tiny points need far more data than ordinary footage.
    var autoBitRate: Double {
        let pixels = Double(size.width * size.height * fps) / 1_000_000
        return max(Self.bitRates.lowerBound, min(Self.bitRates.upperBound, (pixels * (file == .h264 ? 0.75 : 0.5)).rounded()))
    }

    /// What the movie is written with, or nil where the format decides for itself.
    var usedBitRate: Double? {
        guard file == .hevc || file == .h264 else { return nil }
        return bitRate.map { max(Self.bitRates.lowerBound, min(Self.bitRates.upperBound, $0)) } ?? autoBitRate
    }

    /// Roughly how large the movie gets, in bytes. nil for pictures, which depend on what is in them.
    var expectedBytes: Double? {
        if file == .png { return nil }
        // Apple's figure for ProRes 422 HQ is 220 Mb/s at 1080p and 29.97 fps.
        let rate = usedBitRate ?? 220 * Double(size.width * size.height * fps) / (1920 * 1080 * 29.97)
        return rate * 1_000_000 / 8 * Double(frames) / Double(fps)
    }

    /// Why this combination can't be written, if it can't.
    var sizeProblem: String? {
        file == .h264 && size.width * size.height > 4096 * 2304 ? "H.264 can't hold a picture this large. Choose HEVC or a smaller size." : nil
    }
}

/// Renders a cinematic shot to a movie file or numbered pictures, frame by frame.
enum CloudVideo {
    static func export(renderer: CloudRenderer, shot: CloudShot, home: CloudCamera, take: CloudTake, to url: URL,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        if let p = shot.sizeProblem { throw PipelineError(p) }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            if shot.file == .png { try await pictures(renderer, shot, home, take, url, progress) }
            else { try await movie(renderer, shot, home, take, url, progress) }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Saves one picture at the export size.
    static func still(renderer: CloudRenderer, shot: CloudShot, pose: CloudPose, time: Float, to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let canvas = try Canvas(renderer, shot), buffer = try canvas.buffer(from: canvas.makePool())
        try await canvas.render(pose, time: time, into: buffer)
        try write(buffer, to: url)
    }

    private static func movie(_ renderer: CloudRenderer, _ shot: CloudShot, _ home: CloudCamera, _ take: CloudTake, _ url: URL,
                              _ progress: @escaping @Sendable (Double) -> Void) async throws {
        let canvas = try Canvas(renderer, shot), (w, h) = (canvas.width, canvas.height), fps = shot.fps
        let writer = try AVAssetWriter(outputURL: url, fileType: shot.file == .proRes ? .mov : .mp4)
        let codec: AVVideoCodecType = switch shot.file { case .proRes: .proRes422HQ; case .h264: .h264; default: .hevc }
        var settings: [String: Any] = [AVVideoCodecKey: codec, AVVideoWidthKey: w, AVVideoHeightKey: h,
                                       AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                                                   AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                                                   AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]]
        if let rate = shot.usedBitRate { settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: Int(rate * 1_000_000)] }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: canvas.attributes)
        guard writer.canAdd(input) else { throw PipelineError("This Mac can't write \(shot.file.title) at this size.") }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? PipelineError("The movie file couldn't be created.") }
        writer.startSession(atSourceTime: .zero)
        do {
            guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? PipelineError("The movie file couldn't be created.") }
            for i in 0..<shot.frames {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(5))
                    if writer.status == .failed { throw writer.error ?? PipelineError("Writing the movie failed.") }
                }
                let buffer = try canvas.buffer(from: pool)
                try await canvas.render(frame(i, shot, home, take), time: Float(i) / Float(fps), into: buffer)
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))) else {
                    throw writer.error ?? PipelineError("Writing the movie failed.")
                }
                if i % 4 == 0 { progress(Double(i + 1) / Double(shot.frames)) }
            }
            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? PipelineError("Writing the movie failed.") }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    private static func pictures(_ renderer: CloudRenderer, _ shot: CloudShot, _ home: CloudCamera, _ take: CloudTake, _ folder: URL,
                                 _ progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let canvas = try Canvas(renderer, shot), pool = try canvas.makePool()
        // Compressing takes longer than drawing, so several pictures are written at once.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<shot.frames {
                try Task.checkCancellation()
                if i >= 6 { try await group.next() }
                let buffer = try canvas.buffer(from: pool)
                try await canvas.render(frame(i, shot, home, take), time: Float(i) / Float(shot.fps), into: buffer)
                let box = Box(buffer), url = folder.appendingPathComponent(String(format: "frame_%05d.png", i + 1))
                group.addTask { try write(box.buffer, to: url) }
                if i % 4 == 0 { progress(Double(i + 1) / Double(shot.frames)) }
            }
            try await group.waitForAll()
        }
    }

    private struct Box: @unchecked Sendable { let buffer: CVPixelBuffer; init(_ b: CVPixelBuffer) { buffer = b } }

    private static func frame(_ i: Int, _ shot: CloudShot, _ home: CloudCamera, _ take: CloudTake) -> CloudPose {
        // A full turn ends one frame before it starts again, so it loops without a stutter.
        let last = shot.move == .turntable ? shot.frames : shot.frames - 1
        return shot.filmed(at: last > 0 ? Double(i) / Double(last) : 0, home: home, take: take)
    }

    private static func write(_ buffer: CVPixelBuffer, to url: URL) throws {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        // Tagged like the movies, so both look the same.
        guard let space = CGColorSpace(name: CGColorSpace.itur_709),
              let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer), bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let image = ctx.makeImage(),
              let out = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { throw PipelineError("The picture couldn't be created.") }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out) else { throw PipelineError("The picture couldn't be written to \(url.lastPathComponent).") }
    }

    /// Renders poses into pixel buffers of the export size.
    private final class Canvas {
        let width, height: Int
        private let renderer: CloudRenderer, shot: CloudShot
        private var cache: CVMetalTextureCache?

        init(_ r: CloudRenderer, _ s: CloudShot) throws {
            (renderer, shot, width, height) = (r, s, s.size.width, s.size.height)
            CVMetalTextureCacheCreate(nil, nil, r.device, nil, &cache)
            guard cache != nil else { throw PipelineError("The movie file couldn't be created.") }
        }

        var attributes: [String: Any] {
            [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
             kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]]
        }

        func makePool() throws -> CVPixelBufferPool {
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            guard let pool else { throw PipelineError("Not enough memory for a picture this large.") }
            return pool
        }

        func buffer(from pool: CVPixelBufferPool) throws -> CVPixelBuffer {
            var b: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
            guard let b else { throw PipelineError("Not enough memory for a picture this large.") }
            return b
        }

        func render(_ pose: CloudPose, time: Float, into buffer: CVPixelBuffer) async throws {
            var wrapped: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, cache!, buffer, nil, .bgra8Unorm, width, height, 0, &wrapped)
            guard let wrapped, let texture = CVMetalTextureGetTexture(wrapped) else { throw PipelineError("Not enough memory for a picture this large.") }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture; pass.colorAttachments[0].loadAction = .dontCare; pass.colorAttachments[0].storeAction = .store
            await withCheckedContinuation { c in
                renderer.draw(to: pass, width: width, height: height, pose: pose, style: shot.style, time: time) { c.resume() }
            }
        }
    }
}
