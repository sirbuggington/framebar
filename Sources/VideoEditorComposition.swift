import AppKit
import AVFoundation

enum LocalMovieAsset {
    static func open(_ url: URL) throws -> AVURLAsset {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        return AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
    }
}

enum VideoCanvasAspect: String, CaseIterable, Codable {
    case original = "Original"
    case wide = "Landscape · 16:9"
    case square = "Square · 1:1"
    case portrait = "Portrait · 9:16"

    func ratio(source: CGSize) -> CGFloat {
        switch self {
        case .original: return source.width / source.height
        case .wide: return 16.0 / 9
        case .square: return 1
        case .portrait: return 9.0 / 16
        }
    }
}

enum VideoCanvasColor: String, CaseIterable, Codable {
    case ink = "Ink", paper = "Paper", slate = "Slate", violet = "Violet", pine = "Pine"
    case dusk = "Dusk gradient", coast = "Coast gradient", custom = "Custom color"

    var color: CGColor {
        let rgb: (CGFloat, CGFloat, CGFloat)
        switch self {
        case .ink, .custom: rgb = (0.07, 0.08, 0.10)
        case .paper: rgb = (0.94, 0.93, 0.90)
        case .slate: rgb = (0.20, 0.28, 0.36)
        case .violet: rgb = (0.33, 0.24, 0.48)
        case .pine: rgb = (0.13, 0.30, 0.26)
        case .dusk: rgb = (0.25, 0.17, 0.45)
        case .coast: rgb = (0.10, 0.35, 0.43)
        }
        return CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
    }

    var gradientEnd: CGColor? {
        switch self {
        case .dusk: return CGColor(srgbRed: 0.94, green: 0.59, blue: 0.48, alpha: 1)
        case .coast: return CGColor(srgbRed: 0.62, green: 0.89, blue: 0.80, alpha: 1)
        default: return nil
        }
    }
}

enum VideoFocusMode: String, CaseIterable, Codable {
    case off = "Off", entire = "Entire clip", timed = "Time range", smart = "Follow clicks"
}

struct VideoEditSettings: Equatable {
    var aspect = VideoCanvasAspect.original
    var background = VideoCanvasColor.ink
    var customColor = VideoCanvasColor.ink.color
    var fillColor: CGColor { background == .custom ? customColor : background.color }
    var padding: CGFloat = 0
    var shadow: CGFloat = 0
    var motionBlur: Double = 0
    var focusMode = VideoFocusMode.off
    var zoom: CGFloat = 1.7
    var focus = CGPoint(x: 0.5, y: 0.5)
    var zoomIn: Double = 0
    var zoomOut: Double = 0
    var muted = false

    func layout(for source: CGSize, maximumEdge: CGFloat = 3840) -> VideoCanvasLayout {
        let ratio = aspect.ratio(source: source)
        let longest = min(maximumEdge, max(source.width, source.height))
        func even(_ value: CGFloat) -> CGFloat { max(2, (value / 2).rounded() * 2) }
        let size = ratio >= 1
            ? CGSize(width: even(longest), height: even(longest / ratio))
            : CGSize(width: even(longest * ratio), height: even(longest))
        let scale = min(size.width / source.width, size.height / source.height) * (1 - 2 * padding)
        let w = source.width * scale, h = source.height * scale
        return VideoCanvasLayout(canvas: size, picture: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2,
                                                               width: w, height: h), scale: scale)
    }
}

struct VideoCanvasLayout {
    let canvas: CGSize
    let picture: CGRect
    let scale: CGFloat
    var hasMargin: Bool { picture.minX >= 0.5 || picture.minY >= 0.5 }
}

struct VideoEditorSource {
    let asset: AVURLAsset
    let track: AVAssetTrack
    let audioTracks: [AVAssetTrack]
    let duration: CMTime
    let naturalSize: CGSize
    let orientation: CGAffineTransform
    let frameDuration: CMTime
    var videoCoverage: VideoTrackCoverage
    let clicks: [RecordingClick]

