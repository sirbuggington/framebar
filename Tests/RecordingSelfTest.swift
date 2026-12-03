import AVFoundation
import CoreImage
import ImageIO
import ScreenCaptureKit

@MainActor
enum RecordingSelfTest {
    static func run() async throws {
        let elapsed = CMTime(value: 3, timescale: 2)
        guard RecordingClock.firstFrame(requestedAt: 10, callbackAt: 12, elapsed: elapsed) == 10.5,
              RecordingClock.firstFrame(requestedAt: 11.75, callbackAt: 12, elapsed: elapsed) == 11.75,
              RecordingClock.firstFrame(requestedAt: 10, callbackAt: 12, elapsed: .invalid) == 12 else {
            throw RecordingFailure("A writer callback placed the recording before its start request or lost its elapsed media.")
        }
        var rejected = RecordingWriterState.starting
        guard rejected.rejectedStart(), rejected.isTerminal, !rejected.awaitingWriter,
              !rejected.didStart(), !rejected.permitsImport else {
            throw RecordingFailure("A rejected screen start was left waiting for a writer.")
        }
        var began = RecordingWriterState.starting
        guard began.didStart(), !began.didStart(), !began.rejectedStart(), began.awaitingWriter,
              !began.permitsImport, began.acknowledge(success: true), began.permitsImport else {
            throw RecordingFailure("A real recording lost its required finalization after a late start error.")
        }
        var pending = RecordingWriterState.writing
        guard !pending.permitsImport, !pending.isTerminal, pending.acknowledge(success: false),
              pending.isTerminal, !pending.permitsImport, !pending.acknowledge(success: true) else {
            throw RecordingFailure("An unfinished or failed writer could publish its movie.")
        }
        var completed = RecordingWriterState.writing
        guard completed.acknowledge(success: true), completed.permitsImport,
              !completed.acknowledge(success: false) else {
            throw RecordingFailure("A completed writer did not accept exactly one final callback.")
        }
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("FramebarRecordingTest-" + UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: folder) }
        try await checkRecordingStartup(in: folder)
        try await checkCameraDiscard(in: folder)
        try checkCameraRecovery()
        let partial = folder.appendingPathComponent("Unfinished.mov")
        guard !RecordingController.hasRecoverableFile(in: folder) else {
            throw RecordingFailure("Empty startup failures should not offer a recovery folder.")
        }
        try Data().write(to: partial)
        guard !RecordingController.hasRecoverableFile(in: folder) else {
            throw RecordingFailure("An empty startup file was treated as a recording.")
        }
        try Data([1]).write(to: partial)
        guard RecordingController.hasRecoverableFile(in: folder) else {
            throw RecordingFailure("An unfinished nonempty recording was discarded.")
        }
        let bands = folder.appendingPathComponent("Bands.mov")
        try checkCameraStop(url: bands)
        let composite = folder.appendingPathComponent("Composite.mp4")
        let gif = folder.appendingPathComponent("Composite.gif")
        try await VideoEditorSelfTest.writeBands(to: bands)
        try await RecordingQualitySelfTest.run(folder: folder, still: bands)
        try await checking("Static-screen camera test") { try await checkStaticScreenCamera(bands: bands, folder: folder) }
        try await checkStyles(bands: bands, folder: folder)
        try await checkRotatedGIFs(bands: bands, folder: folder)
        guard RecordingCamera.presets(for: 3840).first == .hd4K3840x2160,
              RecordingCamera.presets(for: 1920).first == .hd1920x1080,
              RecordingCamera.presets(for: 500).first == .vga640x480 else {
            throw RecordingFailure("Camera capture did not request a resolution suitable for its recorded size.")
        }
        let original = try Data(contentsOf: bands)
        // The camera starts half a second after the screen. Its narrow red band
        // should appear over the screen's blue band only in the lower right.
        try await RecordingExport.inset(screen: bands, camera: .init(url: bands, startUptime: 10.5),
                                        screenStart: 10, fps: 12, destination: composite)
        let asset = AVURLAsset(url: composite)
        try await verifySDR(asset)
        let duration = try await asset.load(.duration).seconds
        guard abs(duration - 3) < 0.09 else { throw RecordingFailure("The camera inset changed the screen duration.") }
        let provider = AVAssetImageGenerator(asset: asset)
        provider.requestedTimeToleranceBefore = .zero
        provider.requestedTimeToleranceAfter = .zero
        let before = try await provider.image(at: CMTime(value: 3, timescale: 12)).image
        let after = try await provider.image(at: CMTime(value: 12, timescale: 12)).image
        try verify(before, y: 0.86, red: false)
        try verify(after, y: 0.86, red: true)
        try verify(after, y: 0.10, red: false)
        let alternative = folder.appendingPathComponent("Top Left.mp4")
        try await RecordingExport.inset(screen: bands, camera: .init(url: bands, startUptime: 10),
                                        screenStart: 10, fps: 12, position: .topLeft, size: .large,
                                        destination: alternative)
        let alternativeFrame = try await AVAssetImageGenerator(asset: AVURLAsset(url: alternative))
            .image(at: CMTime(value: 1, timescale: 1)).image
        let topLeft = try VideoEditorSelfTest.pixel(alternativeFrame, x: 0.18, y: 0.14)
        guard Int(topLeft[1]) > Int(topLeft[0]) + 80 else {
            throw RecordingFailure("The selected camera corner or size did not apply.")
        }
        let full = folder.appendingPathComponent("Full camera.mp4")
        try await RecordingExport.inset(screen: bands, camera: .init(url: bands, startUptime: 10.5),
                                        screenStart: 10, fps: 12, position: .fullFrame, destination: full)
        let fullFrames = AVAssetImageGenerator(asset: AVURLAsset(url: full))
        fullFrames.requestedTimeToleranceBefore = .zero
        fullFrames.requestedTimeToleranceAfter = .zero
        let gap = try await fullFrames.image(at: CMTime(value: 3, timescale: 12)).image
        let dark = try VideoEditorSelfTest.pixel(gap, x: 0.1, y: 0.2)
        guard dark.allSatisfy({ $0 < 35 }) else {
            throw RecordingFailure("Full-frame camera exposed the screen before camera video began.")
        }
        var gifProgress = [Int]()
        var finalizedGIF = false
        var display = MovieProgressDisplay()
        let encode = MovieProgress { stage, fraction in
            if let percent = display.measured(fraction) { gifProgress.append(percent) }
            else if stage == "Finishing GIF" { finalizedGIF = true }
        }.part(0.5...1, "Creating GIF")
        try await RecordingExport.gif(from: composite, to: gif, fps: 6, progress: encode)
        guard gifProgress.first == 50, gifProgress.last == 99, gifProgress.count > 10,
              gifProgress == gifProgress.sorted(), finalizedGIF,
              display.measured(0.8) == 99, display.measured(nil) == nil else {
            throw RecordingFailure("The GIF save did not show measured progress up to finalization.")
        }
        guard let images = CGImageSourceCreateWithURL(gif as CFURL, nil),
              CGImageSourceGetCount(images) == 18,
              let first = CGImageSourceCreateImageAtIndex(images, 0, nil),
              let later = CGImageSourceCreateImageAtIndex(images, 6, nil) else {
            throw RecordingFailure("The GIF did not contain the expected frames.")
        }
        try verify(first, y: 0.86, red: false)
        try verify(later, y: 0.86, red: true)
        var playback = 0.0
        for i in 0..<CGImageSourceGetCount(images) {
            let info = CGImageSourceCopyPropertiesAtIndex(images, i, nil) as? [String: Any]
            let timing = info?[kCGImagePropertyGIFDictionary as String] as? [String: Any]
            guard let delay = timing?[kCGImagePropertyGIFUnclampedDelayTime as String] as? Double ??
                              timing?[kCGImagePropertyGIFDelayTime as String] as? Double else {
                throw RecordingFailure("A GIF frame has no playback time.")
            }
            playback += delay
        }
        guard abs(playback - 3) <= 0.02 else { throw RecordingFailure("The GIF playback duration changed.") }
        guard try Data(contentsOf: bands) == original else { throw RecordingFailure("Export changed the source video.") }
    }

    private static func checkRecordingStartup(in folder: URL) async throws {
        let denial = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        let deniedRecovery = RecordingRecoveryError(folder: folder, reason: "Recovered screen movie", cause: denial)
        guard CapturePermission.blocked(by: deniedRecovery) == .screen, deniedRecovery.folder == folder else {
            throw RecordingFailure("A screen denial hid the recovery folder or lost the path to Permissions.")
        }
        for (code, option) in [(SCStreamError.Code.failedToStartMicrophoneCapture, "Microphone"),
                               (.failedToStartAudioCapture, "System audio")] {
            let failure = NSError(domain: SCStreamErrorDomain, code: code.rawValue)
            let recovery = RecordingRecoveryError(folder: folder, reason: "Recovered screen movie", cause: failure)
            let guidance = RecordingController.recordingIssue(failure)
            guard CapturePermission.blocked(by: recovery) == nil, CapturePermission.blocked(by: guidance) == nil,
                  guidance.localizedDescription.contains("turn off " + option) else {
                throw RecordingFailure("An unavailable audio input was reported as denied or had no recording guidance.")
            }
        }
        var stream = RecordingStreamStartup()
        guard !stream.ready(writer: .writing, stopping: false) else {
            throw RecordingFailure("An early writer callback could activate the camera before screen authorization.")
        }
        stream.resolved(success: false)
        guard !stream.ready(writer: .writing, stopping: false) else {
            throw RecordingFailure("A refused screen recording could activate the camera.")
        }
        stream.resolved(success: true)
        guard stream.ready(writer: .writing, stopping: false), !stream.ready(writer: .starting, stopping: false),
              !stream.ready(writer: .writing, stopping: true) else {
            throw RecordingFailure("A camera could start without a live writer or after a pending stop.")
        }
        let camera = RecordingCamera(url: folder.appendingPathComponent("Unused.mov"), targetEdge: 640)
        camera.preventNewRecording()
        do {
            try await camera.start()
            throw RecordingFailure("Camera startup continued after the recording stopped.")
        } catch is CancellationError {}
        guard !camera.awaitsWriter else { throw RecordingFailure("A canceled camera claimed a file writer.") }
        guard !RecordingController.permitsScreenFallback(camera: true, position: .fullFrame),
              RecordingController.permitsScreenFallback(camera: true, position: .bottomRight),
              RecordingController.permitsScreenFallback(camera: false, position: .fullFrame) else {
            throw RecordingFailure("A stopped full-frame camera recording could publish the private screen to History.")
        }
    }

    private static func verify(_ image: CGImage, y: Double, red: Bool) throws {
        let rgb = try VideoEditorSelfTest.pixel(image, x: 0.78, y: y)
        let dominant = red ? 0 : 2
        let other = red ? 2 : 0
        guard Int(rgb[dominant]) > Int(rgb[other]) + 80 else {
            throw RecordingFailure("Expected a \(red ? "red" : "blue") pixel at x=0.78, y=\(y). Measured RGB \(rgb).")
        }
    }

    private static func checking(_ stage: String, _ work: () async throws -> Void) async throws {
        do { try await work() }
        catch {
            let issue = error as NSError
            let cause = (issue.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (\($0.domain) \($0.code))" } ?? ""
            throw RecordingFailure("\(stage) failed. \(issue.localizedDescription) (\(issue.domain) \(issue.code))" + cause)
        }
    }

    private static func checkCameraStop(url: URL) throws {
        let success = NSError(domain: AVFoundationErrorDomain, code: -11818,
                              userInfo: [AVErrorRecordingSuccessfullyFinishedKey: true])
        let early = try RecordingCameraClip.finished(url: url, began: 1, ended: 2, stopping: false, error: success)
        let normal = try RecordingCameraClip.finished(url: url, began: 1, ended: 2, stopping: true, error: nil)
        guard early.atRequestedStop(3).interruption?.error as NSError? == success,
              early.atRequestedStop(2.04).interruption == nil, normal.interruption == nil else {
            throw RecordingFailure("A playable camera interruption was lost or a normal stop was reported as a failure.")
        }
        do {
            _ = try RecordingCameraClip.finished(url: url, began: 1, ended: 2, stopping: true,
                                                 error: NSError(domain: AVFoundationErrorDomain, code: -11821))
            throw RecordingFailure("The camera accepted an unsuccessfully finalized file.")
        } catch let issue as NSError where issue.domain == AVFoundationErrorDomain && issue.code == -11821 {}
    }

    private struct MovieTiming: CustomStringConvertible {
        let duration: Double
        let video: CMTimeRange
        let audio: CMTimeRange

        init(_ asset: AVAsset) async throws {
            duration = try await asset.load(.duration).seconds
            let videos = try await asset.loadTracks(withMediaType: .video)
            let sounds = try await asset.loadTracks(withMediaType: .audio)
            guard videos.count == 1, sounds.count == 1 else {
                throw RecordingFailure("Expected one picture and one sound track. Found \(videos.count) and \(sounds.count) in \(duration) seconds.")
            }
            video = try await videos[0].load(.timeRange)
            audio = try await sounds[0].load(.timeRange)
        }

        var description: String {
            String(format: "movie %.4fs, picture %.4f–%.4fs, sound %.4f–%.4fs",
                   duration, video.start.seconds, video.end.seconds, audio.start.seconds, audio.end.seconds)
        }

        func verifyCameraOutput(_ output: URL) async throws {
            let rendered = try await MovieTiming(LocalMovieAsset.open(output))
            // Allow for MP4 track timescale rounding, well below one AAC packet.
            let tolerance = 0.003
            guard abs(rendered.duration - duration) < tolerance, abs(rendered.video.start.seconds) < tolerance,
                  abs(rendered.video.end.seconds - duration) < tolerance,
                  abs(rendered.audio.start.seconds - audio.start.seconds) < tolerance,
                  abs(rendered.audio.end.seconds - audio.end.seconds) < tolerance else {
                throw RecordingFailure("Camera export changed the timeline. Source \(self). Result \(rendered).")
            }
            for start in [audio.start.seconds + 0.015, audio.end.seconds - 0.045] {
                let window = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                         duration: CMTime(value: 30, timescale: 1_000))
                let tone = try await VideoEditorSelfTest.measureAudio(output, range: window)
                guard let tone, tone.rms > 0.07, (10...16).contains(tone.cycles) else {
                    throw RecordingFailure("Expected 440 Hz sound at \(start)s. Measured \(String(describing: tone)). Result \(rendered).")
                }
            }
        }
    }

    private static func checkStaticScreenCamera(bands: URL, folder: URL) async throws {
        // The screen becomes static after 1/4 second, its audio continues
        // for a second, and the camera appears halfway through that second.
        let sound = folder.appendingPathComponent("Generated audio.m4a")
        let rate = 48_000
        let audioFile = try AVAudioFile(forWriting: sound, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1
        ])
        guard let samples = AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: AVAudioFrameCount(rate)),
              let channel = samples.floatChannelData?[0] else { throw RecordingFailure("Could not create the audio fixture.") }
        samples.frameLength = samples.frameCapacity
        for index in 0..<rate { channel[index] = Float(0.2 * sin(2 * .pi * 440 * Double(index) / Double(rate))) }
        try audioFile.write(from: samples)
        audioFile.close()

        let timeline = AVMutableComposition()
        let screenAsset = try LocalMovieAsset.open(bands)
        let soundAsset = try LocalMovieAsset.open(sound)
        defer { withExtendedLifetime((screenAsset, soundAsset)) {} }
        guard let screenSource = try await screenAsset.loadTracks(withMediaType: .video).first,
              let audioSource = try await soundAsset.loadTracks(withMediaType: .audio).first,
              let picture = timeline.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = timeline.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let export = AVAssetExportSession(asset: timeline, presetName: AVAssetExportPresetPassthrough) else {
            throw RecordingFailure("Could not assemble the static-screen fixture.")
        }
        try await checking("Adding generated picture and sound to the fixture") {
            try picture.insertTimeRange(.init(start: .zero, duration: .init(value: 1, timescale: 4)), of: screenSource, at: .zero)
            try audio.insertTimeRange(try await audioSource.load(.timeRange), of: audioSource, at: .zero)
        }
        let screen = folder.appendingPathComponent("Static screen.mp4")
        try await checking("Writing the static-screen fixture") { try await export.export(to: screen, as: .mp4) }
        let fixture = try LocalMovieAsset.open(screen)
        let sourceTiming = try await MovieTiming(fixture)
        guard abs(sourceTiming.video.end.seconds - 0.25) < 0.003,
              sourceTiming.audio.start.seconds < 0.003, sourceTiming.audio.end.seconds > 0.95 else {
            throw RecordingFailure("The static-screen fixture has the wrong lengths. Measured \(sourceTiming).")
        }

        let output = folder.appendingPathComponent("Static screen with camera.mp4")
        var renderUpdates = [Double]()
        var audioUpdates = [Double]()
        let progress = MovieProgress("Rendering camera") { stage, value in
            if let value, stage == "Rendering camera" { renderUpdates.append(value) }
            if let value, stage == "Adding audio" { audioUpdates.append(value) }
        }
        try await checking("Rendering the static screen with camera and audio") {
            try await RecordingExport.inset(screen: screen, camera: .init(url: bands, startUptime: 1.5),
                                            screenStart: 1, fps: 12, destination: output, progress: progress)
        }
        guard renderUpdates.count > 4, let lastFrame = renderUpdates.last, lastFrame < 1,
              let firstAudio = audioUpdates.first, firstAudio >= lastFrame, audioUpdates.last == 1 else {
            throw RecordingFailure("Unexpected camera progress. Frames \(renderUpdates), audio \(audioUpdates).")
        }
        let movie = try LocalMovieAsset.open(output)
        let frames = AVAssetImageGenerator(asset: movie)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        let before = try await frames.image(at: .init(value: 4, timescale: 12)).image
        let after = try await frames.image(at: .init(value: 9, timescale: 12)).image
        try verify(before, y: 0.86, red: false)
        try verify(after, y: 0.86, red: true)
        try verify(after, y: 0.10, red: false)
        try await sourceTiming.verifyCameraOutput(output)
        try await checking("Leading-audio camera test") {
            try await checkLeadingAudio(bands: bands, screen: screenSource, sound: audioSource, folder: folder)
        }
    }

    private static func checkLeadingAudio(bands: URL, screen: AVAssetTrack, sound: AVAssetTrack, folder: URL) async throws {
        let timeline = AVMutableComposition()
        guard let picture = timeline.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audio = timeline.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let export = AVAssetExportSession(asset: timeline, presetName: AVAssetExportPresetPassthrough) else {
            throw RecordingFailure("Could not create the delayed screen fixture.")
        }
        let half = CMTime(value: 1, timescale: 2)
        try picture.insertTimeRange(.init(start: .zero, duration: half), of: screen, at: half)
        try audio.insertTimeRange(try await sound.load(.timeRange), of: sound, at: .zero)
        let input = folder.appendingPathComponent("Audio before screen.mp4")
        try await checking("Writing the delayed-screen fixture") { try await export.export(to: input, as: .mp4) }
        let fixture = try LocalMovieAsset.open(input)
        let sourceTiming = try await MovieTiming(fixture)
        let segments = try await fixture.loadTracks(withMediaType: .video)[0].load(.segments)
        let firstPicture = segments.first { !$0.isEmpty }?.timeMapping.target.start.seconds
        guard let firstPicture, abs(firstPicture - 0.5) < 0.003,
              sourceTiming.audio.start.seconds < 0.003, sourceTiming.audio.end.seconds > 0.95 else {
            throw RecordingFailure("Expected sound before a delayed picture. First picture \(String(describing: firstPicture)). Measured \(sourceTiming).")
        }
        let output = folder.appendingPathComponent("Camera before screen.mp4")
        try await checking("Rendering the leading audio and camera") {
            try await RecordingExport.inset(screen: input, camera: .init(url: bands, startUptime: 1.25),
                                            screenStart: 1, fps: 12, destination: output)
        }
        let movie = try LocalMovieAsset.open(output)
        try await sourceTiming.verifyCameraOutput(output)
        let frames = AVAssetImageGenerator(asset: movie)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        let before = try await frames.image(at: .init(value: 1, timescale: 12)).image
        let cameraOnly = try await frames.image(at: .init(value: 4, timescale: 12)).image
        let combined = try await frames.image(at: .init(value: 9, timescale: 12)).image
        let dark = try VideoEditorSelfTest.pixel(before, x: 0.78, y: 0.86)
        let noScreen = try VideoEditorSelfTest.pixel(cameraOnly, x: 0.78, y: 0.10)
        guard dark.allSatisfy({ $0 < 35 }), noScreen.allSatisfy({ $0 < 35 }) else {
            throw RecordingFailure("Expected black before capture. Measured RGB \(dark) at 1/12s and \(noScreen) at 4/12s.")
        }
        try verify(cameraOnly, y: 0.86, red: true)
        try verify(combined, y: 0.10, red: false)
    }

    private static func checkCameraRecovery() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("FrameRecording-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let movie = folder.appendingPathComponent("Recording.mp4")
        let camera = folder.appendingPathComponent("Camera.mov")
        let failed = folder.appendingPathComponent("With Camera.mp4")
        let clicks = movie.deletingPathExtension().appendingPathExtension("framecursor.json")
        for file in [movie, camera, failed, clicks] { try Data([1]).write(to: file) }
        guard RecordingController.prepareImport(movie, cameraFailed: true),
              fm.fileExists(atPath: movie.path), fm.fileExists(atPath: clicks.path), !fm.fileExists(atPath: failed.path) else {
            throw RecordingFailure("Camera recovery lost the screen or kept a partial export.")
        }
        CaptureRecovery().removeOwnedMovieFolder(movie)
        guard try Data(contentsOf: camera) == Data([1]) else {
            throw RecordingFailure("Importing the screen removed the separately recorded camera source.")
        }
        try Data([2]).write(to: failed)
        guard !RecordingController.prepareImport(failed, cameraFailed: false), !fm.fileExists(atPath: camera.path) else {
            throw RecordingFailure("Completing a camera export retained an unnecessary copy of the camera input.")
        }
    }

    private static func checkStyles(bands: URL, folder: URL) async throws {
        try checkClickAppearance()
        let camera = RecordingCameraClip(url: bands, startUptime: 1)
        // At this size the sample sits several pixels inside the rectangular
        // camera bounds and outside the rounded edge, clear of codec blending.
        let wideBands = folder.appendingPathComponent("Mask bands.mov")
        try await VideoEditorSelfTest.writeBands(to: wideBands, width: 768, height: 384, frameCount: 6)
        let rounded = folder.appendingPathComponent("Rounded.mp4")
        try await RecordingExport.inset(screen: wideBands, camera: .init(url: wideBands, startUptime: 1), screenStart: 1, fps: 12,
                                        size: .large, shape: .rounded, destination: rounded)
        let source = try await AVAssetImageGenerator(asset: AVURLAsset(url: wideBands)).image(at: .zero).image
        let roundFrame = try await AVAssetImageGenerator(asset: AVURLAsset(url: rounded)).image(at: .zero).image
        let original = try VideoEditorSelfTest.pixel(source, x: 0.674, y: 0.666)
        let corner = try VideoEditorSelfTest.pixel(roundFrame, x: 0.674, y: 0.666)
        let inside = try VideoEditorSelfTest.pixel(roundFrame, x: 0.71, y: 0.84)
        let cornerDifference = zip(original, corner).map { abs(Int($0.0) - Int($0.1)) }.max() ?? 255
        guard Int(original[1]) > Int(original[0]) + 100, cornerDifference < 30,
              Int(inside[0]) > Int(inside[1]) + 100, Int(inside[0]) > Int(inside[2]) + 100 else {
            throw RecordingFailure("The rounded camera inset did not reveal the original screen at its corner.")
        }
        let circle = folder.appendingPathComponent("Circle.mp4")
        let click = RecordingClick(time: 0.9, x: 0.86, y: 0.4)
        let obscured = RecordingClick(time: 0.9, x: 0.9, y: 0.79)
        try await RecordingExport.inset(screen: bands, camera: camera, screenStart: 1, fps: 12, size: .large,
                                        shape: .circle, quality: .compact, clickStyle: .custom,
                                        highlight: .init(color: .amber, size: .large, shape: .filled, animated: false),
                                        clicks: [click, obscured], destination: circle)
        let asset = AVURLAsset(url: circle)
        try await verifySDR(asset)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let early = try await generator.image(at: .zero).image
        let active = try await generator.image(at: CMTime(value: 1, timescale: 1)).image
        let late = try await generator.image(at: CMTime(value: 2, timescale: 1)).image
        let circleCorner = try VideoEditorSelfTest.pixel(early, x: 0.81, y: 0.62)
        let center = try VideoEditorSelfTest.pixel(early, x: 0.9, y: 0.79)
        let underCamera = try VideoEditorSelfTest.pixel(active, x: obscured.x, y: obscured.y)
        let before = try VideoEditorSelfTest.pixel(early, x: click.x, y: click.y)
        let during = try VideoEditorSelfTest.pixel(active, x: click.x, y: click.y)
        let after = try VideoEditorSelfTest.pixel(late, x: click.x, y: click.y)
        guard Int(circleCorner[2]) > Int(circleCorner[1]) + 40, Int(center[1]) > Int(center[2]) + 40,
              zip(center, underCamera).allSatisfy({ abs(Int($0.0) - Int($0.1)) < 22 }),
              Int(during[0]) > Int(before[0]) + 40, Int(during[0]) > Int(after[0]) + 40,
              before[2] > before[0], early.width == 192, early.height == 96 else {
            throw RecordingFailure("Camera clipping, click timing, or compact MP4 dimensions were incorrect.")
        }
        let size = CGSize(width: 192, height: 96)
        guard RecordingQuality.compact.bitrate(for: size, fps: 12, codec: .h264) <
              RecordingQuality.balanced.bitrate(for: size, fps: 12, codec: .h264) else {
            throw RecordingFailure("Compact and balanced did not select different video bitrates.")
        }
    }

    private static func verifySDR(_ asset: AVAsset) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingFailure("Missing video while checking SDR color.")
        }
        let formats = try await track.load(.formatDescriptions)
        guard !formats.isEmpty && formats.allSatisfy(RecordingSDR.tagged) else {
            throw RecordingFailure("The encoded recording is missing a Rec.709 primary, transfer, or matrix tag.")
        }
    }

    private static func checkRotatedGIFs(bands: URL, folder: URL) async throws {
        let asset = AVURLAsset(url: bands)
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecordingFailure("The orientation fixture has no video.")
        }
        let extent = try await video.load(.naturalSize)
        for right in [true, false] {
            let name = right ? "Clockwise" : "Counterclockwise"
            let composition = AVMutableComposition()
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
                throw RecordingFailure("The orientation fixture could not be created.")
            }
            try track.insertTimeRange(.init(start: .zero, duration: .init(value: 1, timescale: 2)), of: video, at: .zero)
            track.preferredTransform = right ?
                .init(a: 0, b: 1, c: -1, d: 0, tx: extent.height, ty: 0) :
                .init(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: extent.width)
            let movie = folder.appendingPathComponent(name + ".mov")
            let gif = folder.appendingPathComponent(name + ".gif")
            try await export.export(to: movie, as: .mov)
            try await RecordingExport.gif(from: movie, to: gif, fps: 6)
            guard let source = CGImageSourceCreateWithURL(gif as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width == Int(extent.height), image.height == Int(extent.width) else {
                throw RecordingFailure("The rotated GIF has the wrong dimensions.")
            }
            let top = try VideoEditorSelfTest.pixel(image, x: 0.5, y: 0.15)
            let bottom = try VideoEditorSelfTest.pixel(image, x: 0.5, y: 0.85)
            let red = right ? top : bottom
            let blue = right ? bottom : top
            guard Int(red[0]) > Int(red[2]) + 100, Int(blue[2]) > Int(blue[0]) + 100 else {
                throw RecordingFailure(name + " GIF reversed the top and bottom bands.")
            }
        }
    }

    private static func checkClickAppearance() throws {
        let canvas = CGRect(x: 0, y: 0, width: 144, height: 144)
        let click = RecordingClick(time: 1, x: 0.5, y: 0.5)
        let context = CIContext(options: [.cacheIntermediates: false])
        let background = CIImage(color: .black).cropped(to: canvas)
        func sample(_ appearance: RecordingHighlight, at time: Double) throws -> (rgb: [UInt8], diameter: CGFloat) {
            let options = RecordingRenderOptions(fps: 30, clickStyle: .custom, highlight: appearance, clicks: [click])
            guard var overlay = try RecordingClickOverlay(options, canvas: canvas),
                  let frame = context.createCGImage(overlay.draw(over: background, at: time, canvas: canvas), from: canvas) else {
                throw RecordingFailure("A custom indicator did not render.")
            }
            return (try VideoEditorSelfTest.pixel(frame, x: 0.5, y: 0.5), overlay.mark.extent.width)
        }
        let outline = try sample(.init(color: .red, size: .small, shape: .outline, animated: false), at: 1.1)
        let fixed = RecordingHighlight(color: .red, size: .large, shape: .filled, animated: false)
        let filled = try sample(fixed, at: 1.05)
        let still = try sample(fixed, at: 1.38)
        let green = RecordingHighlight(color: .green, size: .large, shape: .filled, animated: true)
        let pulse = try sample(green, at: 1.05)
        let fading = try sample(green, at: 1.38)
        guard (outline.rgb.max() ?? 255) < 15, filled.diameter > outline.diameter,
              Int(filled.rgb[0]) > Int(filled.rgb[1]) + 80, filled.rgb == still.rgb,
              Int(pulse.rgb[1]) > Int(pulse.rgb[0]) + 45, Int(pulse.rgb[1]) > Int(fading.rgb[1]) + 20 else {
            throw RecordingFailure("The indicator color, size, fill, or animation setting did not affect its pixels.")
        }
    }

    private static func checkCameraDiscard(in parent: URL) async throws {
        let files = FileManager.default
        let folder = parent.appendingPathComponent("Camera discard")
        let partial = folder.appendingPathComponent("Camera.mov")
        try RecordingDiscard.remove(folder)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: partial)
        var signal: (() -> Void)?
        var reported = false
        let wait = Task {
            try await RecordingDiscard.afterWriterCloses(in: folder) { signal = $0 }
            reported = true
        }
        let limit = ContinuousClock.now.advanced(by: .seconds(2))
        while signal == nil && ContinuousClock.now < limit { await Task.yield() }
        guard let close = signal, !reported, files.fileExists(atPath: partial.path) else {
            throw RecordingFailure("Discard finished before the camera writer closed.")
        }
        close()
        try await wait.value
        guard reported && !files.fileExists(atPath: folder.path) else {
            throw RecordingFailure("Discard signalled completion before removing the private files.")
        }
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([2]).write(to: partial)
        var late: (() -> Void)?
        do {
            try await RecordingDiscard.afterWriterCloses(in: folder, timeout: .milliseconds(10)) { late = $0 }
            throw RecordingFailure("Discard completed while the camera was still writing.")
        } catch let error as RecordingRecoveryError {
            guard error.folder == folder else { throw RecordingFailure("The wrong camera recovery folder was reported.") }
        }
        late?()
        await Task.yield()
        guard try Data(contentsOf: partial) == Data([2]) else {
            throw RecordingFailure("A late camera callback changed the reported recovery files.")
        }
        try files.removeItem(at: folder)
    }
}
