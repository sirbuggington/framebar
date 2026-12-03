import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

extension RecordingExport {
    /// Decode forward once. Holding the last image across silent periods keeps
    /// a static desktop visible for exactly as long as it was recorded.
    static func gif(from movie: URL, to file: URL, fps: Int, progress: MovieProgress = .silent) async throws {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingFailure("The recording has no video frames.")
        }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, duration < Double(Int.max / fps) else {
            throw RecordingFailure("The recording has no readable duration.")
        }
        let (natural, preferred) = try await track.load(.naturalSize, .preferredTransform)
        let transform = RecordingGeometry.upright(natural: natural, preferred: preferred)
        let count = max(1, Int(ceil(duration * Double(fps))))
        guard let dest = CGImageDestinationCreateWithURL(file as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw RecordingFailure("The GIF file could not be created.")
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw RecordingFailure("The recorded frames could not be opened.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RecordingFailure("GIF conversion could not start.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        let context = CIContext(options: [.cacheIntermediates: false])
        guard var current = output.copyNextSampleBuffer() else {
            throw reader.error ?? RecordingFailure("The recording contains no frames.")
        }
        var following = output.copyNextSampleBuffer()
        var cached: CGImage?
        let first = CMSampleBufferGetPresentationTimeStamp(current).seconds
        await progress.report(0)
        for frame in 0..<count {
            try Task.checkCancellation()
            try autoreleasepool {
                let time = Double(frame) / Double(fps)
                while let sample = following, CMSampleBufferGetPresentationTimeStamp(sample).seconds - first <= time {
                    current = sample
                    following = output.copyNextSampleBuffer()
                    cached = nil
                }
                if cached == nil {
                    guard let buffer = CMSampleBufferGetImageBuffer(current) else {
                        throw RecordingFailure("A recorded frame could not be decoded.")
                    }
                    let ci = CIImage(cvPixelBuffer: buffer).transformed(by: transform)
                    cached = context.createCGImage(ci, from: ci.extent)
                }
                guard let image = cached else { throw RecordingFailure("A GIF frame could not be rendered.") }
                // GIF stores delays in centiseconds. Round cumulative time to avoid drift at 15 fps.
                let end = min(duration, Double(frame + 1) / Double(fps))
                let delay = max(0.02, ((end * 100).rounded() - (time * 100).rounded()) / 100)
                CGImageDestinationAddImage(dest, image, [kCGImagePropertyGIFDictionary:
                    [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary)
            }
            await progress.advanced(from: frame, to: frame + 1, total: count)
        }
        if reader.status == .failed { throw reader.error ?? RecordingFailure("The recording could not be decoded.") }
        await progress.waiting("Finishing GIF")
        try Task.checkCancellation()
        guard CGImageDestinationFinalize(dest) else { throw RecordingFailure("The GIF could not be saved.") }
    }
}
