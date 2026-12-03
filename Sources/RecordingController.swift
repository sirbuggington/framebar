import AppKit
import AVFoundation
import ScreenCaptureKit

struct RecordingRecoveryError: LocalizedError {
    let folder: URL
    let reason: String
    let blockedPermission: CapturePermission?
    init(folder: URL, reason: String, cause: Error? = nil) {
        self.folder = folder
        self.reason = reason
        blockedPermission = cause.flatMap { CapturePermission.blocked(by: $0) }
    }
    var errorDescription: String? { reason }
    var recoverySuggestion: String? { "The private recovery folder is at " + folder.path }
}

@MainActor
enum RecordingDiscard {
    static func afterWriterCloses(in directory: URL, timeout: Duration = .seconds(15),
                                  register: (@escaping () -> Void) -> Void) async throws {
        let closed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            // Both outcomes run on the main actor. A late close after timeout
            // leaves the recovery folder in the user's hands.
            var pending: CheckedContinuation<Bool, Never>? = continuation
            let deadline = Task { @MainActor in
                do { try await Task.sleep(for: timeout) } catch { return }
                let reply = pending
                pending = nil
                reply?.resume(returning: false)
            }
            register {
                Task { @MainActor in
                    let reply = pending
                    pending = nil
                    deadline.cancel()
                    reply?.resume(returning: true)
                }
            }
        }
        guard closed else {
            throw RecordingRecoveryError(folder: directory, reason: "The camera did not finish closing. Its private files were kept for recovery.")
        }
        try remove(directory)
    }

    static func remove(_ directory: URL) throws {
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            let issue = error as NSError
            // Startup may have been cancelled before the folder was created.
            if issue.domain == NSCocoaErrorDomain && issue.code == NSFileNoSuchFileError { return }
            throw RecordingRecoveryError(folder: directory, reason: "The recording stopped, but its private files could not be removed. " + error.localizedDescription)
        }
    }
}

enum RecordingWriterState {
    case idle, starting, writing, finished, failed

    var isTerminal: Bool { self == .finished || self == .failed }
    var permitsImport: Bool { self == .finished }
    var awaitingWriter: Bool { self == .starting || self == .writing }

    mutating func didStart() -> Bool {
        guard self == .starting else { return false }
        self = .writing
        return true
    }

    mutating func rejectedStart() -> Bool {
        guard self == .starting else { return false }
        self = .failed
        return true
    }

    mutating func acknowledge(success: Bool) -> Bool {
        guard awaitingWriter else { return false }
        self = success ? .finished : .failed
        return true
    }
}

// The recording delegate can receive its first frame before startCapture returns.
// Both events must succeed before an optional camera session can open.
struct RecordingStreamStartup {
    var pending = true
    var authorized = false

    mutating func resolved(success: Bool) {
        pending = false
        authorized = success
    }

    func ready(writer: RecordingWriterState, stopping: Bool) -> Bool {
        authorized && writer == .writing && !stopping
    }
}

