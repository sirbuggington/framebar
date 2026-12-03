import AVFoundation
import CoreImage
import VideoToolbox

enum RecordingSDR {
    static let colorSpace = CVImageBufferCreateColorSpaceFromAttachments([
        kCVImageBufferColorPrimariesKey: kCVImageBufferColorPrimaries_ITU_R_709_2,
        kCVImageBufferTransferFunctionKey: kCVImageBufferTransferFunction_ITU_R_709_2,
        kCVImageBufferYCbCrMatrixKey: kCVImageBufferYCbCrMatrix_ITU_R_709_2
    ] as CFDictionary)?.takeRetainedValue() ?? CGColorSpace(name: CGColorSpace.itur_709)!
    static let properties: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
    ]

    static func tagged(_ description: CMFormatDescription) -> Bool {
        let keys = [kCMFormatDescriptionExtension_ColorPrimaries, kCMFormatDescriptionExtension_TransferFunction,
                    kCMFormatDescriptionExtension_YCbCrMatrix]
        return keys.allSatisfy { CMFormatDescriptionGetExtension(description, extensionKey: $0) as? String == "ITU_R_709_2" }
    }
}

enum RecordingGeometry {
    static func upright(natural: CGSize, preferred: CGAffineTransform) -> CGAffineTransform {
        let bounds = CGRect(origin: .zero, size: natural).applying(preferred).standardized
        // AVFoundation uses upper-left coordinates. Core Image uses lower-left.
        return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: natural.height)
            .concatenating(preferred)
            .concatenating(.init(translationX: -bounds.minX, y: -bounds.minY))
            .concatenating(.init(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: bounds.height))
    }
}

struct RecordingMediaTimeline {
    let range: CMTimeRange
    let audio: [(track: AVAssetTrack, range: CMTimeRange)]

    init(asset: AVAsset, video: CMTimeRange) async throws {
        guard video.start.isNumeric, video.duration.isNumeric, video.duration > .zero else {
            throw RecordingFailure("The timing of the screen video could not be read.")
        }
        var media = video
        var tracks: [(AVAssetTrack, CMTimeRange)] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            let range = try await track.load(.timeRange)
            guard range.start.isNumeric, range.duration.isNumeric else {
                throw RecordingFailure("The timing of the recording’s audio could not be read.")
            }
            guard !range.isEmpty else { continue }
            tracks.append((track, range))
            media = CMTimeRangeGetUnion(media, otherRange: range)
        }
        let assetEnd = try await asset.load(.duration)
        let end = assetEnd.isNumeric ? CMTimeMaximum(media.end, assetEnd) : media.end
        // Align output zero with the first recording media, even if the
        // encoder used a nonzero epoch. Audio can begin before screen video.
        self.range = CMTimeRange(start: media.start, end: end)
        self.audio = tracks
    }

    /// Add compressed samples directly to the self-contained MP4. A passthrough
    /// export of an audio composition can apply AAC encoder priming a second time.
    func addAudio(to video: URL, progress: MovieProgress) async throws {
        let movie = AVMutableMovie(url: video, options: [
            AVMovieReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: video, options: nil)
        await progress.report(0)
        for (index, sound) in audio.enumerated() {
            try Task.checkCancellation()
            guard let track = movie.addMutableTrack(withMediaType: .audio, copySettingsFrom: sound.track, options: nil) else {
                throw RecordingFailure("An audio track could not be included.")
            }
            try track.insertTimeRange(sound.range, of: sound.track, at: sound.range.start - range.start, copySampleData: true)
            if index + 1 < audio.count { await progress.report(Double(index + 1) / Double(audio.count)) }
        }
        try Task.checkCancellation()
        try movie.writeHeader(to: video, fileType: .mp4, options: .addMovieHeaderToDestination)
        await progress.report(1)
    }
}

struct RecordingRenderOptions {
    var fps: Int
    var quality: RecordingQuality = .automatic
    var position: RecordingCameraPosition = .bottomRight
    var size: RecordingCameraSize = .medium
    var shape: RecordingCameraShape = .rectangle
    var clickStyle: RecordingClickStyle = .off
    var highlight = RecordingHighlight()
    var clicks: [RecordingClick] = []

    var hasClickOverlay: Bool { clickStyle.rendered && !clicks.isEmpty }
}