    static func load(_ url: URL) async throws -> VideoEditorSource {
        let asset = try LocalMovieAsset.open(url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoEditError.missingVideo
        }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        let (size, transform, minFrame, rate) = try await track.load(
            .naturalSize, .preferredTransform, .minFrameDuration, .nominalFrameRate
        )
        let displayed = CGRect(origin: .zero, size: size).applying(transform).standardized
        guard duration.seconds.isFinite, duration.seconds > 0,
              displayed.width.isFinite, displayed.height.isFinite,
              displayed.width >= 1, displayed.height >= 1 else {
            throw VideoEditError.missingVideo
        }
        let normalized = transform.concatenating(
            CGAffineTransform(translationX: -displayed.minX, y: -displayed.minY)
        )
        let frameDuration: CMTime
        if minFrame.seconds.isFinite && (1.0 / 60...1.0 / 8).contains(minFrame.seconds) {
            frameDuration = minFrame
        } else {
            let fps = rate.isFinite && rate > 0 ? min(60, max(8, Double(rate))) : 30
            frameDuration = CMTime(seconds: 1 / fps, preferredTimescale: 60000)
        }
        let coverage = (try? await VideoTrackCoverage.load(for: track)) ?? VideoTrackCoverage(mediaRanges: [])
        return Self(asset: asset, track: track, audioTracks: audio, duration: duration,
                    naturalSize: size, orientation: normalized, frameDuration: frameDuration,
                    videoCoverage: coverage, clicks: VideoCursorSidecar.read(url, duration: duration.seconds))
    }

    var displaySize: CGSize {
        CGRect(origin: .zero, size: naturalSize).applying(orientation).standardized.size
    }

