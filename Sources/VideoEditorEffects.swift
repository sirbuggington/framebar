import AVFoundation
import CoreImage

/// Keeps the same camera transforms used by the native layer compositor.
final class VideoEffectsInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let requiredSourceTrackIDs: [NSValue]?
    let layer: AVVideoCompositionLayerInstruction
    let trackCoverage: VideoTrackCoverage
    let naturalSize: CGSize
    let canvas: CGRect
    let picture: CGRect
    let backdrop: CIImage
    private let clipDuration: Double
    let exposure: Double

    init(layer: AVVideoCompositionLayerInstruction, range: CMTimeRange, duration: Double, coverage: VideoTrackCoverage, source: CGSize, canvas: CGSize,
         picture: CGRect, color: CGColor, gradientEnd: CGColor?, shadow: CGFloat, exposure: Double) {
        self.layer = layer
        self.trackCoverage = coverage
        timeRange = range
        clipDuration = duration
        naturalSize = source
        self.canvas = CGRect(origin: .zero, size: canvas)
        self.picture = CGRect(x: picture.minX, y: canvas.height - picture.maxY, width: picture.width, height: picture.height)
        self.exposure = exposure
        requiredSourceTrackIDs = [NSNumber(value: layer.trackID)]
        let fill = CIColor(cgColor: color)
        var base = CIImage(color: fill)
        if let end = gradientEnd, let gradient = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: canvas.height), "inputPoint1": CIVector(x: canvas.width, y: 0),
            "inputColor0": fill, "inputColor1": CIColor(cgColor: end)
        ])?.outputImage { base = gradient }
        if shadow > 0 {
            let edge = min(canvas.width, canvas.height)
            let offset = max(1, edge * 0.014) * shadow
            let shade = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.75 * shadow))
                .cropped(to: self.picture.offsetBy(dx: 0, dy: -offset))
                .applyingGaussianBlur(sigma: max(1, edge * (0.006 + 0.015 * shadow)))
            base = shade.composited(over: base)
        }
        backdrop = base.cropped(to: self.canvas)
        super.init()
    }

    /// AVFoundation uses upper-left video coordinates. Core Image uses lower-left coordinates.
    private func transform(at seconds: Double, inputSize: CGSize) -> CGAffineTransform {
        let clamped = min(max(0, seconds), max(0, clipDuration - 1.0 / 60000))
        let time = CMTime(seconds: clamped, preferredTimescale: 60000)
        var a = CGAffineTransform.identity, b = CGAffineTransform.identity
        var range = CMTimeRange.invalid
        let found = layer.getTransformRamp(for: time, start: &a, end: &b, timeRange: &range)
        let t = found && range.duration.seconds > 0 ? CGFloat(max(0, min(1, (clamped - range.start.seconds) / range.duration.seconds))) : 0
        func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t }
        let native = CGAffineTransform(a: mix(a.a, b.a), b: mix(a.b, b.b), c: mix(a.c, b.c),
                                       d: mix(a.d, b.d), tx: mix(a.tx, b.tx), ty: mix(a.ty, b.ty))
        let sourceFlip = CGAffineTransform(a: naturalSize.width / inputSize.width, b: 0, c: 0,
                                           d: -naturalSize.height / inputSize.height, tx: 0, ty: naturalSize.height)
        let canvasFlip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: canvas.height)
        return sourceFlip.concatenating(native).concatenating(canvasFlip)
    }

    func render(source: CIImage, seconds: Double) -> CIImage {
        let size = source.extent.size
        let current = transform(at: seconds, inputSize: size)
        var foreground = source.transformed(by: current)
        if exposure > 0 {
            let first = transform(at: seconds - exposure / 2, inputSize: size)
            let last = transform(at: seconds + exposure / 2, inputSize: size)
            if first != last {
                // Integrate camera positions across the shutter interval. Stationary frames stay sharp.
                let count = 7
                foreground = source.transformed(by: first)
                for i in 1..<count {
                    let fraction = Double(i) / Double(count - 1)
                    let position = transform(at: seconds + exposure * (fraction - 0.5), inputSize: size)
                    let sample = source.transformed(by: position)
                    foreground = foreground.applyingFilter("CIDissolveTransition", parameters: [
                        kCIInputTargetImageKey: sample, kCIInputTimeKey: 1.0 / Double(i + 1)
                    ])
                }
            }
        }
        return foreground.cropped(to: picture).composited(over: backdrop).cropped(to: canvas)
    }

}

/// Non-empty composition time ranges covered by a video track, used to distinguish
/// legitimate audio-only gaps from a missing source frame.
struct VideoTrackCoverage: Sendable, Equatable {
    let mediaRanges: [CMTimeRange]

    init(mediaRanges: [CMTimeRange]) {
        self.mediaRanges = mediaRanges.filter {
            $0.isValid && !$0.isIndefinite && !$0.isEmpty && $0.duration > .zero
        }
    }

    init(segments: [AVAssetTrackSegment]) {
        self.init(mediaRanges: segments.compactMap { $0.isEmpty ? nil : $0.timeMapping.target })
    }

    static func load(for track: AVAssetTrack) async throws -> Self {
        Self(segments: try await track.load(.segments))
    }

    func isEmptyInterval(at time: CMTime) -> Bool {
        guard !mediaRanges.isEmpty, time.isValid, time.isNumeric else { return false }
        return !mediaRanges.contains { $0.containsTime(time) }
    }
}

final class VideoEffectsCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_32BGRA]
    ]
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ]
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709)!

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    static func allowsEmptyBackdrop(trackID: CMPersistentTrackID, sourceTrackIDs: [NSNumber],
                                    compositionTime: CMTime, coverage: VideoTrackCoverage) -> Bool {
        guard !sourceTrackIDs.contains(NSNumber(value: trackID)) else { return false }
        return coverage.isEmptyInterval(at: compositionTime)
    }

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        autoreleasepool {
            guard let instruction = request.videoCompositionInstruction as? VideoEffectsInstruction,
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: VideoEditError.missingVideo)
                return
            }
            let result: CIImage
            if let source = request.sourceFrame(byTrackID: instruction.layer.trackID) {
                result = instruction.render(source: CIImage(cvPixelBuffer: source), seconds: request.compositionTime.seconds)
            } else if Self.allowsEmptyBackdrop(trackID: instruction.layer.trackID,
                                               sourceTrackIDs: request.sourceTrackIDs,
                                               compositionTime: request.compositionTime,
                                               coverage: instruction.trackCoverage) {
                result = instruction.backdrop
            } else {
                request.finish(with: VideoEditError.missingVideo)
                return
            }
            let w = CGFloat(CVPixelBufferGetWidth(output)), h = CGFloat(CVPixelBufferGetHeight(output))
            let scaled = result.transformed(by: CGAffineTransform(scaleX: w / instruction.canvas.width, y: h / instruction.canvas.height))
            context.render(scaled, to: output, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: colorSpace)
            CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            request.finish(withComposedVideoFrame: output)
        }
    }
}
