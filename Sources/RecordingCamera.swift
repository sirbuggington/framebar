import AVFoundation
import Foundation

enum CameraFailure: Int, CustomNSError {
    case permission = 1, noDevice = 2, inputRejected = 3, outputRejected = 4, noVideoPort = 5, connectionRejected = 6
    case sessionStart = 7, startTimeout = 8, finishTimeout = 9, noSamples = 10, missingTrack = 11, noOverlap = 12, endedEarly = 13

    static let errorDomain = "FramebarCamera"
    var errorCode: Int { rawValue }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: message] }

    private var message: String {
        switch self {
        case .permission: return "Allow Camera in System Settings → Privacy & Security, or turn it off in Recording Options."
        case .noDevice: return "No camera is connected."
        case .inputRejected: return "The camera could not be opened."
        case .outputRejected: return "The camera could not record video."
        case .noVideoPort: return "The selected camera has no video source."
        case .connectionRejected: return "The camera video connection is unavailable."
        case .sessionStart: return "The camera did not start."
        case .startTimeout: return "The camera did not start recording."
        case .finishTimeout: return "The camera could not finish its video."
        case .noSamples: return "The camera did not produce a video."
        case .missingTrack: return "A video track needed for the camera inset is missing."
        case .noOverlap: return "The camera and screen recordings did not overlap."
        case .endedEarly: return "The camera stopped before the screen recording ended."
        }
    }
}

struct RecordingCameraClip {
    struct Interruption {
        let at: TimeInterval
        let error: Error
    }
    let url: URL
    let startUptime: TimeInterval
    var interruption: Interruption?

    static func finished(url: URL, began: TimeInterval?, ended: TimeInterval, stopping: Bool, error: Error?) throws -> Self {
        if let error, (error as NSError).userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool != true {
            throw error
        }
        guard let began else { throw CameraFailure.noSamples }
        let interruption: Interruption? = stopping ? nil : .init(at: ended, error: error ?? CameraFailure.endedEarly)
        return Self(url: url, startUptime: began, interruption: interruption)
    }

    func atRequestedStop(_ time: TimeInterval) -> Self {
        // Both capture writers can stop during the same user action.
        guard let interruption, time - interruption.at < 0.15 else { return self }
        return Self(url: url, startUptime: startUptime)
    }
}

enum RecordingClock {
    /// A delayed start callback can already include recorded media. Its first
    /// frame still has to fall between the start request and this callback.
    static func firstFrame(requestedAt: TimeInterval, callbackAt: TimeInterval, elapsed: CMTime) -> TimeInterval {
        let duration = elapsed.seconds
        guard duration.isFinite && duration > 0 else { return callbackAt }
        return max(requestedAt, callbackAt - duration)
    }
}