@MainActor
final class RecordingController: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    private enum Phase { case selecting, preparing, starting, recording, stopping, exporting, importing, discarding }
    private enum Target {
        case display(SCDisplay, CGRect?)
        case window(SCWindow)
    }
    private final class Run {
        let options: RecordingChoices
        let directory: URL
        var movie: URL { directory.appendingPathComponent("Recording.mp4") }
        var phase = Phase.selecting
        var stream: SCStream?
        var output: SCRecordingOutput?
        var camera: RecordingCamera?
        var cameraResult: Task<RecordingCameraClip, Error>?
        var indicator: RecordingIndicator?
        var progressDisplay = MovieProgressDisplay()
        var subject: RecordingClicks.Subject?
        var clicks: RecordingClicks?
        var startUptime = ProcessInfo.processInfo.systemUptime
        var stopRequested = false
        var startup = RecordingStreamStartup()
        var transportStopIssued = false
        var cameraEdge: Int?
        var writer = RecordingWriterState.idle
        var discard = false
        var waitingForFile = false
        var announced = false
        var interruption: Error?
        var permissionError: Error?
        var prepare: Task<Void, Never>?
        var finish: Task<Void, Never>?
        var timeout: Task<Void, Never>?
        init(_ options: RecordingChoices) {
            self.options = options
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("FrameRecording-" + UUID().uuidString, isDirectory: true)
        }
    }

    private var active: Run?
    private var choosing = false
    private let onFinish: (URL, MovieProgress) async throws -> Bool
    private let onError: (Error) -> Void
    private let onState: (Bool) -> Void
    private let onSavingProgress: (Int?) -> Void
    var isBusy: Bool { choosing || active != nil }

    init(onFinish: @escaping (URL, MovieProgress) async throws -> Bool, onError: @escaping (Error) -> Void,
         onState: @escaping (Bool) -> Void, onSavingProgress: @escaping (Int?) -> Void) {
        self.onFinish = onFinish
        self.onError = onError
        self.onState = onState
        self.onSavingProgress = onSavingProgress
    }

    func showOptions() {
        guard !isBusy else { active?.indicator?.reveal(); return }
        choosing = true
        let options = RecordingOptions()
        let choices = withExtendedLifetime(options) { options.choose() }
        choosing = false
        guard let choices else { onError(CancellationError()); return }
        LocalDiagnostics.shared.record(options: choices)
        let run = Run(choices)
        active = run
        run.prepare = Task {
            do { try await prepare(run) }
            catch {
                if active === run && !run.writer.isTerminal {
                    end(run, error: run.discard ? CancellationError() : error,
                        recover: run.camera != nil && !run.discard)
                }
            }
        }
    }

    @objc func stop() {
        guard let run = active else { return }
        switch run.phase {
        case .selecting, .preparing:
            cancel()
        case .starting, .recording:
            stopStream(run)
        case .stopping:
            if run.waitingForFile { showRecoveryChoices(run) }
        case .exporting:
            // The untouched screen movie is still available if encoding is cancelled.
            run.finish?.cancel()
        case .importing, .discarding:
            break
        }
    }

    func cancel() {
        if choosing { NSApp.abortModal(); return }
        guard let run = active else { return }
        guard run.phase != .discarding else { return }
        run.discard = true
        if run.phase == .exporting || run.phase == .importing { run.finish?.cancel(); return }
        if run.writer.awaitingWriter {
            run.stopRequested = true
            if run.waitingForFile {
                end(run, error: RecordingFailure("macOS did not confirm that the recording stopped."), recover: true)
            } else if run.phase == .starting || run.phase == .recording {
                stopStream(run)
            }
            return
        }
        if run.phase == .selecting {
            CaptureEngine.cancelSelection()
            if NSApp.modalWindow != nil { NSApp.abortModal() }
        }
        run.prepare?.cancel()
        run.finish?.cancel()
        end(run, error: CancellationError())
    }

    private func requireActive(_ run: Run) throws {
        try Task.checkCancellation()
        guard active === run else { throw CancellationError() }
    }

    private func prepare(_ run: Run) async throws {
        try requireActive(run)
        let fm = FileManager.default
        try fm.createDirectory(at: run.directory, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let target: Target
        switch run.options.target {
        case .area:
            let (display, area) = try await CaptureEngine.selectRegion(preset: CaptureEngine.areaPreset)
            target = .display(display, area)
        case .window:
            target = .window(try await CaptureEngine.selectWindow())
        case .display:
            let content = try await CaptureEngine.shareableContent()
            try requireActive(run)
            let names = content.displays.map { display in
                let screen = NSScreen.screens.first {
                    ($0.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
                }
                return "\(screen?.localizedName ?? "Display") (\(Int(display.frame.width)) × \(Int(display.frame.height)))"
            }
            let index = try RecordingOptions.pick(names, title: "Choose a display to record")
            target = .display(content.displays[index], nil)
        }
        try requireActive(run)
        run.phase = .preparing
        if run.options.microphone {
            guard await CapturePermissions.shared.requestIfNeeded(.microphone) else { throw CaptureFailure.microphonePermission }
            try requireActive(run)
        }
        if run.options.camera {
            LocalDiagnostics.shared.record(.cameraStarting)
            guard await CapturePermissions.shared.requestIfNeeded(.camera) else {
                LocalDiagnostics.shared.record(.cameraCaptureFailed, error: CameraFailure.permission)
                throw CameraFailure.permission
            }
            try requireActive(run)
        }
        run.indicator = RecordingIndicator(target: self, action: #selector(stop))
        let config = SCStreamConfiguration()
        let filter: SCContentFilter
        let points: CGSize
        switch target {
        case let .window(window):
            filter = SCContentFilter(desktopIndependentWindow: window)
            points = filter.contentRect.size
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
            run.subject = .window(window.windowID, points)
        case let .display(chosen, area):
            // Resolve again after the controls appear so the filter always
            // excludes this app, even if no app window was visible previously.
            var content = try await CaptureEngine.shareableContent()
            let pid = ProcessInfo.processInfo.processIdentifier
            if !content.applications.contains(where: { $0.processID == pid }) {
                try await Task.sleep(for: .milliseconds(150))
                content = try await CaptureEngine.shareableContent()
            }
            try requireActive(run)
            let own = content.applications.filter { $0.processID == pid }
            guard !own.isEmpty else { throw RecordingFailure("The recording controls could not be excluded. Try recording again.") }
            guard let display = content.displays.first(where: { $0.displayID == chosen.displayID }) else {
                throw CaptureFailure.missingDisplay
            }
            let desktopIcons = CaptureEngine.desktopIcons(in: content, hidden: run.options.hideDesktopIcons)
            filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: desktopIcons)
            let local = area ?? CGRect(origin: .zero, size: display.frame.size)
            guard CGRect(origin: .zero, size: display.frame.size).contains(local),
                  !local.isEmpty else { throw CaptureFailure.invalidArea }
            if let area { config.sourceRect = area }
            run.subject = .rect(local.offsetBy(dx: display.frame.minX, dy: display.frame.minY))
            points = local.size
        }
        let scale = min(CGFloat(max(1, filter.pointPixelScale)),
                        CGFloat(run.options.longestEdge) / max(1, max(points.width, points.height)))
        guard points.width > 0, points.height > 0 else { throw CaptureFailure.invalidArea }
        config.width = max(2, Int(points.width * scale) / 2 * 2)
        config.height = max(2, Int(points.height * scale) / 2 * 2)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(run.options.fps))
        config.queueDepth = 4
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.itur_709
        config.showsCursor = run.options.cursor
        config.showMouseClicks = run.options.clickStyle == .system
        config.capturesAudio = run.options.systemAudio
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = run.options.microphone
        config.scalesToFit = true
        let recording = SCRecordingOutputConfiguration()
        recording.outputURL = run.movie
        recording.outputFileType = .mp4
        recording.videoCodecType = run.options.gif ? .h264 : run.options.quality.captureCodec(
            for: CGSize(width: config.width, height: config.height), available: recording.availableVideoCodecTypes)
        let output = SCRecordingOutput(configuration: recording, delegate: self)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addRecordingOutput(output)
        run.stream = stream
        run.output = output
        if run.options.camera {
            let sourceEdge = max(config.width, config.height)
            run.cameraEdge = run.options.cameraPosition == .fullFrame ? sourceEdge :
                Int(ceil(CGFloat(sourceEdge) * run.options.cameraSize.widthFraction))
        }
        run.phase = .starting
        run.startUptime = ProcessInfo.processInfo.systemUptime
        run.writer = .starting
        run.timeout = Task {
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            if active === run && run.phase == .starting {
                stopStream(run)
            }
        }
        do {
            try await stream.startCapture()
        } catch {
            run.startup.resolved(success: false)
            guard active === run else { return }
            rememberFailure(error, in: run)
            if run.writer.rejectedStart() {
                LocalDiagnostics.shared.record(.screenWriterFailed, error: error)
            }
            if run.writer.isTerminal {
                finishClosedWriter(run)
            } else {
                stopStream(run)
                stopTransport(run)
            }
            return
        }
        run.startup.resolved(success: true)
        guard active === run else { try? await stream.stopCapture(); return }
        if run.writer.isTerminal {
            finishClosedWriter(run)
            stopTransport(run)
        } else if run.phase == .stopping {
            stopTransport(run)
        } else {
            startRecordingIfReady(run)
        }
    }

    static func recordingIssue(_ error: Error) -> Error {
        let issue = error as NSError
        guard issue.domain == SCStreamErrorDomain else { return error }
        switch issue.code {
        case SCStreamError.Code.failedToStartMicrophoneCapture.rawValue:
            return RecordingFailure("The microphone could not start. Check your selected input in System Settings → Sound and Framebar’s Microphone access in Privacy & Security, or turn off Microphone in Recording Options.")
        case SCStreamError.Code.failedToStartAudioCapture.rawValue:
            return RecordingFailure("Computer audio could not start. Check Framebar’s Screen & System Audio Recording access in System Settings → Privacy & Security, or turn off System audio in Recording Options.")
        default: return error
        }
    }

    private func rememberFailure(_ error: Error, in run: Run) {
        if let permission = CapturePermission.blocked(by: error) {
            run.permissionError = error
            if permission == .screen { CapturePermissions.shared.screenCaptureWasDenied() }
        }
        run.interruption = Self.recordingIssue(error)
    }

    private func startRecordingIfReady(_ run: Run) {
        guard run.phase == .starting, run.startup.ready(writer: run.writer, stopping: run.stopRequested) else { return }
        run.timeout?.cancel()
        run.phase = .recording
        run.announced = true
        onState(true)
        run.indicator?.running()
        if run.options.smartZoom || run.options.clickStyle.rendered, let subject = run.subject {
            run.clicks = RecordingClicks(subject: subject, start: run.startUptime)
        }
        if let edge = run.cameraEdge {
            Task {
                guard active === run, run.phase == .recording else { return }
                let camera = RecordingCamera(url: run.directory.appendingPathComponent("Camera.mov"), targetEdge: edge)
                run.camera = camera
                do {
                    try await camera.start()
                    LocalDiagnostics.shared.record(.cameraStarted)
                } catch {
                    LocalDiagnostics.shared.record(.cameraCaptureFailed, error: error)
                    if active === run && run.phase == .recording {
                        rememberFailure(error, in: run)
                        stopStream(run)
                    }
                }
            }
        }
    }

    private func stopIndicator(_ run: Run) {
        run.clicks?.stop()
        run.indicator?.saving("Finishing recording", percent: nil, action: nil)
        run.announced = false
        onState(false)
    }

    private func stopCamera(_ run: Run) {
        if let camera = run.camera, run.cameraResult == nil {
            camera.preventNewRecording()
            LocalDiagnostics.shared.record(.cameraFinishing)
            let requested = ProcessInfo.processInfo.systemUptime
            run.cameraResult = Task {
                do {
                    let clip = try await camera.finish(requestedAt: requested)
                    LocalDiagnostics.shared.record(.cameraFinished)
                    if let interruption = clip.interruption { LocalDiagnostics.shared.record(.cameraCaptureFailed, error: interruption.error) }
                    return clip
                } catch {
                    LocalDiagnostics.shared.record(.cameraCaptureFailed, error: error)
                    throw error
                }
            }
        }
    }

    private func stopStream(_ run: Run) {
        guard run.phase == .starting || run.phase == .recording else { return }
        run.phase = .stopping
        run.stopRequested = true
        stopIndicator(run)
        stopCamera(run)
        waitForFile(run)
        stopTransport(run)
    }

    private func stopTransport(_ run: Run) {
        // Stopping before startCapture replies can reject the stop and detach a
        // writer from a stream which macOS is still starting.
        guard !run.startup.pending, !run.transportStopIssued, let stream = run.stream else { return }
        run.transportStopIssued = true
        Task {
            do { try await stream.stopCapture() }
            catch {
                guard active === run && run.phase == .stopping else { return }
                if run.interruption == nil || CapturePermission.blocked(by: error) != nil { rememberFailure(error, in: run) }
                // If the stream cannot stop normally, detach its file writer
                // immediately and retry stopping the capture transport.
                if let output = run.output { try? stream.removeRecordingOutput(output) }
                try? await stream.stopCapture()
            }
        }
    }

    private func waitForFile(_ run: Run) {
        run.timeout?.cancel()
        run.timeout = Task {
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard active === run else { return }
            if run.writer.isTerminal && run.startup.pending {
                end(run, error: RecordingFailure("macOS did not confirm that screen recording started."), recover: true)
                return
            }
            guard run.writer.awaitingWriter else { return }
            if run.discard {
                // A deferred quit must receive an answer even if the OS writer
                // never closes. Its files stay protected for recovery.
                end(run, error: RecordingFailure("macOS did not confirm that the recording stopped."), recover: true)
                return
            }
            run.waitingForFile = true
            run.indicator?.saving("Waiting for the file", percent: nil, action: "Details…")
        }
    }

    private func showRecoveryChoices(_ run: Run) {
        let alert = NSAlert()
        alert.messageText = "Waiting for macOS to finish the recording"
        alert.informativeText = "You can keep waiting, or close this recording and keep its private files for recovery."
        alert.addButton(withTitle: "Keep Waiting")
        alert.addButton(withTitle: "Keep Recovery Folder")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn, active === run, run.writer.awaitingWriter else { return }
        end(run, error: RecordingFailure("macOS did not confirm that the recording finished."), recover: true)
    }

    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        let timestamp = ProcessInfo.processInfo.systemUptime
        let elapsed = recordingOutput.recordedDuration
        Task { @MainActor in
            guard let run = active, run.output === recordingOutput, run.writer.didStart() else { return }
            LocalDiagnostics.shared.record(.screenWriterStarted)
            let start = RecordingClock.firstFrame(requestedAt: run.startUptime, callbackAt: timestamp, elapsed: elapsed)
            run.startUptime = start
            startRecordingIfReady(run)
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in
            guard let run = active, run.output === recordingOutput, run.writer.acknowledge(success: true) else { return }
            LocalDiagnostics.shared.record(.screenWriterFinished)
            if !run.startup.pending { finishClosedWriter(run) }
        }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in
            guard let run = active, run.output === recordingOutput, run.writer.acknowledge(success: false) else { return }
            LocalDiagnostics.shared.record(.screenWriterFailed, error: error)
            rememberFailure(error, in: run)
            if !run.startup.pending { finishClosedWriter(run) }
        }
    }

    private func finishClosedWriter(_ run: Run) {
        guard run.phase != .exporting, run.phase != .importing, run.phase != .discarding else { return }
        guard run.writer.isTerminal else { return }
        if run.writer.permitsImport && run.startup.authorized { finish(run); return }
        run.phase = .exporting
        run.timeout?.cancel()
        stopIndicator(run)
        stopCamera(run)
        stopTransport(run)
        run.finish = Task {
            if let camera = run.cameraResult { _ = try? await camera.value }
            guard active === run else { return }
            end(run, error: run.discard ? CancellationError() : run.interruption, recover: !run.discard)
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard let run = active, run.stream === stream else { return }
            if !run.writer.awaitingWriter {
                if CapturePermission.blocked(by: error) != nil { rememberFailure(error, in: run) }
                return
            }
            let e = error as NSError
            if e.domain == SCStreamErrorDomain && e.code == -3817 { run.stopRequested = true }
            else { rememberFailure(error, in: run) }
            run.phase = .stopping
            stopIndicator(run)
            stopCamera(run)
            waitForFile(run)
        }
    }

    private func saveProgress(_ run: Run, title: String, through end: Double, action: String?) -> MovieProgress {
        let begin = Double(run.progressDisplay.percent) / 100
        let progress = MovieProgress(title, range: begin...max(begin, end)) { [weak self, weak run] stage, fraction in
            guard let self, let run, self.active === run else { return }
            let percent = run.progressDisplay.measured(fraction)
            run.indicator?.saving(stage, percent: percent, action: action)
            self.onSavingProgress(percent)
        }
        progress.waiting(title)
        return progress
    }

    private func finish(_ run: Run) {
        guard active === run, run.phase != .exporting else { return }
        guard run.writer.permitsImport else { return }
        run.phase = .exporting
        stopIndicator(run)
        stopCamera(run)
        run.timeout?.cancel()
        // The OS can finish a file because a source disappears or a disk fills.
        // Always stop the stream as well, even if the user never pressed Stop.
        stopTransport(run)
        run.finish = Task {
            if run.discard {
                if let camera = run.cameraResult { _ = try? await camera.value }
                end(run, error: CancellationError())
                return
            }
            let asset = AVURLAsset(url: run.movie)
            defer { withExtendedLifetime(asset) {} }
            let duration = try? await asset.load(.duration).seconds
            let tracks = try? await asset.loadTracks(withMediaType: .video)
            guard active === run else { return }
            guard let duration, duration.isFinite, duration > 0, let video = tracks?.first else {
                if let camera = run.cameraResult { _ = try? await camera.value }
                end(run, error: run.interruption ?? (run.stopRequested ? CancellationError() :
                    RecordingFailure("The screen recording did not produce a readable movie.")), recover: !run.discard)
                return
            }
            var result = run.movie
            var warning = run.interruption.map { RecordingFailure("Recording was interrupted. The recovered video is available. " + $0.localizedDescription) }
            let visual = RecordingRenderOptions(fps: run.options.fps, quality: run.options.quality,
                                               clickStyle: run.options.clickStyle, highlight: run.options.highlight,
                                               clicks: run.clicks?.clicks ?? [])
            var styled = false
            var cameraIssue: Error?
            var cameraEndedEarly = false
            if let cameraResult = run.cameraResult {
                let fullFrame = run.options.cameraPosition == .fullFrame
                let progress = saveProgress(run, title: fullFrame ? "Preparing camera video" : "Adding camera inset",
                                            through: run.options.gif ? 0.55 : 0.94, action: fullFrame ? nil : "Keep MP4")
                do {
                    let camera = try await cameraResult.value
                    cameraEndedEarly = camera.interruption != nil
                    try requireActive(run)
                    let composite = run.directory.appendingPathComponent("With Camera.mp4")
                    LocalDiagnostics.shared.record(.cameraExporting)
                    do {
                        try await RecordingExport.inset(screen: result, camera: camera, screenStart: run.startUptime,
                                                    fps: run.options.fps, position: run.options.cameraPosition,
                                                    size: run.options.cameraSize, shape: run.options.cameraShape,
                                                    quality: visual.quality, clickStyle: visual.clickStyle,
                                                    highlight: visual.highlight, clicks: visual.clicks,
                                                    destination: composite, progress: progress)
                    } catch {
                        if !Task.isCancelled { LocalDiagnostics.shared.record(.cameraExportFailed, error: error) }
                        throw error
                    }
                    LocalDiagnostics.shared.record(.cameraExported)
                    result = composite
                    styled = true
                } catch {
                    if fullFrame {
                        end(run, error: run.discard ? CancellationError() :
                            RecordingFailure("The full-frame camera video could not be created. " + error.localizedDescription),
                            recover: !run.discard)
                        return
                    }
                    if !Task.isCancelled { cameraIssue = error }
                }
            }
            guard active === run else { return }
            if result == run.movie && !Self.permitsScreenFallback(camera: run.options.camera, position: run.options.cameraPosition) {
                end(run, error: run.discard ? CancellationError() :
                    RecordingFailure("The full-frame camera export is unavailable. The private sources remain available for recovery."),
                    recover: !run.discard)
                return
            }
            let descriptions = try? await video.load(.formatDescriptions)
            let matchingColor = descriptions?.isEmpty == false && descriptions?.allSatisfy(RecordingSDR.tagged) == true
            let needsVisuals = visual.hasClickOverlay || (!run.options.gif && !matchingColor)
            var compressOnly = false
            if !styled && !needsVisuals && !run.options.gif && !Task.isCancelled {
                compressOnly = await visual.quality.shouldCompress(video, duration: duration, fps: visual.fps)
            }
            if !styled && (needsVisuals || compressOnly) && !Task.isCancelled {
                let progress = saveProgress(run, title: "Preparing video",
                                            through: run.options.gif ? 0.55 : 0.94, action: "Keep MP4")
                do {
                    let output = run.directory.appendingPathComponent("Finished.mp4")
                    try await RecordingExport.rendered(screen: result, camera: nil, screenStart: run.startUptime,
                                                       options: visual, destination: output, progress: progress)
                    result = compressOnly ? try RecordingQuality.smallerFile(original: result, encoded: output) : output
                } catch {
                    if !Task.isCancelled { warning = RecordingFailure("The original MP4 is available. " + error.localizedDescription) }
                }
            }
            guard active === run else { return }
            if run.options.gif && !Task.isCancelled {
                let progress = saveProgress(run, title: "Creating GIF", through: 0.94, action: "Keep MP4")
                do {
                    let gif = run.directory.appendingPathComponent("Recording.gif")
                    try await RecordingExport.gif(from: result, to: gif, fps: run.options.fps, progress: progress)
                    result = gif
                } catch {
                    if !Task.isCancelled {
                        warning = RecordingFailure("The GIF could not be created. The MP4 is available. " + error.localizedDescription)
                    }
                }
            }
            guard active === run else { return }
            if run.discard { end(run, error: CancellationError()); return }
            if run.options.smartZoom && result.pathExtension.lowercased() == "mp4" {
                do {
                    try run.clicks?.write(nextTo: result)
                    if run.clicks?.clicks.isEmpty == false { LocalDiagnostics.shared.record(.clicksSaved) }
                    else { LocalDiagnostics.shared.record(.clicksEmpty) }
                } catch {
                    LocalDiagnostics.shared.record(.clicksSaveFailed, error: error)
                    warning = RecordingFailure("The video is available, but click positions could not be saved.")
                }
            }
            if let cameraIssue {
                let message = "The camera inset could not be added. The screen recording is available. " + cameraIssue.localizedDescription
                warning = RecordingFailure([message, warning?.localizedDescription].compactMap { $0 }.joined(separator: " "))
            } else if cameraEndedEarly {
                let message = "The camera stopped before the screen recording ended."
                warning = RecordingFailure([message, warning?.localizedDescription].compactMap { $0 }.joined(separator: " "))
            }
            end(run, file: result, error: warning, cameraFailed: cameraIssue != nil || cameraEndedEarly)
        }
    }

    static func permitsScreenFallback(camera: Bool, position: RecordingCameraPosition) -> Bool {
        !camera || position != .fullFrame
    }

    private func end(_ run: Run, file: URL? = nil, error: Error?, recover: Bool = false, cameraFailed: Bool = false) {
        guard active === run, run.phase != .discarding else { return }
        let error = run.discard ? error : run.permissionError ?? error
        run.timeout?.cancel()
        run.clicks?.stop()
        if run.announced { run.announced = false; onState(false) }
        if run.phase != .exporting && run.phase != .importing { stopTransport(run) }
        run.camera?.abort()
        if run.discard && !run.writer.awaitingWriter {
            run.phase = .discarding
            run.indicator?.set("Discarding recording…", action: nil)
            run.finish = Task {
                let reply: Error
                do {
                    if let camera = run.camera, camera.awaitsWriter {
                        try await RecordingDiscard.afterWriterCloses(in: run.directory, register: camera.whenWriterCloses)
                    } else {
                        try RecordingDiscard.remove(run.directory)
                    }
                    reply = CancellationError()
                } catch let failure as RecordingRecoveryError {
                    reply = sourceRecoveryError(run, reason: failure.reason, keepInPlace: true)
                } catch { reply = error }
                guard active === run else { return }
                active = nil
                run.indicator?.close()
                onError(reply)
            }
            return
        }
        if let file, run.writer.permitsImport, run.camera?.awaitsWriter != true {
            let keptCamera = Self.prepareImport(file, cameraFailed: cameraFailed)
            if keptCamera {
                // Import can suspend for a recovery dialog or be interrupted by
                // a quit. Remember its sources before handing off the export.
                CameraSourceRecovery.shared.retain(run.directory, writersClosed: true, keepInPlace: true)
            }
            run.phase = .importing
            let progress = saveProgress(run, title: "Saving to history", through: 1, action: nil)
            // Keep MP4 cancels encoding. Its chosen file still needs a fresh,
            // separately cancellable import task to reach history.
            run.finish = Task {
                let saved: Bool
                do {
                    saved = try await onFinish(file, progress)
                } catch {
                    end(run, error: error, recover: true)
                    return
                }
                active = nil
                if saved { run.indicator?.saved() }
                else { run.indicator?.close() }
                let finalError = run.permissionError ?? error
                if keptCamera, let error = finalError {
                    // A failed History import can leave the completed movie
                    // queued at this same temporary path for a separate retry.
                    let pendingExport = FileManager.default.fileExists(atPath: file.path)
                    onError(sourceRecoveryError(run, reason: error.localizedDescription, keepInPlace: pendingExport))
                } else if let error = finalError { onError(error) }
            }
            return
        }
        active = nil
        run.indicator?.close()
        let fm = FileManager.default
        if run.writer.awaitingWriter {
            // Only a terminal writer callback authorizes reading or removing its movie.
            onError(sourceRecoveryError(run, reason: error?.localizedDescription ??
                "macOS did not confirm that the recording finished."))
            return
        }
        if let camera = run.camera, camera.awaitsWriter {
            onError(sourceRecoveryError(run, reason: "The camera did not confirm that it finished writing."))
            return
        }
        if recover && Self.hasRecoverableFile(in: run.directory) {
            onError(sourceRecoveryError(run, reason: "The recording could not be finalized. " +
                (error?.localizedDescription ?? "")))
            return
        } else {
            try? fm.removeItem(at: run.directory)
        }
        if let error { onError(error) }
    }

    private func sourceRecoveryError(_ run: Run, reason: String, keepInPlace: Bool = false) -> RecordingRecoveryError {
        guard run.options.camera else {
            return RecordingRecoveryError(folder: run.directory, reason: reason, cause: run.permissionError)
        }
        let closed = !run.writer.awaitingWriter && run.camera?.awaitsWriter != true
        let folder = CameraSourceRecovery.shared.retain(run.directory, writersClosed: closed, keepInPlace: keepInPlace)
        LocalDiagnostics.shared.record(.cameraSourcesRetained)
        return RecordingRecoveryError(folder: folder, reason: reason, cause: run.permissionError)
    }

    /// History imports the selected file and its click sidecar. If camera export
    /// failed, keep the raw inputs until the selected export has reached History or recovery.
    static func prepareImport(_ file: URL, cameraFailed: Bool) -> Bool {
        let fm = FileManager.default
        let directory = file.deletingLastPathComponent()
        let camera = directory.appendingPathComponent("Camera.mov")
        let keepCamera = cameraFailed && fm.fileExists(atPath: camera.path) &&
            (try? camera.resourceValues(forKeys: [.fileSizeKey]).fileSize) != 0
        let sidecar = file.deletingPathExtension().appendingPathExtension("framecursor.json")
        var keep: Set<String> = [file.lastPathComponent, sidecar.lastPathComponent]
        if keepCamera { keep.formUnion(["Camera.mov", "Recording.mp4"]) }
        let children = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for child in children where !keep.contains(child.lastPathComponent) { try? fm.removeItem(at: child) }
        return keepCamera
    }

    static func hasRecoverableFile(in directory: URL) -> Bool {
        // Only discard a failed startup folder when every file is known to be empty.
        do {
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            return try files.contains { file in
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
                return size != 0
            }
        } catch {
            return true
        }
    }
}
