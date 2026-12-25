import AVFoundation
import CoreVideo
import Metal

enum CloudVideoFormat: String, CaseIterable, Identifiable, Codable {
    case wide, tall, square, uhd
    var id: String { rawValue }
    var title: String {
        switch self {
        case .wide: "1920 × 1080"
        case .tall: "1080 × 1920"
        case .square: "1080 × 1080"
        case .uhd: "3840 × 2160"
        }
    }
    var size: (Int, Int) {
        switch self {
        case .wide: (1920, 1080)
        case .tall: (1080, 1920)
        case .square: (1080, 1080)
        case .uhd: (3840, 2160)
        }
    }
}

/// Renders a cinematic shot to a movie file, frame by frame.
enum CloudVideo {
    static func export(renderer: CloudRenderer, shot: CloudShot, camera: CloudCamera, to url: URL,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        let (w, h) = shot.format.size, fps = shot.fps, proRes = shot.proRes
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: proRes ? .mov : .mp4)
        var settings: [String: Any] = [AVVideoCodecKey: proRes ? AVVideoCodecType.proRes422HQ : AVVideoCodecType.hevc, AVVideoWidthKey: w, AVVideoHeightKey: h,
                                       AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                                                   AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                                                   AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]]
        // Grain and thousands of tiny points need far more data than ordinary footage.
        if !proRes { settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: w * h * fps / 2] }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferMetalCompatibilityKey as String: true, kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? PipelineError("The movie file couldn't be created.") }
        writer.startSession(atSourceTime: .zero)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, renderer.device, nil, &cache)
        guard let cache, let pool = adaptor.pixelBufferPool else { throw PipelineError("The movie file couldn't be created.") }

        let total = max(1, Int((shot.seconds * Double(fps)).rounded()))
        do {
            for i in 0..<total {
                try Task.checkCancellation()
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(5))
                    if writer.status == .failed { throw writer.error ?? PipelineError("Writing the movie failed.") }
                }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                var wrapped: CVMetalTexture?
                guard let buffer else { throw PipelineError("Not enough memory for the movie.") }
                CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .bgra8Unorm, w, h, 0, &wrapped)
                guard let wrapped, let texture = CVMetalTextureGetTexture(wrapped) else { throw PipelineError("Not enough memory for the movie.") }
                let pass = MTLRenderPassDescriptor()
                pass.colorAttachments[0].texture = texture; pass.colorAttachments[0].loadAction = .dontCare; pass.colorAttachments[0].storeAction = .store
                let t = total > 1 ? Float(i) / Float(total - 1) : 0
                await withCheckedContinuation { c in
                    renderer.draw(to: pass, width: w, height: h, camera: camera.moved(shot.move, amount: Float(shot.moveAmount), t: t),
                                  style: shot.style, time: Float(i) / Float(fps), live: false) { c.resume() }
                }
                guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(i), timescale: Int32(fps))) else {
                    throw writer.error ?? PipelineError("Writing the movie failed.")
                }
                if i % 4 == 0 { progress(Double(i + 1) / Double(total)) }
            }
            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? PipelineError("Writing the movie failed.") }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
