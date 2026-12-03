import AppKit
import AVFoundation
import ImageIO
import SwiftUI

@MainActor
enum VideoEditorSelfTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { "Video editor test: " + message }
        init(_ message: String) { self.message = message }
    }

    static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FramebarVideoTest-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try verifyLongClickRecording(in: folder)
        try await FollowClickColorSelfTest.run(in: folder)
        try await FollowClickMotionSelfTest.run(in: folder)
        try await VideoEffectsGapSelfTest.run(in: folder)
        let input = folder.appendingPathComponent("Bands.mp4")
        let output = folder.appendingPathComponent("Edit.mp4")
        try await writeBands(to: input)
        let original = try Data(contentsOf: input)
        let cursor = #"{"version":1,"clicks":[{"time":1,"x":0.1,"y":0.5},{"time":1.05,"x":0.2,"y":0.4},{"time":1.75,"x":0.9,"y":0.5},{"time":2,"x":1.2,"y":0.5}]}"#
        try Data(cursor.utf8).write(to: input.deletingPathExtension().appendingPathExtension("framecursor.json"))
        let plain = folder.appendingPathComponent("Without clicks.mp4")
        try FileManager.default.copyItem(at: input, to: plain)
        try await SavedSettingsSelfTest.run(clickMovie: input, plainMovie: plain)
        let legacy = try await VideoEditorSource.load(input)
        guard legacy.clicks.count == 3 else { throw Failure("Reading an existing click file lost a distinct target or included an out-of-bounds click.") }
        try recordTestClicks(nextTo: input)
        let library = CaptureLibrary(storageDirectory: folder.appendingPathComponent("Library", isDirectory: true))
        let stored = try await library.store(movieAt: input)
        guard library.latest == stored else { throw Failure("The test recording did not reach History.") }
        let source = try await VideoEditorSource.load(stored)
        guard source.clicks.count == 3 else { throw Failure("The editor lost recorded clicks during library import.") }
        try await verifyControls(file: stored, hasClicks: true, hasAudio: false)
        guard source.asset.referenceRestrictions == .forbidAll else { throw Failure("External media references were enabled.") }
        var hiddenEffects = VideoEditSettings()
        hiddenEffects.background = .coast
        hiddenEffects.shadow = 1
        guard try await source.composition(for: hiddenEffects).customVideoCompositorClass == nil else {
            throw Failure("Hidden background styling activated the effects renderer.")
        }
        hiddenEffects.padding = 0.1
        guard try await source.composition(for: hiddenEffects).customVideoCompositorClass != nil else {
            throw Failure("The shadow and gradient did not return when the margins returned.")
        }
        var edit = VideoEditSettings()
        edit.aspect = .square
        edit.padding = 0.1
        edit.background = .paper
        edit.zoom = 2
        edit.focus = CGPoint(x: 0.1, y: 0.5)
        edit.focusMode = .entire
        let stills = AVAssetImageGenerator(asset: source.asset)
        stills.requestedTimeToleranceBefore = .zero
        stills.requestedTimeToleranceAfter = .zero
        stills.videoComposition = try await source.composition(for: edit)
        guard try await center(at: 0.5, from: stills) == .red else { throw Failure("Manual zoom missed its target.") }
        edit.focusMode = .timed
        edit.zoomIn = 0.5
        edit.zoomOut = 2
        stills.videoComposition = try await source.composition(for: edit)
        guard try await center(at: 0, from: stills) == .green,
              try await center(at: 1, from: stills) == .red,
              try await center(at: 2.5, from: stills) == .green else { throw Failure("Timed zoom did not return to the full picture.") }
        edit.focusMode = .smart
        let range = CMTimeRange(start: CMTime(value: 3, timescale: 12), duration: CMTime(value: 30, timescale: 12))
        let session = try await source.exportSession(edit: edit, range: range)
        try await session.export(to: output, as: .mp4)
        let exported = AVURLAsset(url: output)
        let duration = try await exported.load(.duration)
        guard abs(duration.seconds - 2.5) <= 1.0 / 12 else { throw Failure("Exported trim duration was \(duration.seconds).") }
        guard let track = try await exported.loadTracks(withMediaType: .video).first else { throw Failure("Missing output video.") }
        let (format, size) = try await track.load(.formatDescriptions, .naturalSize)
        let expectedCodec = session.presetName == AVAssetExportPresetHEVCHighestQuality ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        guard let first = format.first, CMFormatDescriptionGetMediaSubType(first) == expectedCodec,
              size.width == size.height else { throw Failure("Output codec or square canvas was incorrect.") }
        let frames = AVAssetImageGenerator(asset: exported)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        guard try await center(at: 0.25, from: frames) == .green,
              try await center(at: 1, from: frames) == .red,
              try await center(at: 1.75, from: frames) == .blue else { throw Failure("Exported video did not follow both click positions.") }
        let image = try await frames.image(at: CMTime(value: 12, timescale: 12)).image
        let color = try pixel(image, x: 0.5, y: 0.08)
        guard color.allSatisfy({ $0 > 185 }) else { throw Failure("Export lost its light canvas background.") }
        try await verifyEffects(source: source, folder: folder)
        try await verifyRotatedMovie(source: source, folder: folder)
        try await verifyAudio(source: source, folder: folder)
        guard try Data(contentsOf: input) == original else { throw Failure("Source movie changed during export.") }
    }

    private static func verifyLongClickRecording(in folder: URL) throws {
        let movie = folder.appendingPathComponent("Long recording.mp4")
        let file = movie.deletingPathExtension().appendingPathExtension("framecursor.json")
        let lastSecond = 7_200
        var events: [RecordingClick] = []
        for second in 0...lastSecond {
            let x = Double(second % 853) / 852, y = Double(second % 393) / 392
            events.append(RecordingClick(time: Double(second), x: x, y: y))
            events.append(RecordingClick(time: Double(second) + 0.08, x: x, y: y))
        }
        let budget = 2_048
        try VideoCursorSidecar.write(events, nextTo: movie, byteLimit: budget)
        let bytes = try Data(contentsOf: file)
        let saved = try JSONDecoder().decode(VideoCursorSidecar.self, from: bytes)
        let times = VideoCursorSidecar.read(movie, duration: Double(lastSecond + 1)).map(\.time)
        guard bytes.count <= budget, times == saved.clicks.map(\.time),
              times.count > 4, times.count < lastSecond, times.allSatisfy({ $0.rounded() == $0 }),
              times.first == 0, times.last == Double(lastSecond),
              times.contains(where: { (3_000...4_200).contains($0) }) else {
            throw Failure("Long-recording click positions exceeded the size limit or lost coverage across the recording.")
        }
        // Valid but oversized external files must still be rejected.
        var oversized = bytes
        oversized.append(Data(repeating: 0x20, count: VideoCursorSidecar.maximumBytes - bytes.count + 1))
        try oversized.write(to: file)
        guard VideoCursorSidecar.read(movie, duration: Double(lastSecond + 1)).isEmpty else {
            throw Failure("The editor accepted an oversized external click file.")
        }
    }

    private static func recordTestClicks(nextTo file: URL) throws {
        let area = CGRect(x: -200, y: 50, width: 100, height: 100)
        let target: CGWindowID = 200, overlay: CGWindowID = 201
        let point = CGPoint(x: area.midX, y: area.midY)
        let rows: [[String: Any]] = [overlay, target].map {
            [kCGWindowNumber as String: NSNumber(value: $0), kCGWindowBounds as String: area.dictionaryRepresentation]
        }
        guard RecordingClicks.windowFrame(for: target, recipient: Int64(target), at: point, windows: { rows }) == area,
              RecordingClicks.windowFrame(for: target, recipient: Int64(overlay), at: point, windows: { rows }) == nil,
              RecordingClicks.windowFrame(for: target, recipient: 0, at: point, windows: { rows }) == nil,
              RecordingClicks.windowFrame(for: target, recipient: 0, at: point, windows: { Array(rows.dropFirst()) }) == area else {
            throw Failure("Window click tracking rejected a click-through overlay or accepted an obscured click.")
        }
        var receive: ((NSEvent) -> Void)?
        var stops = 0
        let tracker = RecordingClicks(subject: .rect(area), start: 10) { callback in
            receive = callback
            return { stops += 1 }
        }
        func click(_ second: Double, _ x: Double, _ y: Double) throws {
            let point = CGPoint(x: area.minX + x * area.width, y: area.minY + y * area.height)
            guard let mouse = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                      mouseCursorPosition: point, mouseButton: .left) else {
                throw Failure("Could not create a test click.")
            }
            mouse.timestamp = UInt64((second * 1_000_000_000).rounded())
            guard let event = NSEvent(cgEvent: mouse), let receive else { throw Failure("Missing test click handler.") }
            receive(event)
        }
        try click(9, 0.5, 0.5)
        try click(11, 0.1, 0.5)
        try click(11.05, 0.2, 0.4)
        try click(11.75, 0.9, 0.5)
        try click(12, 1.2, 0.5)
        tracker.stop()
        tracker.stop()
        try click(12.5, 0.5, 0.5)
        guard stops == 1, tracker.clicks.count == 3 else {
            throw Failure("Collection included clicks from outside the recorded area or time.")
        }
        try tracker.write(nextTo: file)
    }

    private static func verifyAudio(source: VideoEditorSource, folder: URL) async throws {
        let tone = folder.appendingPathComponent("Generated tone.wav")
        let rate = 44_100
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate)),
              let channel = buffer.floatChannelData?[0] else { throw Failure("Cannot allocate the generated tone.") }
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<rate { channel[i] = Float(0.35 * sin(2 * .pi * 440 * Double(i) / Double(rate))) }
        try AVAudioFile(forWriting: tone, settings: format.settings).write(from: buffer)
        let sound = try LocalMovieAsset.open(tone)
        let mux = AVMutableComposition()
        guard let audio = try await sound.loadTracks(withMediaType: .audio).first,
              let a = mux.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              let v = mux.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw Failure("Cannot combine tone and generated video.")
        }
        let range = CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1))
        try a.insertTimeRange(range, of: audio, at: .zero)
        try v.insertTimeRange(range, of: source.track, at: .zero)
        let fixture = folder.appendingPathComponent("With audio.mov")
        guard let muxer = AVAssetExportSession(asset: mux, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure("Cannot write the self-contained sound fixture.")
        }
        try await muxer.export(to: fixture, as: .mov)
        let movie = try await VideoEditorSource.load(fixture)
        guard movie.audioTracks.count == 1 else { throw Failure("The sound fixture has no mono track.") }
        try await verifyControls(file: fixture, hasClicks: false, hasAudio: true)
        for muted in [false, true] {
            var edit = VideoEditSettings()
            edit.muted = muted
            let output = folder.appendingPathComponent(muted ? "Silent.mp4" : "Audible.mp4")
            try await movie.exportSession(edit: edit, range: range).export(to: output, as: .mp4)
            let result = try await measureAudio(output)
            if muted {
                if let result, result.rms > 0.00015 || result.cycles > 0 { throw Failure("Muted export contained audible samples.") }
            } else {
                guard let result, (0.20...0.29).contains(result.rms), (430...450).contains(result.cycles) else {
                    throw Failure("Unmuted export did not preserve the 440 Hz tone.")
                }
            }
        }
    }

    private static func verifyControls(file: URL, hasClicks: Bool, hasAudio: Bool) async throws {
        _ = NSApplication.shared
        var importEdited: ((URL, MovieProgress) async throws -> Bool)?
        let editor = VideoEditorController(url: file) { output, progress in
            try await importEdited?(output, progress) ?? false
        }
        defer { editor.close() }
        guard let root = editor.window?.contentView else { throw Failure("The editor window was unavailable.") }
        func descendants(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(descendants) }
        func views<T: NSView>(_ type: T.Type) -> [T] { descendants(root).compactMap { $0 as? T } }
        guard let timeline = views(VideoEditTimeline.self).first,
              let format = views(NSPopUpButton.self).first(where: { $0.titleOfSelectedItem == "MP4 video" }),
              let quality = views(NSPopUpButton.self).first(where: { $0.accessibilityLabel() == "MP4 quality" }),
              let mode = views(NSPopUpButton.self).first(where: { $0.titleOfSelectedItem == "Off" }),
              let mute = views(NSButton.self).first(where: { $0.title == "Mute audio" }) else { throw Failure("Missing video controls.") }
        for _ in 0..<100 where timeline.duration == 0 { try await Task.sleep(for: .milliseconds(25)) }
        guard timeline.duration > 0, mute.isEnabled == hasAudio, mute.state == .off else {
            throw Failure("Audio controls did not load for the video.")
        }
        let visibleClickHint = views(NSTextField.self).contains {
            !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains("Save click positions")
        }
        guard mode.item(withTitle: "Follow clicks")?.isEnabled == hasClicks,
              visibleClickHint == !hasClicks else {
            throw Failure("The editor did not match Follow clicks and its explanation to the saved clicks.")
        }
        func select(_ title: String, in popup: NSPopUpButton) {
            popup.selectItem(withTitle: title)
            _ = popup.sendAction(popup.action, to: popup.target)
        }
        if hasClicks {
            select("Follow clicks", in: mode)
            guard mode.titleOfSelectedItem == "Follow clicks", timeline.zoomRange == nil else {
                throw Failure("The saved clicks could not be selected in the editor.")
            }
        }
        select("Animated GIF · 12 fps", in: format)
        guard !mute.isEnabled, mute.state == .on, quality.isHidden, !quality.isEnabled else { throw Failure("GIF retained MP4 controls.") }
        select("MP4 video", in: format)
        guard mute.isEnabled == hasAudio, mute.state == .off, !quality.isHidden, quality.isEnabled,
              quality.titleOfSelectedItem == "Automatic · high quality" else { throw Failure("Switching back to MP4 lost export settings.") }
        let end = timeline.end
        timeline.onChange?(.start, end)
        guard timeline.start == 0, timeline.end == end,
              views(NSTextField.self).contains(where: { $0.stringValue.hasPrefix("Choose a trim start") }) else {
            throw Failure("Crossing the trim handles changed the selection or gave no feedback.")
        }
        select("Time range", in: mode)
        root.layoutSubtreeIfNeeded()
        guard let mark = views(NSButton.self).first(where: { $0.title == "Start here" }),
              let zoom = timeline.zoomRange else { throw Failure("Timed zoom controls were unavailable.") }
        timeline.onChange?(.playhead, end)
        _ = mark.sendAction(mark.action, to: mark.target)
        guard timeline.zoomRange == zoom,
              views(NSTextField.self).contains(where: { $0.stringValue.hasPrefix("The zoom needs two frames.") }) else {
            throw Failure("An inverted zoom range changed the effect or gave no feedback.")
        }
        timeline.onChange?(.start, end * 0.8)
        guard timeline.zoomRange == zoom,
              views(NSTextField.self).contains(where: { $0.stringValue.hasPrefix("The timed zoom is outside") }) else {
            throw Failure("Trimming out the timed zoom lost the range or gave no feedback.")
        }
        select("Off", in: mode)
        if hasClicks { select("Animated GIF · 12 fps", in: format) }
        guard let save = views(NSButton.self).first(where: { $0.title == "Save" }),
              let cancel = views(NSButton.self).first(where: { $0.title == "Cancel export" }),
              let bar = views(NSProgressIndicator.self).first else { throw Failure("Missing Save controls.") }
        let menuSave = NSMenuItem(title: "Save", action: NSSelectorFromString("saveDocument:"), keyEquivalent: "s")
        guard save.action == menuSave.action, editor.validateMenuItem(menuSave) else {
            throw Failure("Save and File → Save did not use the same action.")
        }

        let suite = "FramebarEditedSave-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "overlayEnabled")
        let historyFolder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: historyFolder) }
        let history = CaptureLibrary(storageDirectory: historyFolder, defaults: defaults)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let overlay = OverlayController(defaults: defaults) { action, file in
            if action == "copy" { _ = CaptureCopy.copyToPasteboard(file, to: board) }
        }
        // Exercise the real corner card offscreen, without touching the user's clipboard.
        overlay.hide()
        let busyCard = hasClicks ? nil : overlay.showShareCard(for: file)
        if let busyCard { overlay.updateLink(.uploading(50), for: busyCard) }
        let original = try Data(contentsOf: file)
        var importPercent = [Int]()
        var changeEditDuringSave = !hasClicks
        var rejectSave = hasClicks
        importEdited = { output, progress in
            defer { try? FileManager.default.removeItem(at: output.deletingLastPathComponent()) }
            if rejectSave { return false }
            let observe = MovieProgress { _, fraction in
                guard let fraction else { return }
                progress.report(fraction)
                let percent = Int((bar.doubleValue * 100).rounded())
                if !bar.isHidden, cancel.isEnabled, !cancel.isHidden,
                   views(NSTextField.self).contains(where: { $0.stringValue.hasSuffix("· \(percent)%") }) {
                    importPercent.append(percent)
                }
            }
            let stored = try await history.store(movieAt: output, progress: observe)
            overlay.present(stored, explicitlyRequested: true)
            if changeEditDuringSave { timeline.onChange?(.start, end * 0.3) }
            return true
        }
        defer { importEdited = nil }
        func saveAndWait(viaMenu: Bool = false) async throws {
            if viaMenu {
                guard let action = menuSave.action, editor.window?.firstResponder?.tryToPerform(action, with: menuSave) == true else {
                    throw Failure("File → Save could not reach the editor from its responder chain.")
                }
            } else { _ = save.sendAction(save.action, to: save.target) }
            guard !editor.validateMenuItem(menuSave), !save.isEnabled else {
                throw Failure("Save allowed a second export while saving.")
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !save.isEnabled, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            guard save.isEnabled else { throw Failure("The editor did not finish saving.") }
        }
        if rejectSave {
            try await saveAndWait()
            guard editor.window?.isDocumentEdited == true, editor.validateMenuItem(menuSave), history.latest == nil else {
                throw Failure("A failed save closed the editor or accepted the unsaved edits.")
            }
            rejectSave = false
        }
        try await saveAndWait(viaMenu: !hasClicks)
        if changeEditDuringSave {
            guard editor.validateMenuItem(menuSave), editor.window?.isDocumentEdited == true,
                  history.entries.count == 1 else { throw Failure("Saving discarded newer edits.") }
            changeEditDuringSave = false
            try await saveAndWait()
        }
        if let busyCard {
            overlay.present(file)
            overlay.updateLink(.failed("Test operation ended"), for: busyCard)
        }
        // An automatic capture must not displace the explicit edit before it can be used.
        overlay.present(file)
        guard let stored = history.latest, stored.pathExtension == (hasClicks ? "gif" : "mp4"),
              importPercent.first == 94, importPercent.last == 99,
              !editor.validateMenuItem(menuSave), (try Data(contentsOf: file)) == original,
              let card = NSApp.windows.compactMap({ ($0.contentView as? NSHostingView<OverlayCard>)?.rootView.model })
                .first(where: { $0.url == stored }) else {
            throw Failure("Save did not finish, close the editor and deliver the edited file to the corner.")
        }
        defer { card.action("dismiss") }
        card.action("copy")
        let copied = board.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]
        guard copied?.first?.resolvingSymlinksInPath() == stored.resolvingSymlinksInPath(),
              FileManager.default.fileExists(atPath: stored.path) else {
            throw Failure("The edited corner card did not copy the saved file.")
        }
    }

    static func measureAudio(_ url: URL, range: CMTimeRange? = nil) async throws -> (rms: Double, cycles: Int)? {
        let asset = try LocalMovieAsset.open(url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let reader = try AVAssetReader(asset: asset)
        if let range { reader.timeRange = range }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw Failure("Cannot inspect the exported audio.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot decode the exported audio.") }
        var power = 0.0, count = 0, cycles = 0, crossedLow = false
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { throw Failure("Missing audio sample buffer.") }
            let bytes = CMBlockBufferGetDataLength(block)
            guard bytes > 0, bytes.isMultiple(of: MemoryLayout<Int16>.size) else { throw Failure("Invalid decoded audio length.") }
            var pcm = [Int16](repeating: 0, count: bytes / MemoryLayout<Int16>.size)
            let status = pcm.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
            }
            guard status == noErr else { throw Failure("Cannot read decoded audio samples.") }
            for sample in pcm {
                let amplitude = Double(sample) / 32_768
                power += amplitude * amplitude
                if amplitude < -0.05 { crossedLow = true }
                if amplitude > 0.05 && crossedLow { cycles += 1; crossedLow = false }
            }
            count += pcm.count
        }
        guard reader.status == .completed, count > 0 else { throw reader.error ?? Failure("Audio decode did not finish.") }
        return (sqrt(power / Double(count)), cycles)
    }

    private static func verifyRotatedMovie(source: VideoEditorSource, folder: URL) async throws {
        let movie = AVMutableComposition()
        guard let track = movie.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let writer = AVAssetExportSession(asset: movie, presetName: AVAssetExportPresetPassthrough) else {
            throw Failure("Could not construct the portrait fixture.")
        }
        try track.insertTimeRange(CMTimeRange(start: .zero, duration: source.duration), of: source.track, at: .zero)
        track.preferredTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: source.naturalSize.height, ty: 0)
        let file = folder.appendingPathComponent("QuarterTurn.mov")
        try await writer.export(to: file, as: .mov)
        let portrait = try await VideoEditorSource.load(file)
        var edit = VideoEditSettings()
        edit.aspect = .square
        edit.background = .custom
        edit.customColor = CGColor(srgbRed: 0.95, green: 0.1, blue: 0.8, alpha: 1)
        edit.padding = 0.1
        edit.shadow = 0.6
        let frames = AVAssetImageGenerator(asset: portrait.asset)
        frames.videoComposition = try await portrait.composition(for: edit)
        let image = try await frames.image(at: .zero).image
        let top = try pixel(image, x: 0.5, y: 0.20)
        let bottom = try pixel(image, x: 0.5, y: 0.80)
        let corner = try pixel(image, x: 0.05, y: 0.05)
        guard Int(top[0]) > Int(top[2]) + 80, Int(bottom[2]) > Int(bottom[0]) + 80 else {
            throw Failure("The effects renderer lost the recording's orientation.")
        }
        guard Int(corner[0]) > Int(corner[1]) + 70, Int(corner[2]) > Int(corner[1]) + 70 else {
            throw Failure("The effects renderer lost the custom background color.")
        }
    }

    private static func verifyEffects(source: VideoEditorSource, folder: URL) async throws {
        var edit = VideoEditSettings()
        edit.aspect = .square
        edit.background = .coast
        edit.padding = 0.1
        edit.focusMode = .timed
        edit.zoomIn = 0.5
        edit.zoomOut = 2
        edit.zoom = 2
        edit.focus = CGPoint(x: 0.1, y: 0.5)
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero
        let moving = CMTime(value: 8, timescale: 12)
        generator.videoComposition = try await source.composition(for: edit)
        let sharp = try await generator.image(at: moving).image
        let plainEdge = try pixel(sharp, x: 0.5, y: 0.715).map(Int.init).reduce(0, +)
        edit.shadow = 1
        edit.motionBlur = 1
        generator.videoComposition = try await source.composition(for: edit)
        let blurred = try await generator.image(at: moving).image
        let shade = try pixel(blurred, x: 0.5, y: 0.715).map(Int.init).reduce(0, +)
        guard plainEdge > shade + 10 else { throw Failure("Shadow did not darken the canvas below the video.") }
        let cornerA = try pixel(blurred, x: 0.03, y: 0.03), cornerB = try pixel(blurred, x: 0.97, y: 0.97)
        guard abs(Int(cornerA[0]) - Int(cornerB[0])) > 32 else { throw Failure("Gradient endpoints were indistinguishable.") }
        func mixedEdges(_ frame: CGImage) throws -> Int {
            var count = 0
            for x in (frame.width / 8)..<(frame.width * 7 / 8) {
                let rgb = try pixel(frame, x: Double(x) / Double(frame.width), y: 0.5)
                let red = Int(rgb[0]), green = Int(rgb[1]), blue = Int(rgb[2])
                if min(red, green) * 2 > max(red, green), blue * 2 < min(red, green) { count += 1 }
            }
            return count
        }
        let sharpCount = try mixedEdges(sharp)
        guard try mixedEdges(blurred) >= sharpCount + 2 else { throw Failure("Moving camera edge did not blur.") }
        let held = try await generator.image(at: CMTime(value: 12, timescale: 12)).image
        guard try mixedEdges(held) <= sharpCount + 2 else { throw Failure("Motion blur continued while the camera was still.") }
        let movie = folder.appendingPathComponent("Styled.mp4")
        let range = CMTimeRange(start: CMTime(value: 1, timescale: 4), duration: CMTime(value: 1, timescale: 1))
        try await source.exportSession(edit: edit, range: range).export(to: movie, as: .mp4)
        let encoded = AVAssetImageGenerator(asset: try LocalMovieAsset.open(movie))
        encoded.requestedTimeToleranceBefore = .zero
        encoded.requestedTimeToleranceAfter = .zero
        let encodedFrame = try await encoded.image(at: CMTimeSubtract(moving, range.start)).image
        let encodedCount = try mixedEdges(encodedFrame)
        guard encodedCount >= sharpCount + 2 else { throw Failure("Export dropped zoom motion blur.") }
        let encodedShade = try pixel(encodedFrame, x: 0.5, y: 0.715).map(Int.init).reduce(0, +)
        guard abs(encodedShade - shade) < 35 else { throw Failure("Exported shadow differed from the preview (\(encodedShade) vs \(shade), before shadow \(plainEdge)).") }
        let gif = folder.appendingPathComponent("Styled.gif")
        try await RecordingExport.gif(from: movie, to: gif, fps: 12)
        guard let decoded = CGImageSourceCreateWithURL(gif as CFURL, nil),
              CGImageSourceGetCount(decoded) == 12,
              let gifFrame = CGImageSourceCreateImageAtIndex(decoded, 5, nil),
              gifFrame.width == encodedFrame.width, gifFrame.height == encodedFrame.height else {
            throw Failure("Edited GIF lost its duration or canvas dimensions.")
        }
    }

    private enum Band { case red, green, blue }
    private static func center(at time: Double, from generator: AVAssetImageGenerator) async throws -> Band {
        let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)).image
        let rgb = try pixel(image, x: 0.5, y: 0.5)
        let values = rgb.map(Int.init)
        if values[0] > max(values[1], values[2]) + 60 { return .red }
        if values[1] > max(values[0], values[2]) + 60 { return .green }
        if values[2] > max(values[0], values[1]) + 60 { return .blue }
        throw Failure("Unexpected central pixel \(values) at \(time)s.")
    }

    static func pixel(_ image: CGImage, x: Double, y: Double) throws -> [UInt8] {
        let rect = CGRect(x: floor(Double(image.width) * x), y: floor(Double(image.height) * y), width: 1, height: 1)
        guard let crop = image.cropping(to: rect),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let raw = context.data else { throw Failure("Could not inspect the output frame.") }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt8.self), count: 3))
    }

    static func writeBands(to url: URL, width w: Int = 192, height h: Int = 96, frameCount: Int = 36,
                           frameStep: CMTime = CMTime(value: 1, timescale: 12),
                           colorProperties: [String: Any]? = nil,
                           drawMotion: ((CVPixelBuffer, Int) throws -> Void)? = nil) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mp4" ? .mp4 : .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h
        ]
        settings[AVVideoColorPropertiesKey] = colorProperties
        if drawMotion != nil {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: 8_000_000, AVVideoMaxKeyFrameIntervalKey: 1]
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h
        ])
        guard writer.canAdd(video) else { throw Failure("Synthetic video encoder unavailable.") }
        writer.add(video)
        guard writer.startWriting() else { throw writer.error ?? Failure("Cannot open synthetic movie.") }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw Failure("Cannot allocate test frame pool.") }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer else { throw Failure("Cannot allocate test frame.") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let data = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<h {
            for x in 0..<w {
                let p = data.advanced(by: y * stride + x * 4)
                p[0] = x >= w * 7 / 10 ? 238 : 15
                p[1] = x >= w * 3 / 10 && x < w * 7 / 10 ? 238 : 15
                p[2] = x < w * 3 / 10 ? 238 : 15
                p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let deadline = Date().addingTimeInterval(20)
        for index in 0..<frameCount {
            while !video.isReadyForMoreMediaData {
                guard writer.status == .writing, Date() < deadline else { throw writer.error ?? Failure("Encoder stalled.") }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var frame = buffer
            if let drawMotion {
                var next: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &next) == kCVReturnSuccess, let next else {
                    throw Failure("Cannot allocate the next synthetic frame.")
                }
                try drawMotion(next, index)
                frame = next
            }
            guard adaptor.append(frame, withPresentationTime: CMTimeMultiply(frameStep, multiplier: Int32(index))) else {
                throw writer.error ?? Failure("Encoder rejected test frame.")
            }
        }
        video.markAsFinished()
        writer.endSession(atSourceTime: CMTimeMultiply(frameStep, multiplier: Int32(frameCount)))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure("Synthetic movie did not finish.") }
    }
}
