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
        try await waitForClose(in: directory, timeout: timeout, register: register)
        try remove(directory)
    }

    static func waitForClose(in directory: URL, timeout: Duration,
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

// A writer callback can precede the reply to startCapture.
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

// The camera starts only after ScreenCaptureKit authorizes this stream and
// delivers an actual picture. No screen or audio file is written during warmup.
final class RecordingScreenProbe: NSObject, SCStreamOutput {
    let samples = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var signaled = false // Only accessed on the probe's serial sample queue.

    @MainActor func waitForPicture(startScreen: () async throws -> Void) async throws {
        // ScreenCaptureKit can send a picture while authorization is still
        // resolving. Both events must succeed before opening a camera.
        try await startScreen()
        var iterator = samples.stream.makeAsyncIterator()
        guard await iterator.next() != nil else { throw CancellationError() }
        try Task.checkCancellation()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !signaled, type == .screen, sampleBuffer.isValid, sampleBuffer.imageBuffer != nil,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]], let value = info.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: value), status == .complete || status == .started else { return }
        signaled = true
        samples.continuation.yield(())
        samples.continuation.finish()
    }
}

@MainActor
final class RecordingController: NSObject, SCStreamDelegate, SCRecordingOutputDelegate {
    enum WaitChoice { case keepWaiting, keepRecoveryFolder }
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
        var screenProbe: RecordingScreenProbe?
        var cameraResult: Task<RecordingCameraClip, Error>?
        var cameraStopRequestedAt: TimeInterval?
        var indicator: RecordingIndicator?
        var progressDisplay = MovieProgressDisplay()
        var subject: RecordingClicks.Subject?
        var clicks: RecordingClicks?
        var startUptime = ProcessInfo.processInfo.systemUptime
        var stopRequested = false
        var didRecord = false
        var startup = RecordingStreamStartup()
        var transportStopIssued = false
        var writer = RecordingWriterState.idle
        var discard = false
        var waitingForFile = false
        var waitingForCamera = false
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
    private let beforeStartCapture: (() async -> Void)?
    private let sourceRecovery: CameraSourceRecovery
    private let cameraFinishTimeout: TimeInterval
    private let discardTimeout: Duration
    private let fileWaitTimeout: Duration
    private let chooseWaitAction: ((String, String) -> WaitChoice)?
    var isBusy: Bool { choosing || active != nil }
    var isDiscarding: Bool { active?.discard == true }
    var isWaitingForCamera: Bool { active?.waitingForCamera == true }
    var isWaitingForFile: Bool { active?.waitingForFile == true }