/// Decode sequentially and hold the latest frame. A static desktop can have
/// sparse samples while a camera or a click indicator continues to animate.
private final class RecordingFrames {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    let range: CMTimeRange
    let firstTime: CMTime
    let size: CGSize
    private let transform: CGAffineTransform
    private var current: CMSampleBuffer
    private var next: CMSampleBuffer?

    init(_ asset: AVAsset, pixelFormat: OSType) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingFailure("A video track could not be opened.")
        }
        range = try await track.load(.timeRange)
        let (natural, preferred) = try await track.load(.naturalSize, .preferredTransform)
        let bounds = CGRect(origin: .zero, size: natural).applying(preferred).standardized
        guard bounds.width >= 2, bounds.height >= 2, range.duration.seconds.isFinite, range.duration.seconds > 0 else {
            throw RecordingFailure("The recording dimensions or duration could not be read.")
        }
        size = bounds.size
        transform = RecordingGeometry.upright(natural: natural, preferred: preferred)
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings:
            [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw RecordingFailure("The recording could not be decoded.") }
        reader.add(output)
        guard reader.startReading(), let first = output.copyNextSampleBuffer() else {
            throw reader.error ?? RecordingFailure("The recording contains no frames.")
        }
        current = first
        let timestamp = CMSampleBufferGetPresentationTimeStamp(first)
        firstTime = timestamp.isNumeric ? CMTimeMaximum(range.start, timestamp) : range.start
        next = output.copyNextSampleBuffer()
    }

    func frame(at time: CMTime) throws -> (image: CIImage, time: CMTime) {
        while let following = next, CMSampleBufferGetPresentationTimeStamp(following) <= time {
            current = following
            next = output.copyNextSampleBuffer()
        }
        if reader.status == .failed { throw reader.error ?? RecordingFailure("A frame could not be decoded.") }
        guard let buffer = CMSampleBufferGetImageBuffer(current) else { throw RecordingFailure("A video frame is missing.") }
        return (CIImage(cvPixelBuffer: buffer).transformed(by: transform), CMSampleBufferGetPresentationTimeStamp(current))
    }

    deinit { if reader.status == .reading { reader.cancelReading() } }
}

private struct RecordingInsetMask {
    let frame: CGRect
    let mask: CIImage?

    init(canvas: CGRect, camera: CGSize, options: RecordingRenderOptions) throws {
        if options.position == .fullFrame { frame = canvas; mask = nil; return }
        let fraction = options.size.widthFraction
        let width = canvas.width * fraction
        let height = canvas.height * fraction * 7 / 6
        let scale = min(width / camera.width, height / camera.height)
        let w = options.shape == .circle ? min(width, height) : camera.width * scale
        let h = options.shape == .circle ? w : camera.height * scale
        let margin = min(canvas.width, canvas.height) * 0.025
        let left = options.position == .topLeft || options.position == .bottomLeft
        let top = options.position == .topLeft || options.position == .topRight
        frame = CGRect(x: left ? margin : canvas.maxX - w - margin, y: top ? canvas.maxY - h - margin : margin, width: w, height: h)
        guard options.shape != .rectangle else { mask = nil; return }

        let pixels = CGRect(x: 0, y: 0, width: ceil(w), height: ceil(h))
        guard let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
            throw RecordingFailure("The camera mask could not be created.")
        }
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(pixels)
        context.setFillColor(gray: 1, alpha: 1)
        if options.shape == .circle { context.fillEllipse(in: pixels) }
        else {
            let radius = min(w, h) * 0.22
            context.addPath(CGPath(roundedRect: pixels, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        }
        guard let image = context.makeImage() else { throw RecordingFailure("The camera mask could not be drawn.") }
        mask = CIImage(cgImage: image).transformed(by: .init(scaleX: w / pixels.width, y: h / pixels.height))
            .transformed(by: .init(translationX: frame.minX, y: frame.minY))
    }

    func draw(_ camera: CIImage, over screen: CIImage) -> CIImage {
        let scale = max(frame.width / camera.extent.width, frame.height / camera.extent.height)
        let inset = camera.transformed(by: .init(scaleX: scale, y: scale))
        let placed = inset.transformed(by: .init(translationX: frame.midX - inset.extent.midX,
                                                  y: frame.midY - inset.extent.midY)).cropped(to: frame)
        guard let mask else { return placed.composited(over: screen) }
        let blended = placed.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: screen, kCIInputMaskImageKey: mask])
        return blended.composited(over: screen)
    }
}