    func composition(for edit: VideoEditSettings, maximumEdge: CGFloat = 3840) async throws -> AVVideoComposition {
        try Task.checkCancellation()
        let displayed = displaySize
        let layout = edit.layout(for: displayed, maximumEdge: maximumEdge)
        let canvas = layout.canvas, scale = layout.scale, origin = layout.picture.origin
        // The crop is expressed in the encoded track's coordinates. The focus is measured
        // on the upright picture, including for rotated and mirrored recordings.
        func geometry(_ zoom: CGFloat, _ focus: CGPoint) -> (CGAffineTransform, CGRect) {
            let visible = CGSize(width: displayed.width / zoom, height: displayed.height / zoom)
            let crop = CGRect(x: min(displayed.width - visible.width, max(0, displayed.width * focus.x - visible.width / 2)),
                              y: min(displayed.height - visible.height, max(0, displayed.height * focus.y - visible.height / 2)),
                              width: visible.width, height: visible.height)
            let transform = orientation
                .concatenating(CGAffineTransform(scaleX: scale * zoom, y: scale * zoom))
                .concatenating(CGAffineTransform(translationX: origin.x - crop.minX * scale * zoom,
                                                y: origin.y - crop.minY * scale * zoom))
            return (transform, crop.applying(orientation.inverted()).standardized)
        }
        var keys: [(time: CMTime, zoom: CGFloat, focus: CGPoint)] = []
        func key(_ second: Double, _ zoom: CGFloat, _ focus: CGPoint) {
            let t = CMTimeMinimum(duration, CMTime(seconds: max(0, second), preferredTimescale: 60000))
            // Two floating-point endpoints at a shared boundary can quantize a tick apart.
            if let last = keys.last, t <= last.time { keys[keys.count - 1] = (last.time, zoom, focus) }
            else { keys.append((t, zoom, focus)) }
        }
        func transition(_ start: Double, _ end: Double, from a: CGFloat, to b: CGFloat,
                        from p: CGPoint, to q: CGPoint) {
            key(start, a, p)
            for i in 1...8 {
                let t = Double(i) / 8
                let s = CGFloat(t * t * (3 - 2 * t))
                key(start + (end - start) * t, a + (b - a) * s,
                    CGPoint(x: p.x + (q.x - p.x) * s, y: p.y + (q.y - p.y) * s))
            }
        }
        key(0, edit.focusMode == .entire ? edit.zoom : 1, edit.focus)
        if edit.focusMode == .timed {
            let start = max(0, min(duration.seconds, edit.zoomIn))
            let end = max(start, min(duration.seconds, edit.zoomOut))
            let ramp = min(0.28, (end - start) / 2)
            if ramp > 0 {
                transition(start, start + ramp, from: 1, to: edit.zoom, from: edit.focus, to: edit.focus)
                transition(end - ramp, end, from: edit.zoom, to: 1, from: edit.focus, to: edit.focus)
            }
        } else if edit.focusMode == .smart {
            try FollowClickMotion.appendKeys(clicks: clicks, zoom: edit.zoom, duration: duration.seconds, emit: key)
        }
        // Adjacent ramps are explicitly bounded. No open-ended transform intersects the next ramp.
        if let last = keys.last, last.time < duration { keys.append((duration, last.zoom, last.focus)) }
        let result = AVMutableVideoComposition()
        result.renderSize = canvas
        result.frameDuration = frameDuration
        let exposure = (edit.focusMode == .timed || edit.focusMode == .smart) ? edit.motionBlur * frameDuration.seconds : 0
        let shadow = layout.hasMargin ? edit.shadow : 0
        let gradient = layout.hasMargin ? edit.background.gradientEnd : nil
        let usesEffects = shadow > 0 || gradient != nil || exposure > 0
        if usesEffects {
            result.customVideoCompositorClass = VideoEffectsCompositor.self
            result.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
            result.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
            result.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        }

        // AVFoundation slows down sharply as ramps accumulate on a single layer.
        // Each instruction owns a short stretch of the same continuous path.
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        let last = keys.count - 1
        for first in stride(from: 0, to: last, by: 64) {
            try Task.checkCancellation()
            let end = min(first + 64, last)
            let range = CMTimeRange(start: keys[first].time, end: keys[end].time)
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            var lower = first, upper = end
            if exposure > 0 {
                // The shutter samples both sides of an instruction boundary.
                while lower > 0 && keys[lower].time.seconds > range.start.seconds - exposure / 2 { lower -= 1 }
                while upper < last && keys[upper].time.seconds <= range.end.seconds + exposure / 2 { upper += 1 }
            }
            var (from, fromCrop) = geometry(keys[lower].zoom, keys[lower].focus)
            for i in (lower + 1)...upper {
                let key = keys[i]
                let (to, toCrop) = geometry(key.zoom, key.focus)
                let interval = CMTimeRange(start: keys[i - 1].time, end: key.time)
                layer.setTransformRamp(fromStart: from, toEnd: to, timeRange: interval)
                layer.setCropRectangleRamp(fromStartCropRectangle: fromCrop, toEndCropRectangle: toCrop, timeRange: interval)
                (from, fromCrop) = (to, toCrop)
            }
            if usesEffects {
                // A frame just before the boundary can round onto the last ramp's exclusive end.
                layer.setTransform(from, at: keys[upper].time)
                instructions.append(VideoEffectsInstruction(layer: layer, range: range, duration: duration.seconds, coverage: videoCoverage, source: naturalSize,
                    canvas: canvas, picture: layout.picture, color: edit.fillColor, gradientEnd: gradient,
                    shadow: shadow, exposure: exposure))
            } else {
                let instruction = AVMutableVideoCompositionInstruction()
                instruction.timeRange = range
                instruction.layerInstructions = [layer]
                instruction.backgroundColor = edit.fillColor
                instructions.append(instruction)
            }
        }
        result.instructions = instructions
        return result
    }

    func exportSession(edit: VideoEditSettings, range: CMTimeRange, maximumEdge: CGFloat = 3840,
                       quality: RecordingQuality = .automatic) async throws -> AVAssetExportSession {
        let video = try await composition(for: edit, maximumEdge: maximumEdge)
        guard let session = quality.exportSession(asset: asset, size: video.renderSize, fps: 1 / frameDuration.seconds,
                                                   duration: range.duration.seconds, audioTracks: audioTracks.count)
        else { throw VideoEditError.exportUnavailable }
        session.videoComposition = video
        session.timeRange = range
        if edit.muted {
            let mix = AVMutableAudioMix()
            mix.inputParameters = audioTracks.map { track in
                let input = AVMutableAudioMixInputParameters(track: track)
                input.setVolume(0, at: .zero)
                return input
            }
            session.audioMix = mix
        }
        return session
    }
}

enum VideoEditError: LocalizedError {
    case missingVideo, exportUnavailable
    var errorDescription: String? {
        switch self {
        case .missingVideo: return "This file does not contain a playable video track."
        case .exportUnavailable: return "This video could not be converted to MP4."
        }
    }
}
