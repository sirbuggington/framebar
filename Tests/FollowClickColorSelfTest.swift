import AVFoundation

@MainActor
enum FollowClickColorSelfTest {
    static func run(in folder: URL) async throws {
        let charts: [(String, [String: Any]?)] = [
            ("Rec709", RecordingSDR.properties),
            ("Untagged", nil),
            ("DisplayP3", [AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                           AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                           AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2])
        ]
        var failures: [String] = []
        for (name, properties) in charts {
            let file = folder.appendingPathComponent("Chart-\(name).mp4")
            // Untagged SD footage has no authoritative chroma matrix. The gray
            // ramp still measures the reported transfer-curve shift directly.
            let patches: [(UInt8, UInt8, UInt8)] = properties == nil ?
                [8, 18, 40, 63, 95, 130, 170, 201, 240].map { ($0, $0, $0) } : [
                    (18, 18, 18), (63, 63, 63), (130, 130, 130),
                    (201, 201, 201), (240, 240, 240), (174, 76, 82),
                    (64, 142, 93), (57, 95, 171), (212, 157, 114)
                ]
            try await VideoEditorSelfTest.writeBands(to: file, width: 192, height: 144, colorProperties: properties) { buffer, _ in
                CVPixelBufferLockBaseAddress(buffer, [])
                defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
                let bytes = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<144 {
                    for x in 0..<192 {
                        let (r, g, b) = patches[(y / 48) * 3 + x / 64]
                        let offset = y * rowBytes + x * 4
                        bytes[offset] = b
                        bytes[offset + 1] = g
                        bytes[offset + 2] = r
                        bytes[offset + 3] = 255
                    }
                }
            }
            try VideoCursorSidecar.write([.init(time: 1, x: 0.5, y: 0.5)], nextTo: file)
            let source = try await VideoEditorSource.load(file)
            guard let format = try await source.track.load(.formatDescriptions).first else {
                throw RecordingFailure("Color chart has no video format.")
            }
            for (tag, key) in [(kCMFormatDescriptionExtension_ColorPrimaries, AVVideoColorPrimariesKey),
                               (kCMFormatDescriptionExtension_TransferFunction, AVVideoTransferFunctionKey),
                               (kCMFormatDescriptionExtension_YCbCrMatrix, AVVideoYCbCrMatrixKey)] {
                guard CMFormatDescriptionGetExtension(format, extensionKey: tag) as? String == properties?[key] as? String else {
                    throw RecordingFailure("The generated \(name) chart has the wrong color tags.")
                }
            }
            let reference = try await samples(AVAssetImageGenerator(asset: source.asset), frame: 0)
            for (mode, blur) in [(VideoFocusMode.off, 0.0), (.smart, 0.0), (.smart, 1.0)] {
                var edit = VideoEditSettings()
                edit.focusMode = mode
                edit.motionBlur = blur
                let label = "\(name)-\(mode.rawValue)-\(Int(blur))"
                let preview = AVAssetImageGenerator(asset: source.asset)
                preview.videoComposition = try await source.composition(for: edit)
                let output = folder.appendingPathComponent(label).appendingPathExtension("mp4")
                let range = CMTimeRange(start: .zero, duration: source.duration)
                try await source.exportSession(edit: edit, range: range).export(to: output, as: .mp4)
                let exported = try LocalMovieAsset.open(output)
                let tracks = try await exported.loadTracks(withMediaType: .video)
                guard let description = try await tracks.first?.load(.formatDescriptions).first,
                      CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_TransferFunction) != nil,
                      mode != .smart || blur == 0 || RecordingSDR.tagged(description) else {
                    throw RecordingFailure("The \(label) export has missing or incorrect color tags.")
                }
                let movie = AVAssetImageGenerator(asset: exported)
                for (stage, generator) in [("preview", preview), ("export", movie)] {
                    var worst = 0
                    for frame in [3, 10, 16] { // Before the zoom, during the ramp and while holding the target.
                        let actual = try await samples(generator, frame: frame)
                        worst = max(worst, zip(reference, actual).map { abs($0 - $1) }.max() ?? 0)
                    }
                    if worst > 6 { failures.append("\(label) \(stage): \(worst)") }
                }
            }
        }
        guard failures.isEmpty else { throw RecordingFailure("The editor changed solid chart colors: " + failures.joined(separator: ", ")) }
    }

    private static func samples(_ generator: AVAssetImageGenerator, frame: Int) async throws -> [Int] {
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(value: Int64(frame), timescale: 12)).image
        // These samples remain inside the same patch at every zoom between 1 and 1.7.
        var values: [Int] = []
        for y in [0.10, 0.50, 0.90] {
            for x in [0.10, 0.50, 0.90] {
                values += try VideoEditorSelfTest.pixel(image, x: x, y: y).map(Int.init)
            }
        }
        return values
    }
}