    init(onFinish: @escaping (URL, MovieProgress) async throws -> Bool, onError: @escaping (Error) -> Void,
         onState: @escaping (Bool) -> Void, onSavingProgress: @escaping (Int?) -> Void,
         beforeStartCapture: (() async -> Void)? = nil,
         sourceRecovery: CameraSourceRecovery? = nil,
         cameraFinishTimeout: TimeInterval = 12,
         discardTimeout: Duration = .seconds(15),
         fileWaitTimeout: Duration = .seconds(20),
         chooseWaitAction: ((String, String) -> WaitChoice)? = nil) {
        self.onFinish = onFinish
        self.onError = onError
        self.onState = onState
        self.onSavingProgress = onSavingProgress
        self.beforeStartCapture = beforeStartCapture
        self.sourceRecovery = sourceRecovery ?? .shared
        self.cameraFinishTimeout = cameraFinishTimeout
        self.discardTimeout = discardTimeout
        self.fileWaitTimeout = fileWaitTimeout
        self.chooseWaitAction = chooseWaitAction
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
            if run.waitingForCamera {
                showCameraWaitChoices(run)
            } else if run.camera?.awaitsWriter != true {
                // The untouched screen movie is still available if encoding is cancelled.
                run.finish?.cancel()
            }
        case .importing, .discarding:
            break
        }
    }

    func cancel() {
        if choosing { NSApp.abortModal(); return }
        guard let run = active else { return }
        run.discard = true
        guard run.phase != .discarding else { return }
        if run.phase == .exporting || run.phase == .importing {
            run.waitingForCamera = false
            run.cameraResult?.cancel()
            run.finish?.cancel()
            return
        }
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
        run.cameraResult?.cancel()
        run.finish?.cancel()
        end(run, error: CancellationError())
    }

    private func requireActive(_ run: Run) throws {
        try Task.checkCancellation()
        guard active === run, !run.discard, run.phase != .discarding else { throw CancellationError() }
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
        if run.options.camera {
            let sourceEdge = max(config.width, config.height)
            let cameraEdge = run.options.cameraPosition == .fullFrame ? sourceEdge :
                Int(ceil(CGFloat(sourceEdge) * run.options.cameraSize.widthFraction))
            let preview = SCStreamConfiguration()
            preview.width = min(config.width, 160)
            preview.height = min(config.height, 160)
            preview.sourceRect = config.sourceRect
            preview.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            preview.showsCursor = false
            // The probe needs only a picture. Open selected audio devices
            // once, when the real recording starts.
            let probeStream = SCStream(filter: filter, configuration: preview, delegate: self)
            try await prepareCamera(run, screen: probeStream, edge: cameraEdge)
            try requireActive(run)
        }
        if let beforeStartCapture {
            await beforeStartCapture()
            try requireActive(run)
        }
        // Attach before starting the actual recording stream. ScreenCaptureKit
        // guarantees its first sample even when the desktop is completely still.
        try stream.addRecordingOutput(output)
        run.stream = stream
        run.output = output
        run.startup = RecordingStreamStartup()
        run.phase = .starting
        run.startUptime = ProcessInfo.processInfo.systemUptime
        run.writer = .starting
        run.timeout?.cancel()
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

    private func prepareCamera(_ run: Run, screen: SCStream, edge: Int) async throws {
        let probe = RecordingScreenProbe()
        try screen.addStreamOutput(probe, type: .screen, sampleHandlerQueue: DispatchQueue(label: "recording.screen-readiness"))
        run.screenProbe = probe
        run.stream = screen
        run.timeout = Task {
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard active === run, run.phase == .preparing else { return }
            end(run, error: RecordingFailure("The screen and camera did not finish starting."), recover: true)
        }
        try await probe.waitForPicture {
            do { try await screen.startCapture() }
            catch {
                run.startup.resolved(success: false)
                guard active === run, !run.discard else { throw CancellationError() }
                rememberFailure(error, in: run)
                throw error
            }
            run.startup.resolved(success: true)
            guard active === run, run.phase == .preparing, !run.discard else {
                try? await screen.stopCapture()
                throw CancellationError()
            }
        }
        try requireActive(run)
        let camera = RecordingCamera(url: run.directory.appendingPathComponent("Camera.mov"), targetEdge: edge)
        run.camera = camera
        run.indicator?.set("Starting camera…", action: "Stop")
        do {
            try await camera.start()
            LocalDiagnostics.shared.record(.cameraStarted)
        } catch {
            LocalDiagnostics.shared.record(.cameraCaptureFailed, error: error)
            throw error
        }
        try requireActive(run)
        try await screen.stopCapture()
        run.stream = nil
        run.screenProbe = nil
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
        run.didRecord = true
        run.announced = true
        onState(true)
        run.indicator?.running()
        if run.options.smartZoom || run.options.clickStyle.rendered, let subject = run.subject {
            run.clicks = RecordingClicks(subject: subject, start: run.startUptime)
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
            run.cameraStopRequestedAt = requested
            let timeout = cameraFinishTimeout
            run.cameraResult = Task {
                try await camera.finish(requestedAt: requested, timeout: timeout)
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
        let timeout = fileWaitTimeout
        run.timeout = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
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

    private func promptWaitAction(title: String, message: String,
                                  dismissWhen: ((@escaping () -> Void) -> Void)? = nil) -> WaitChoice {
        if let chooseWaitAction {
            return chooseWaitAction(title, message)
        }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "Keep Waiting")
        alert.addButton(withTitle: "Keep Recovery Folder")
        let window = alert.window
        dismissWhen? {
            Task { @MainActor [weak window] in
                guard let window, NSApp.modalWindow === window else { return }
                NSApp.stopModal(withCode: .alertFirstButtonReturn)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn ? .keepRecoveryFolder : .keepWaiting
    }

    private func showRecoveryChoices(_ run: Run) {
        guard active === run, run.writer.awaitingWriter else { return }
        let choice = promptWaitAction(
            title: "Waiting for macOS to finish the recording",
            message: "You can keep waiting, or close this recording and keep its private files for recovery."
        )
        guard choice == .keepRecoveryFolder, active === run, run.writer.awaitingWriter else { return }
        end(run, error: RecordingFailure("macOS did not confirm that the recording finished."), recover: true)
    }

    private func showCameraWaitChoices(_ run: Run) {
        guard active === run, run.waitingForCamera, let camera = run.camera, camera.awaitsWriter else { return }
        let choice = promptWaitAction(
            title: "Waiting for the camera to finish",
            message: "You can keep waiting for the camera video, or stop waiting and keep the private recording files for recovery.",
            dismissWhen: { camera.whenWriterCloses($0) }
        )
        // Re-check writer state after modal closes so a late success always wins.
        guard choice == .keepRecoveryFolder, active === run, run.waitingForCamera, camera.awaitsWriter else { return }
        run.waitingForCamera = false
        run.finish?.cancel()
        run.cameraResult?.cancel()
        LocalDiagnostics.shared.record(.cameraCaptureFailed, error: CameraFailure.finishTimeout)
        end(run, error: RecordingFailure("The camera did not confirm that it finished writing."), recover: true)
    }

    private func awaitCamera(_ run: Run) async throws -> RecordingCameraClip {
        guard let camera = run.camera, let initial = run.cameraResult else {
            throw CameraFailure.noSamples
        }
        let requested = run.cameraStopRequestedAt ?? ProcessInfo.processInfo.systemUptime
        let fullFrame = run.options.cameraPosition == .fullFrame
        if camera.awaitsWriter {
            run.indicator?.saving(fullFrame ? "Preparing camera video" : "Finishing camera", percent: nil, action: nil)
        }
        func accept(_ clip: RecordingCameraClip) -> RecordingCameraClip {
            LocalDiagnostics.shared.record(.cameraFinished)
            if let interruption = clip.interruption {
                LocalDiagnostics.shared.record(.cameraCaptureFailed, error: interruption.error)
            }
            return clip
        }
        do {
            return accept(try await initial.value)
        } catch CameraFailure.finishTimeout {
            guard active === run, !run.discard else { throw CancellationError() }
            // Accept a late success that arrived after the initial timeout
            // (for example, while the screen writer was still finishing).
            if let settled = await camera.currentResult(requestedAt: requested) {
                do { return accept(try settled.get()) }
                catch {
                    if !(error is CancellationError) { LocalDiagnostics.shared.record(.cameraCaptureFailed, error: error) }
                    throw error
                }
            }
            guard active === run, !run.discard else { throw CancellationError() }
            run.waitingForCamera = true
            run.indicator?.saving("Waiting for camera", percent: nil, action: "Details…")
            defer { run.waitingForCamera = false }
            do {
                return accept(try await camera.finish(requestedAt: requested, timeout: nil))
            } catch {
                if !(error is CancellationError) { LocalDiagnostics.shared.record(.cameraCaptureFailed, error: error) }
                throw error
            }
        } catch {
            if !(error is CancellationError) { LocalDiagnostics.shared.record(.cameraCaptureFailed, error: error) }
            throw error
        }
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
            if !run.discard, let camera = run.cameraResult { _ = try? await camera.value }
            guard active === run else { return }
            end(run, error: run.discard ? CancellationError() : run.interruption, recover: !run.discard)
        }
    }

    private static func readableScreen(in asset: AVAsset) async -> (Double, AVAssetTrack)? {
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0,
              let video = try? await asset.loadTracks(withMediaType: .video).first else { return nil }
        return (duration, video)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard let run = active, run.stream === stream else { return }
            if run.phase == .preparing {
                rememberFailure(error, in: run)
                end(run, error: run.interruption, recover: true)
                return
            }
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
                run.cameraResult?.cancel()
                end(run, error: CancellationError())
                return
            }
            let asset = AVURLAsset(url: run.movie)
            defer { withExtendedLifetime(asset) {} }
            let readable = await Self.readableScreen(in: asset)
            guard active === run else { return }
            if run.discard {
                run.cameraResult?.cancel()
                end(run, error: CancellationError())
                return
            }
            guard let (duration, video) = readable else {
                if !run.discard, let camera = run.cameraResult { _ = try? await camera.value }
                guard active === run else { return }
                let failure: Error
                if run.discard {
                    failure = CancellationError()
                } else if let interruption = run.interruption {
                    failure = interruption
                } else if run.stopRequested && !run.didRecord && !Self.hasRecoverableFile(in: run.directory) {
                    failure = CancellationError()
                } else {
                    failure = RecordingFailure("The screen recording did not produce a readable movie.")
                }
                end(run, error: failure, recover: !run.discard, discardPreroll: !run.didRecord && run.camera != nil)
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
            if run.cameraResult != nil {
                let fullFrame = run.options.cameraPosition == .fullFrame
                do {
                    let camera = try await awaitCamera(run)
                    cameraEndedEarly = camera.interruption != nil
                    try requireActive(run)
                    if run.discard { end(run, error: CancellationError()); return }
                    let progress = saveProgress(run, title: fullFrame ? "Preparing camera video" : "Adding camera inset",
                                                through: run.options.gif ? 0.55 : 0.94, action: fullFrame ? nil : "Keep MP4")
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
                    guard active === run else { return }
                    if run.discard {
                        end(run, error: CancellationError())
                        return
                    }
                    if run.camera?.awaitsWriter == true {
                        end(run, error: RecordingFailure("The camera did not confirm that it finished writing."), recover: true)
                        return
                    }
                    if fullFrame {
                        end(run, error: RecordingFailure("The full-frame camera video could not be created. " + error.localizedDescription),
                            recover: true)
                        return
                    }
                    if !Task.isCancelled {
                        cameraIssue = error is CancellationError ? CameraFailure.noSamples : error
                    }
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

    private func end(_ run: Run, file: URL? = nil, error: Error?, recover: Bool = false,
                     cameraFailed: Bool = false, discardPreroll: Bool? = nil) {
        guard active === run, run.phase != .discarding else { return }
        let error = run.discard ? error : run.permissionError ?? error
        run.timeout?.cancel()
        run.screenProbe?.samples.continuation.finish()
        run.clicks?.stop()
        if run.announced { run.announced = false; onState(false) }
        if run.phase != .exporting && run.phase != .importing { stopTransport(run) }
        run.camera?.abort()
        if file == nil, !run.discard, !run.didRecord, run.camera != nil, run.writer.isTerminal, discardPreroll == nil {
            // Even a failed screen writer can leave a readable clip. Inspect
            // only after its terminal callback, including on startup timeout.
            run.phase = .exporting
            run.finish = Task {
                let readable = await Self.readableScreen(in: AVURLAsset(url: run.movie))
                end(run, error: error, recover: recover, discardPreroll: readable == nil)
            }
            return
        }
        // Camera preroll from an abandoned setup was never announced as a
        // recording. Close the writer before removing it, including on failure.
        let abandonedSetup = discardPreroll == true || (run.phase == .preparing && run.camera != nil && run.writer == .idle)
        if (run.discard || abandonedSetup) && !run.writer.awaitingWriter {
            run.phase = .discarding
            run.indicator?.set("Discarding recording…", action: nil)
            let timeout = discardTimeout
            run.finish = Task {
                let reply: Error
                do {
                    if let camera = run.camera, camera.awaitsWriter {
                        try await RecordingDiscard.waitForClose(in: run.directory, timeout: timeout, register: camera.whenWriterCloses)
                    }
                    if abandonedSetup && !run.discard {
                        try RecordingDiscard.remove(run.directory.appendingPathComponent("Camera.mov"))
                    }
                    if abandonedSetup && !run.discard && Self.hasRecoverableFile(in: run.directory) {
                        // The interrupted screen container can have recoverable
                        // bytes even if AVFoundation cannot open it yet.
                        reply = sourceRecoveryError(run, reason: error?.localizedDescription ?? "Screen recording failed to start.")
                    } else {
                        try RecordingDiscard.remove(run.directory)
                        reply = abandonedSetup && !run.discard ? error ?? CancellationError() : CancellationError()
                    }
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
                sourceRecovery.retain(run.directory, writersClosed: true, keepInPlace: true)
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
            onError(sourceRecoveryError(run, reason: error?.localizedDescription ??
                "The camera did not confirm that it finished writing."))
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
        let closed = !run.writer.awaitingWriter && run.camera?.awaitsWriter != true
        let folder = sourceRecovery.retain(run.directory, writersClosed: closed, keepInPlace: keepInPlace)
        if run.options.camera { LocalDiagnostics.shared.record(.cameraSourcesRetained) }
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

    #if FRAMEBAR_TESTING
    func beginSimulatedRun(options: RecordingChoices, movieSample: URL?, cameraSample: URL? = nil,
                           writerState: RecordingWriterState, authorized: Bool = true,
                           startWaitForFile: Bool = false) throws -> (directory: URL, camera: RecordingCamera?) {
        let fm = FileManager.default
        let run = Run(options)
        try fm.createDirectory(at: run.directory, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        if let movieSample { try fm.copyItem(at: movieSample, to: run.movie) }
        var simulatedCamera: RecordingCamera?
        if options.camera {
            let cameraURL = run.directory.appendingPathComponent("Camera.mov")
            if let cameraSample { try fm.copyItem(at: cameraSample, to: cameraURL) }
            let camera = RecordingCamera(url: cameraURL, targetEdge: 320)
            camera.fileOutput(AVCaptureMovieFileOutput(), didStartRecordingTo: cameraURL, from: [])
            run.camera = camera
            simulatedCamera = camera
        }
        run.phase = .stopping
        run.didRecord = true
        run.stopRequested = true
        run.writer = writerState
        run.startup.resolved(success: authorized)
        active = run
        if startWaitForFile { waitForFile(run) }
        return (run.directory, simulatedCamera)
    }

    func simulateStopCamera() {
        guard let run = active else { return }
        stopCamera(run)
    }

    func simulateCameraPreparation(screenStarting: Bool = false) {
        guard let run = active else { return }
        run.phase = screenStarting ? .starting : .preparing
        run.didRecord = false
        run.stopRequested = false
    }

    func simulateScreenWriterClosed(success: Bool, error: Error? = nil) {
        guard let run = active else { return }
        if let error { rememberFailure(error, in: run) }
        if run.writer.awaitingWriter {
            _ = run.writer.acknowledge(success: success)
        }
        finishClosedWriter(run)
    }

    func simulateInterruptedEnd(error: Error) {
        guard let run = active else { return }
        end(run, error: error, recover: true)
    }
    #endif
}