/// Records video only. ScreenCaptureKit handles microphone access separately.
final class RecordingCamera: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    // Read and written only on the camera queue, including cancellation before registration.
    private final class WaitToken: @unchecked Sendable { var cancelled = false }
    private let queue = DispatchQueue(label: "recording.camera")
    private let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let url: URL
    private let targetEdge: Int
    private var startReply: CheckedContinuation<Void, Error>?
    private var stopReply: CheckedContinuation<RecordingCameraClip, Error>?
    private var stopToken: WaitToken?
    private var began: TimeInterval?
    private var requestedAt: TimeInterval = 0
    private var result: Result<RecordingCameraClip, Error>?
    private var stopping = false
    private let writerLock = NSLock()
    private var abortRequested = false
    private var writerPending = false
    private var writerFinished = false
    private var afterWriter: [() -> Void] = []

    var awaitsWriter: Bool {
        writerLock.lock()
        defer { writerLock.unlock() }
        return writerPending
    }

    func whenWriterCloses(_ body: @escaping () -> Void) {
        writerLock.lock()
        if writerPending { afterWriter.append(body); writerLock.unlock() }
        else { writerLock.unlock(); body() }
    }

    private func claimWriter() -> Bool {
        writerLock.lock()
        defer { writerLock.unlock() }
        guard !abortRequested, !writerFinished else { return false }
        writerPending = true
        return true
    }

    // A stop can arrive while the camera queue is still configuring the device.
    // Publish that intent immediately, ahead of the queued AVFoundation work.
    func preventNewRecording() {
        writerLock.lock()
        abortRequested = true
        writerLock.unlock()
    }

    private var canStart: Bool {
        writerLock.lock()
        defer { writerLock.unlock() }
        return !abortRequested
    }

    init(url: URL, targetEdge: Int) {
        self.url = url
        self.targetEdge = targetEdge
    }

    static func presets(for targetEdge: Int) -> [AVCaptureSession.Preset] {
        let sizes: [(Int, AVCaptureSession.Preset)] = [(640, .vga640x480), (1280, .hd1280x720),
                                                      (1920, .hd1920x1080), (3840, .hd4K3840x2160)]
        return sizes.filter { $0.0 >= targetEdge }.map { $0.1 } + [.high] +
               sizes.reversed().filter { $0.0 < targetEdge }.map { $0.1 }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.result == nil, self.canStart else { continuation.resume(throwing: CancellationError()); return }
                self.startReply = continuation
                do {
                    guard !self.stopping, !self.session.isRunning else { throw CancellationError() }
                    guard let device = AVCaptureDevice.default(for: .video) else {
                        throw CameraFailure.noDevice
                    }
                    let input = try AVCaptureDeviceInput(device: device)
                    self.session.beginConfiguration()
                    guard self.session.canAddInput(input) else {
                        self.session.commitConfiguration()
                        throw CameraFailure.inputRejected
                    }
                    self.session.addInputWithNoConnections(input)
                    if let preset = Self.presets(for: self.targetEdge).first(where: { self.session.canSetSessionPreset($0) }) {
                        self.session.sessionPreset = preset
                    }
                    guard self.session.canAddOutput(self.output) else {
                        self.session.commitConfiguration()
                        throw CameraFailure.outputRejected
                    }
                    self.session.addOutputWithNoConnections(self.output)
                    guard let videoPort = input.ports.first(where: { $0.mediaType == .video && $0.isEnabled }) else {
                        self.session.commitConfiguration()
                        throw CameraFailure.noVideoPort
                    }
                    // A camera may expose a microphone on the same device.
                    // Connect its video port explicitly so audio stays opt-in.
                    let connection = AVCaptureConnection(inputPorts: [videoPort], output: self.output)
                    guard self.session.canAddConnection(connection) else {
                        self.session.commitConfiguration()
                        throw CameraFailure.connectionRejected
                    }
                    self.session.addConnection(connection)
                    self.session.commitConfiguration()
                    guard connection.isEnabled else { throw CameraFailure.connectionRejected }
                    guard self.canStart else { throw CancellationError() }
                    self.session.startRunning()
                    guard self.session.isRunning else { throw CameraFailure.sessionStart }
                    guard self.claimWriter() else { self.session.stopRunning(); throw CancellationError() }
                    self.requestedAt = ProcessInfo.processInfo.systemUptime
                    self.output.startRecording(to: self.url, recordingDelegate: self)
                    self.queue.asyncAfter(deadline: .now() + 10) {
                        guard self.startReply != nil else { return }
                        self.complete(.failure(CameraFailure.startTimeout))
                    }
                } catch {
                    self.complete(.failure(error))
                }
            }
        }
    }

    func currentResult(requestedAt requested: TimeInterval) async -> Result<RecordingCameraClip, Error>? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.result?.map { $0.atRequestedStop(requested) })
            }
        }
    }

    func finish(requestedAt requested: TimeInterval, timeout: TimeInterval? = 12) async throws -> RecordingCameraClip {
        let token = WaitToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    if let result = self.result {
                        continuation.resume(with: result.map { $0.atRequestedStop(requested) })
                        return
                    }
                    if token.cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if let previous = self.stopReply {
                        previous.resume(throwing: CancellationError())
                        self.stopReply = nil
                        self.stopToken = nil
                    }
                    self.stopToken = token
                    self.stopReply = continuation
                    self.stopping = true
                    if self.startReply == nil && self.began == nil && !self.awaitsWriter {
                        self.complete(.failure(CameraFailure.noSamples))
                        return
                    }
                    if self.output.isRecording { self.output.stopRecording() }
                    // A slow writer close must not poison a late success; keep
                    // result unset so the finish callback can still succeed.
                    if let timeout {
                        self.queue.asyncAfter(deadline: .now() + max(0, timeout)) {
                            guard self.stopToken === token, let reply = self.stopReply else { return }
                            self.stopToken = nil
                            self.stopReply = nil
                            reply.resume(throwing: CameraFailure.finishTimeout)
                        }
                    }
                }
            }
        } onCancel: {
            queue.async {
                token.cancelled = true
                guard self.stopToken === token, let reply = self.stopReply else { return }
                self.stopToken = nil
                self.stopReply = nil
                reply.resume(throwing: CancellationError())
            }
        }
    }

    func abort() {
        preventNewRecording()
        queue.async {
            self.stopping = true
            self.complete(.failure(CancellationError()))
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                    from connections: [AVCaptureConnection]) {
        let timestamp = ProcessInfo.processInfo.systemUptime
        let elapsed = output.recordedDuration
        writerLock.lock()
        if !abortRequested && !writerFinished { writerPending = true }
        writerLock.unlock()
        queue.async {
            guard self.result == nil else {
                if self.output.isRecording { self.output.stopRecording() }
                return
            }
            self.began = RecordingClock.firstFrame(requestedAt: self.requestedAt, callbackAt: timestamp, elapsed: elapsed)
            self.startReply?.resume()
            self.startReply = nil
            if self.stopping && self.output.isRecording { self.output.stopRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection], error: Error?) {
        let ended = ProcessInfo.processInfo.systemUptime
        writerLock.lock()
        writerFinished = true
        writerPending = false
        let cleanups = afterWriter
        afterWriter.removeAll()
        writerLock.unlock()
        queue.async {
            defer { cleanups.forEach { $0() } }
            self.complete(Result { try .finished(url: outputFileURL, began: self.began, ended: ended,
                                                  stopping: self.stopping, error: error) })
        }
    }

    private func complete(_ value: Result<RecordingCameraClip, Error>) {
        guard result == nil else { return }
        result = value
        if output.isRecording { output.stopRecording() }
        if session.isRunning { session.stopRunning() }
        if let startReply {
            startReply.resume(with: value.map { _ in () })
            self.startReply = nil
        }
        stopToken = nil
        stopReply?.resume(with: value)
        stopReply = nil
    }
}

enum RecordingExport {
    /// The first frames of the two recordings can arrive at different times.
    static func inset(screen: URL, camera: RecordingCameraClip, screenStart: TimeInterval,
                      fps: Int, position: RecordingCameraPosition = .bottomRight,
                      size: RecordingCameraSize = .medium, shape: RecordingCameraShape = .rectangle,
                      quality: RecordingQuality = .automatic, clickStyle: RecordingClickStyle = .off,
                      highlight: RecordingHighlight = .init(), clicks: [RecordingClick] = [], destination: URL,
                      progress: MovieProgress = .silent) async throws {
        let options = RecordingRenderOptions(fps: fps, quality: quality, position: position, size: size,
                                             shape: shape, clickStyle: clickStyle, highlight: highlight, clicks: clicks)
        // Each encoder gets a fresh private output. A failed hardware or
        // pixel-format negotiation must not prevent a compatible second attempt.
        let folder = destination.deletingLastPathComponent()
        let direct = folder.appendingPathComponent("Inset-" + UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: direct) }
        do {
            try await rendered(screen: screen, camera: camera, screenStart: screenStart, options: options,
                               destination: direct, progress: progress)
        } catch {
            try checkCameraRetry(error)
            try? FileManager.default.removeItem(at: direct)
            if !options.hasClickOverlay && (shape == .rectangle || position == .fullFrame) {
                let layers = folder.appendingPathComponent("Layers-" + UUID().uuidString + ".mp4")
                defer { try? FileManager.default.removeItem(at: layers) }
                let exported: Bool
                do {
                    exported = try await layered(screen: screen, camera: camera, screenStart: screenStart,
                                                 options: options, destination: layers, progress: progress)
                } catch {
                    try checkCameraRetry(error)
                    exported = false
                }
                if exported {
                    try Task.checkCancellation()
                    try FileManager.default.moveItem(at: layers, to: destination)
                    return
                }
            }
            try await rendered(screen: screen, camera: camera, screenStart: screenStart, options: options,
                               destination: destination, progress: progress, directCamera: false)
            return
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: direct, to: destination)
    }

    private static func checkCameraRetry(_ error: Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || error is CameraFailure { throw error }
        LocalDiagnostics.shared.record(.cameraExportRetry, error: error)
    }

    private static func layered(screen: URL, camera: RecordingCameraClip, screenStart: TimeInterval,
                                options: RecordingRenderOptions, destination: URL, progress: MovieProgress) async throws -> Bool {
        let screenAsset = try LocalMovieAsset.open(screen)
        let cameraAsset = try LocalMovieAsset.open(camera.url)
        defer { withExtendedLifetime((screenAsset, cameraAsset)) {} }
        guard let screenTrack = try await screenAsset.loadTracks(withMediaType: .video).first,
              let camTrack = try await cameraAsset.loadTracks(withMediaType: .video).first else {
            throw CameraFailure.missingTrack
        }
        let composition = AVMutableComposition()
        guard let base = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let overlay = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw RecordingFailure("The video editor could not create a camera layer.")
        }
        let baseRange = try await screenTrack.load(.timeRange)
        // The renderer can keep leading audio and hold a static screen's last
        // frame when the screen video covers only part of the recording.
        let timeline = try await RecordingMediaTimeline(asset: screenAsset, video: baseRange)
        if timeline.range.start != baseRange.start || timeline.range.end != baseRange.end { return false }
        let cameraRange = try await camTrack.load(.timeRange)
        try base.insertTimeRange(baseRange, of: screenTrack, at: .zero)
        let lag = screenStart - camera.startUptime
        let cameraTrim = CMTime(seconds: max(0, lag), preferredTimescale: 600)
        let cameraDelay = CMTime(seconds: max(0, -lag), preferredTimescale: 600)
        let overlap = CMTimeMinimum(baseRange.duration - cameraDelay, cameraRange.duration - cameraTrim)
        guard overlap > .zero else { throw CameraFailure.noOverlap }
        try overlay.insertTimeRange(CMTimeRange(start: cameraRange.start + cameraTrim, duration: overlap),
                                    of: camTrack, at: cameraDelay)
        let screenSize = try await screenTrack.load(.naturalSize)
        let baseTransform = try await screenTrack.load(.preferredTransform)
        let bounds = CGRect(origin: .zero, size: screenSize).applying(baseTransform).standardized
        let baseLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: base)
        baseLayer.setTransform(baseTransform.concatenating(.init(translationX: -bounds.minX, y: -bounds.minY)), at: .zero)
        let cameraSize = try await camTrack.load(.naturalSize)
        let cameraTransform = try await camTrack.load(.preferredTransform)
        let cameraBounds = CGRect(origin: .zero, size: cameraSize).applying(cameraTransform).standardized
        guard bounds.width > 0, bounds.height > 0, cameraBounds.width > 0, cameraBounds.height > 0 else {
            throw RecordingFailure("The video dimensions could not be read.")
        }
        let scale: CGFloat
        let x: CGFloat
        let y: CGFloat
        if options.position == .fullFrame {
            // Center crop to fill the entire recorded canvas without stretching.
            scale = max(bounds.width / cameraBounds.width, bounds.height / cameraBounds.height)
            x = (bounds.width - cameraBounds.width * scale) / 2
            y = (bounds.height - cameraBounds.height * scale) / 2
        } else {
            let fraction = options.size.widthFraction
            scale = min(bounds.width * fraction / cameraBounds.width, bounds.height * fraction * 7 / 6 / cameraBounds.height)
            let margin = min(bounds.width, bounds.height) * 0.025
            let left = options.position == .topLeft || options.position == .bottomLeft
            let top = options.position == .topLeft || options.position == .topRight
            x = left ? margin : bounds.width - cameraBounds.width * scale - margin
            y = top ? margin : bounds.height - cameraBounds.height * scale - margin
        }
        let transform = cameraTransform
            .concatenating(.init(translationX: -cameraBounds.minX, y: -cameraBounds.minY))
            .concatenating(.init(scaleX: scale, y: scale))
            .concatenating(.init(translationX: x, y: y))
        let cameraLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: overlay)
        cameraLayer.setTransform(transform, at: .zero)
        cameraLayer.setOpacity(0, at: cameraDelay + overlap)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: baseRange.duration)
        // A full-frame camera export must never flash the hidden screen if a
        // camera frame arrives late or the camera disconnects before Stop.
        instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
        instruction.layerInstructions = options.position == .fullFrame ? [cameraLayer] : [cameraLayer, baseLayer]
        let video = AVMutableVideoComposition()
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        video.renderSize = bounds.size
        video.frameDuration = CMTime(value: 1, timescale: CMTimeScale(options.fps))
        video.instructions = [instruction]
        guard let export = options.quality.exportSession(asset: composition, size: bounds.size, fps: Double(options.fps),
                duration: baseRange.duration.seconds, audioTracks: 0) else {
            throw RecordingFailure("The camera inset could not be exported.")
        }
        export.videoComposition = video
        try Task.checkCancellation()
        if timeline.audio.isEmpty {
            try await progress.export(export, to: destination)
        } else {
            try await progress.part(0...0.88, progress.title).export(export, to: destination)
            try await timeline.addAudio(to: destination, progress: progress.part(0.88...1, "Adding audio"))
        }
        return true
    }
}