struct RecordingClickOverlay {
    let mark: CIImage
    let clicks: [RecordingClick]
    let animated: Bool
    var first = 0

    init?(_ options: RecordingRenderOptions, canvas: CGRect) throws {
        guard options.clickStyle.rendered, !options.clicks.isEmpty, options.position != .fullFrame else { return nil }
        animated = options.highlight.animated
        clicks = options.clicks.filter { $0.time.isFinite && $0.time >= 0 && (0...1).contains($0.x) && (0...1).contains($0.y) }
            .sorted { $0.time < $1.time }
        let normal = max(22, min(100, Int(min(canvas.width, canvas.height) * 0.065)))
        let multiplier: CGFloat
        switch options.highlight.size {
        case .small: multiplier = 0.7
        case .medium: multiplier = 1
        case .large: multiplier = 1.45
        }
        let diameter = Int((CGFloat(normal) * multiplier).rounded())
        guard let context = CGContext(data: nil, width: diameter, height: diameter, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw RecordingFailure("The click highlight could not be created.")
        }
        let d = CGFloat(diameter)
        let ring = CGRect(x: d * 0.13, y: d * 0.13, width: d * 0.74, height: d * 0.74)
        let color = options.highlight.color.color
        if options.highlight.shape == .filled {
            context.setFillColor(color.copy(alpha: 0.62) ?? color)
            context.fillEllipse(in: ring)
        }
        context.setLineWidth(d * 0.115)
        context.setStrokeColor(CGColor(gray: options.highlight.color == .white ? 0.15 : 1, alpha: 0.95))
        context.strokeEllipse(in: ring)
        context.setLineWidth(d * 0.065)
        context.setStrokeColor(color)
        context.strokeEllipse(in: ring)
        guard let pixels = context.makeImage() else { throw RecordingFailure("The click highlight could not be drawn.") }
        mark = CIImage(cgImage: pixels)
    }

    mutating func draw(over screen: CIImage, at seconds: Double, canvas: CGRect) -> CIImage {
        let lifetime = 0.45
        while first < clicks.count && clicks[first].time < seconds - lifetime { first += 1 }
        var result = screen
        var index = first
        while index < clicks.count && clicks[index].time <= seconds {
            let click = clicks[index]
            let progress = (seconds - click.time) / lifetime
            let scale = animated ? 0.75 + progress * 0.5 : 1
            let fade = animated ? max(0, 1 - progress) : 1
            let pulse = mark.transformed(by: .init(scaleX: scale, y: scale))
            let placed = pulse.transformed(by: .init(translationX: click.x * canvas.width - pulse.extent.midX,
                                                     y: (1 - click.y) * canvas.height - pulse.extent.midY))
                .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: fade)])
            result = placed.composited(over: result)
            index += 1
        }
        return result
    }
}

