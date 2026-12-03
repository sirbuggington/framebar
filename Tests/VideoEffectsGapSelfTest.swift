import AVFoundation
import CoreGraphics

@MainActor
enum VideoEffectsGapSelfTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "Video effects gap test: " + message }
        init(_ message: String) { self.message = message }
    }

    static func run(in folder: URL) async throws {
        let work = folder.appendingPathComponent("TrackGaps-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: work) }

        let baseVideo = work.appendingPathComponent("Bands2s.mp4")
        try await VideoEditorSelfTest.writeBands(to: baseVideo, frameCount: 24)
        let baseAudio = work.appendingPathComponent("Tone5s.m4a")
        try writeAACTone(to: baseAudio, durationSeconds: 5)

        let original = try LocalMovieAsset.open(baseVideo)
        let sound = try LocalMovieAsset.open(baseAudio)
        defer { withExtendedLifetime((original, sound)) {} }
        guard let videoTrack = try await original.loadTracks(withMediaType: .video).first,
              let audioTrack = try await sound.loadTracks(withMediaType: .audio).first else {
            throw Failure("Could not load generated fixture tracks.")
        }

        // 1. Soundtrack begins before video (0..1s) and outlasts video (3..5s): audio 0..5s, video 1..3s.
        let offsetMovie = work.appendingPathComponent("OffsetTracks.mov")
        try await muxMovie(to: offsetMovie, audioTrack: audioTrack, audioDuration: 5, videoTrack: videoTrack,
                           videoPlacements: [(at: 1, duration: 2)])
        try VideoCursorSidecar.write([.init(time: 1.6, x: 0.9, y: 0.5)], nextTo: offsetMovie)

        let offsetSource = try await VideoEditorSource.load(offsetMovie)
        let offsetCoverage = offsetSource.videoCoverage
        try verifyCoverage(offsetCoverage, emptyAt: [0.0, 0.5, 3.0, 4.5], coveredAt: [1.0, 1.6, 2.9])

        var edit = VideoEditSettings()
        edit.focusMode = .smart
        edit.zoom = 2
        edit.motionBlur = 0.5
        edit.background = .paper

        // Export with Follow clicks + motion blur across leading and trailing audio-only intervals.
        let offsetExport = work.appendingPathComponent("OffsetBlur.mp4")
        let fullRange = CMTimeRange(start: .zero, duration: offsetSource.duration)
        let offsetSession = try await offsetSource.exportSession(edit: edit, range: fullRange)
        try await offsetSession.export(to: offsetExport, as: .mp4)
        try await verifyExportedAsset(offsetExport, expectedDuration: offsetSource.duration.seconds,
                                      paperTimes: [0.5], targetTime: 1.6, targetColor: .blue,
                                      decodableTimes: [0.5, 1.6, 4.5],
                                      audibleWindows: [(0.1, 0.8), (3.5, 0.8)])

        // Preview frames with real track coverage attached across leading, active, and trailing intervals.
        let previewComp = try await offsetSource.composition(for: edit)
        let preview = imageGenerator(for: offsetSource.asset, composition: previewComp)
        try await verifyPixel(preview, at: 0.5, is: .paper)
        try await verifyPixel(preview, at: 1.6, is: .blue)
        try await verifyPixel(preview, at: 4.5, is: .paper)

        // Trimmed export crossing the leading gap boundary with track coverage attached.
        let trimmedExport = work.appendingPathComponent("OffsetTrimmedBlur.mp4")
        let trimRange = CMTimeRange(start: seconds(0.5), duration: seconds(3.0))
        let trimSession = try await offsetSource.exportSession(edit: edit, range: trimRange)
        try await trimSession.export(to: trimmedExport, as: .mp4)
        try await verifyExportedAsset(trimmedExport, expectedDuration: 3.0,
                                      paperTimes: [0.25], targetTime: 1.1, targetColor: .blue,
                                      decodableTimes: [0.25, 1.1, 2.75],
                                      audibleWindows: [(0.1, 0.4), (2.2, 0.5)])

        // 2. Soundtrack outlasts video only (audio 0..5s, video 0..2s).
        let trailingMovie = work.appendingPathComponent("TrailingAudio.mov")
        try await muxMovie(to: trailingMovie, audioTrack: audioTrack, audioDuration: 5, videoTrack: videoTrack,
                           videoPlacements: [(at: 0, duration: 2)])
        try VideoCursorSidecar.write([.init(time: 0.8, x: 0.1, y: 0.5)], nextTo: trailingMovie)

        let trailingSource = try await VideoEditorSource.load(trailingMovie)
        let trailingCoverage = trailingSource.videoCoverage
        try verifyCoverage(trailingCoverage, emptyAt: [2.0, 4.2], coveredAt: [0.0, 0.8, 1.9])

        let trailingExport = work.appendingPathComponent("TrailingBlur.mp4")
        let trailingSession = try await trailingSource.exportSession(
            edit: edit, range: CMTimeRange(start: .zero, duration: trailingSource.duration)
        )
        try await trailingSession.export(to: trailingExport, as: .mp4)
        try await verifyExportedAsset(trailingExport, expectedDuration: trailingSource.duration.seconds,
                                      paperTimes: [], targetTime: 0.8, targetColor: .red,
                                      decodableTimes: [0.8, 4.2],
                                      audibleWindows: [(0.2, 0.8), (3.2, 0.8)])

        let trailingComp = try await trailingSource.composition(for: edit)
        let trailingPreview = imageGenerator(for: trailingSource.asset, composition: trailingComp)
        try await verifyPixel(trailingPreview, at: 0.8, is: .red)
        try await verifyPixel(trailingPreview, at: 4.2, is: .paper)

        // 3. Internal empty gap (audio 0..3s, video 0..1s and 2..3s).
        let internalGapMovie = work.appendingPathComponent("InternalGap.mov")
        try await muxMovie(to: internalGapMovie, audioTrack: audioTrack, audioDuration: 3, videoTrack: videoTrack,
                           videoPlacements: [(at: 0, duration: 1), (at: 2, duration: 1)])
        let internalSource = try await VideoEditorSource.load(internalGapMovie)
        let internalCoverage = internalSource.videoCoverage
        try verifyCoverage(internalCoverage, emptyAt: [1.0, 1.5], coveredAt: [0.5, 2.5])

        var blurEdit = VideoEditSettings()
        blurEdit.focusMode = .timed
        blurEdit.zoomIn = 0.2
        blurEdit.zoomOut = 2.8
        blurEdit.zoom = 1
        blurEdit.motionBlur = 0.5
        blurEdit.background = .paper
        let internalComp = try await internalSource.composition(for: blurEdit)
        let internalPreview = imageGenerator(for: internalSource.asset, composition: internalComp)
        try await verifyPixel(internalPreview, at: 0.5, is: .green)
        try await verifyPixel(internalPreview, at: 1.5, is: .paper)
        try await verifyPixel(internalPreview, at: 2.5, is: .green)

        // 4. Real missing picture must still fail instead of silently painting backdrop.
        try verifyEmptyPolicy(trackID: offsetSource.track.trackID, coverage: offsetCoverage)

        // End-to-end compositor rejection: at 0.5s AVFoundation delivers no frame; when coverage
        // claims the track covers 0..5s (or has no playable segments at all), rendering must fail.
        for (label, coverage) in [
            ("covered interval", VideoTrackCoverage(mediaRanges: [fullRange])),
            ("empty track coverage", VideoTrackCoverage(mediaRanges: []))
        ] {
            var strictSource = offsetSource
            strictSource.videoCoverage = coverage
            let strictComp = try await strictSource.composition(for: edit)
            let strictPreview = imageGenerator(for: offsetSource.asset, composition: strictComp)
            do {
                _ = try await strictPreview.image(at: seconds(0.5))
                throw Failure("Missing frame during \(label) rendered a blank frame instead of failing.")
            } catch let failure as Failure {
                throw failure
            } catch {
                // Expected: VideoEffectsCompositor finished with VideoEditError.missingVideo.
            }
        }
    }

    private enum ExpectedColor { case red, green, blue, paper }

    private static func seconds(_ value: Double) -> CMTime {
        CMTime(seconds: value, preferredTimescale: 600)
    }

    private static func writeAACTone(to url: URL, durationSeconds: Int) throws {
        let rate = 44_100
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(durationSeconds * rate)),
              let channel = samples.floatChannelData?[0] else {
            throw Failure("Cannot allocate test AAC buffer.")
        }
        samples.frameLength = samples.frameCapacity
        for i in 0..<Int(samples.frameLength) {
            channel[i] = Float(0.2 * sin(2 * Double.pi * 440 * Double(i) / Double(rate)))
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96_000
        ]
        try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            .write(from: samples)
    }

    private static func muxMovie(to url: URL, audioTrack: AVAssetTrack, audioDuration: Double,
                                 videoTrack: AVAssetTrack,
                                 videoPlacements: [(at: Double, duration: Double)]) async throws {
        let mux = AVMutableComposition()
        guard let a = mux.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let v = mux.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure("Cannot create mux tracks.")
        }
        try a.insertTimeRange(CMTimeRange(start: .zero, duration: seconds(audioDuration)), of: audioTrack, at: .zero)
        for placement in videoPlacements {
            try v.insertTimeRange(CMTimeRange(start: .zero, duration: seconds(placement.duration)),
                                  of: videoTrack, at: seconds(placement.at))
        }
        guard let exporter = AVAssetExportSession(asset: mux, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure("Cannot create passthrough exporter for gap fixture.")
        }
        try await exporter.export(to: url, as: .mov)
    }

    private static func imageGenerator(for asset: AVAsset, composition: AVVideoComposition? = nil) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.videoComposition = composition
        return generator
    }

    private static func verifyCoverage(_ coverage: VideoTrackCoverage,
                                       emptyAt emptyTimes: [Double],
                                       coveredAt coveredTimes: [Double]) throws {
        for t in emptyTimes where !coverage.isEmptyInterval(at: seconds(t)) {
            throw Failure("Expected \(t)s to be classified as an empty video interval.")
        }
        for t in coveredTimes where coverage.isEmptyInterval(at: seconds(t)) {
            throw Failure("Expected \(t)s to be classified as covered by video.")
        }
    }

    private static func verifyEmptyPolicy(trackID: CMPersistentTrackID, coverage: VideoTrackCoverage) throws {
        let present = [NSNumber(value: trackID)]
        let absent: [NSNumber] = []
        guard !VideoEffectsCompositor.allowsEmptyBackdrop(trackID: trackID, sourceTrackIDs: present,
                                                          compositionTime: seconds(0.5), coverage: coverage),
              !VideoEffectsCompositor.allowsEmptyBackdrop(trackID: trackID, sourceTrackIDs: absent,
                                                          compositionTime: seconds(1.6), coverage: coverage),
              !VideoEffectsCompositor.allowsEmptyBackdrop(trackID: trackID, sourceTrackIDs: absent,
                                                          compositionTime: seconds(0.5),
                                                          coverage: VideoTrackCoverage(mediaRanges: [])),
              !VideoEffectsCompositor.allowsEmptyBackdrop(trackID: trackID, sourceTrackIDs: absent,
                                                          compositionTime: .invalid, coverage: coverage),
              VideoEffectsCompositor.allowsEmptyBackdrop(trackID: trackID, sourceTrackIDs: absent,
                                                         compositionTime: seconds(0.5), coverage: coverage),
              VideoEffectsCompositor.allowsEmptyBackdrop(trackID: trackID, sourceTrackIDs: absent,
                                                         compositionTime: seconds(4.5), coverage: coverage) else {
            throw Failure("Empty-interval policy failed to separate audio-only gaps from missing source frames.")
        }
    }

    private static func verifyPixel(_ generator: AVAssetImageGenerator, at time: Double,
                                    is expected: ExpectedColor) async throws {
        let image = try await generator.image(at: seconds(time)).image
        let rgb = try VideoEditorSelfTest.pixel(image, x: 0.5, y: 0.5).map(Int.init)
        let matches: Bool
        switch expected {
        case .red: matches = rgb[0] > max(rgb[1], rgb[2]) + 60
        case .green: matches = rgb[1] > max(rgb[0], rgb[2]) + 60
        case .blue: matches = rgb[2] > max(rgb[0], rgb[1]) + 60
        case .paper: matches = rgb.allSatisfy { $0 > 185 }
        }
        guard matches else {
            throw Failure("Unexpected center pixel \(rgb) at \(time)s (expected \(expected)).")
        }
    }

    private static func verifyExportedAsset(_ url: URL, expectedDuration: Double,
                                            paperTimes: [Double], targetTime: Double,
                                            targetColor: ExpectedColor, decodableTimes: [Double],
                                            audibleWindows: [(start: Double, duration: Double)]) async throws {
        let asset = try LocalMovieAsset.open(url)
        let duration = try await asset.load(.duration).seconds
        guard abs(duration - expectedDuration) <= 0.15 else {
            throw Failure("Exported duration \(duration)s did not preserve expected \(expectedDuration)s.")
        }
        guard try await asset.loadTracks(withMediaType: .video).first != nil else {
            throw Failure("Exported movie has no video track.")
        }
        let generator = imageGenerator(for: asset)
        for t in decodableTimes {
            _ = try await generator.image(at: seconds(t))
        }
        for t in paperTimes {
            try await verifyPixel(generator, at: t, is: .paper)
        }
        try await verifyPixel(generator, at: targetTime, is: targetColor)
        for window in audibleWindows {
            let range = CMTimeRange(start: seconds(window.start), duration: seconds(window.duration))
            let tone = try await VideoEditorSelfTest.measureAudio(url, range: range)
            guard let tone, tone.rms > 0.05, tone.cycles > 20 else {
                throw Failure("Export lost soundtrack audio in \(window.start)...\(window.start + window.duration)s.")
            }
        }
    }
}