extension RecordingExport {
    static func rendered(screen url: URL, camera: RecordingCameraClip?, screenStart: TimeInterval,
                         options: RecordingRenderOptions, destination: URL, progress: MovieProgress = .silent,
                         directCamera: Bool = true) async throws {
        let asset = try LocalMovieAsset.open(url)
        // Camera source codecs and the final MP4 both use 4:2:0 video. Keep
        // that representation between decoding, Core Image and encoding.
        let fastCamera = camera != nil && directCamera
        let format = fastCamera ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let screen = try await RecordingFrames(asset, pixelFormat: format)
        let cameraFrames: RecordingFrames?
        if let camera { cameraFrames = try await RecordingFrames(LocalMovieAsset.open(camera.url), pixelFormat: format) }
        else { cameraFrames = nil }
        let canvas = CGRect(origin: .zero, size: screen.size)
        let mask = try cameraFrames.map { try RecordingInsetMask(canvas: canvas, camera: $0.size, options: options) }
        let lag = screenStart - (camera?.startUptime ?? screenStart)
        let timeline = try await RecordingMediaTimeline(asset: asset, video: screen.range)
        let duration = timeline.range.duration
        let screenDuration = duration.seconds
        let cameraDuration = cameraFrames.map { ($0.range.end - $0.firstTime).seconds } ?? 0
        if cameraFrames != nil, min(screenDuration, cameraDuration - lag) <= max(0, -lag) {
            throw CameraFailure.noOverlap
        }
        var highlights = try RecordingClickOverlay(options, canvas: canvas)
        let audio = timeline.audio
        let silent = audio.isEmpty ? destination : destination.deletingLastPathComponent()
            .appendingPathComponent("Video-" + UUID().uuidString + ".mp4")
        defer { if silent != destination { try? FileManager.default.removeItem(at: silent) } }
        let writer = try AVAssetWriter(outputURL: silent, fileType: .mp4)
        var settings = try options.quality.writerSettings(for: writer, size: canvas.size, fps: options.fps)
        if fastCamera, var compression = settings[AVVideoCompressionPropertiesKey] as? [String: Any] {
            // Preserve the selected bitrate, format and resolution while the
            // user waits for this second encode after stopping the recording.
            compression[kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality as String] = true
            var faster = settings
            faster[AVVideoCompressionPropertiesKey] = compression
            if writer.canApply(outputSettings: faster, forMediaType: .video) { settings = faster }
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferWidthKey as String: Int(canvas.width), kCVPixelBufferHeightKey as String: Int(canvas.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]])
        guard writer.canAdd(input) else {
            throw RecordingFailure("This Mac could not create the requested MP4 encoding.")
        }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RecordingFailure("The video encoder did not start.") }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adapter.pixelBufferPool else { throw RecordingFailure("The video encoder has no frame buffer.") }
        let context = CIContext(options: [.cacheIntermediates: false])
        let space = RecordingSDR.colorSpace
        let black = CIImage(color: .black).cropped(to: canvas)
        let count = Int(ceil(screenDuration * Double(options.fps)))
        let frames = progress.part(0...(audio.isEmpty ? 1 : 0.88), progress.title)
        let hidesScreen = camera != nil && options.position == .fullFrame
        var previous: (screen: CMTime?, camera: CMTime?, pixel: CVPixelBuffer)?
        await frames.report(0)
        for frame in 0..<count {
            try Task.checkCancellation()
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < deadline else {
                    throw writer.error ?? RecordingFailure("The video encoder stopped responding.")
                }
                try await Task.sleep(for: .milliseconds(4))
            }
            try autoreleasepool {
                let pts = CMTime(value: Int64(frame), timescale: CMTimeScale(options.fps))
                let t = pts.seconds
                let screenTime = timeline.range.start + pts
                let background = hidesScreen || screenTime < screen.firstTime ? nil : try screen.frame(at: screenTime)
                var foreground: (image: CIImage, time: CMTime)?
                if let cameraFrames, t + lag >= 0, t + lag < cameraDuration {
                    let cameraTime = cameraFrames.firstTime + CMTime(seconds: t + lag, preferredTimescale: 60_000)
                    foreground = try cameraFrames.frame(at: cameraTime)
                }
                let pixel: CVPixelBuffer
                if let previous, previous.screen == background?.time, previous.camera == foreground?.time {
                    // A still desktop with a 30 fps camera often repeats the
                    // entire image at 60 fps. Keep every requested timestamp.
                    pixel = previous.pixel
                } else {
                    var image = background?.image ?? black
                    if !hidesScreen, let highlighted = highlights?.draw(over: image, at: t, canvas: canvas) { image = highlighted }
                    if let mask, let foreground { image = mask.draw(foreground.image, over: image) }
                    var buffer: CVPixelBuffer?
                    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
                        throw RecordingFailure("The video encoder ran out of frame buffers.")
                    }
                    pixel = buffer
                    CVBufferSetAttachment(pixel, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
                    CVBufferSetAttachment(pixel, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
                    CVBufferSetAttachment(pixel, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
                    context.render(image, to: pixel, bounds: canvas, colorSpace: space)
                    if camera != nil && highlights == nil {
                        previous = (background?.time, foreground?.time, pixel)
                    }
                }
                guard adapter.append(pixel, withPresentationTime: pts) else {
                    throw writer.error ?? RecordingFailure("A video frame could not be written.")
                }
            }
            await frames.advanced(from: frame, to: frame + 1, total: count)
        }
        await progress.waiting("Finishing video")
        input.markAsFinished()
        writer.endSession(atSourceTime: duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? RecordingFailure("The encoded movie could not be finished.") }
        try Task.checkCancellation()
        guard !audio.isEmpty else { return }
        defer { withExtendedLifetime(asset) {} }
        try await timeline.addAudio(to: silent, progress: progress.part(0.88...1, "Adding audio"))
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: silent, to: destination)
    }
}
