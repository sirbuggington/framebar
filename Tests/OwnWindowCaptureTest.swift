import AppKit
import AVFoundation
import ScreenCaptureKit

private final class OwnCapturePattern: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let colors = [NSColor.red, .green, .blue, .yellow]
        for i in colors.indices {
            colors[i].setFill()
            CGRect(x: CGFloat(i % 2) * bounds.midX, y: CGFloat(i / 2) * bounds.midY,
                   width: bounds.midX, height: bounds.midY).fill()
        }
    }
}

private final class FixtureMovieDelegate: NSObject, SCRecordingOutputDelegate {
    @MainActor var result: Result<Void, Error>?
    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in result = .success(()) }
    }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in result = .failure(error) }
    }
}

@MainActor
enum OwnWindowCaptureTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run(record: Bool = false) async throws {
        let size = CGSize(width: 192, height: 160)
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = true
        panel.contentView = OwnCapturePattern(frame: CGRect(origin: .zero, size: size))
        defer { panel.close() }
        let image = try await capture(panel, record: record, quickWindow: !record)
        try checkColorChart(image, size: size)
    }

    private static func checkColorChart(_ image: CGImage, size: CGSize) throws {
        guard image.width >= Int(size.width), image.height >= Int(size.height),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                  space: colorSpace, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                                                                CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else {
            throw Failure(message: "The synthetic window returned a missing or undersized image.")
        }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 2, height: 2))
        let expected = [[true, false, false], [false, true, false], [false, false, true], [true, true, false]]
        for i in expected.indices {
            for channel in 0..<3 {
                let value = data[i * 4 + channel]
                guard expected[i][channel] ? value >= 175 : value <= 80 else {
                    throw Failure(message: "Captured synthetic window did not contain the expected color in quadrant \(i + 1).")
                }
            }
            guard data[i * 4 + 3] >= 245 else { throw Failure(message: "Synthetic window capture was transparent.") }
        }
    }

    // Only the task process's window is selected. Foreign window geometry is
    // used solely to keep the temporary window behind the user's active app.
    static func capture(_ panel: NSWindow, record: Bool = false, quickWindow: Bool = false) async throws -> CGImage {
        if let fixture = panel as? NSPanel {
            fixture.hidesOnDeactivate = false
            fixture.isFloatingPanel = false
        }
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.frame.size
        guard let screen = NSScreen.screens.first else { throw Failure(message: "SKIP: No rendering display.") }
        // A below-wallpaper panel may be excluded from rendering. Find an
        // opaque normal window to cover a background-only test panel instead.
        // Inspect geometry only. The capture filter is always our panel's ID.
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            throw Failure(message: "SKIP: No window geometry available.")
        }
        let covered = windows.compactMap { entry -> (CGWindowID, CGRect)? in
            guard (entry[kCGWindowLayer as String] as? Int) == 0,
                  (entry[kCGWindowAlpha as String] as? Double ?? 0) >= 1,
                  let id = entry[kCGWindowNumber as String] as? UInt32,
                  let bounds = entry[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = bounds["X"], let y = bounds["Y"], let w = bounds["Width"], let h = bounds["Height"],
                  w > size.width + 100, h > size.height + 100 else { return nil }
            return (id, CGRect(x: x, y: y, width: w, height: h))
        }.first
        guard let (coverID, cover) = covered else { throw Failure(message: "SKIP: No window can cover the test fixture.") }
        let frame = CGRect(x: cover.midX-size.width/2, y: screen.frame.maxY-cover.midY-size.height/2,
                           width: size.width, height: size.height)
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.level = .normal
        panel.collectionBehavior = [.stationary, .ignoresCycle]
        panel.setFrame(frame, display: false)
        panel.order(.below, relativeTo: Int(coverID))
        defer { panel.orderOut(nil) }
        panel.display()
        try await Task.sleep(for: .milliseconds(150))

        guard let id = CGWindowID(exactly: panel.windowNumber) else { throw Failure(message: "SKIP: Synthetic window has no window ID.") }
        let pid = ProcessInfo.processInfo.processIdentifier
        var ownWindow: SCWindow?
        for attempt in 0..<8 {
            let own = try await SCShareableContent.currentProcess
            ownWindow = own.windows.first { $0.windowID == id && $0.owningApplication?.processID == pid }
            if let ownWindow, ownWindow.isOnScreen, cover.contains(ownWindow.frame) { break }
            if attempt < 7 { try await Task.sleep(for: .milliseconds(125)) }
        }
        guard let ownWindow else { throw Failure(message: "SKIP: macOS did not offer the synthetic window to its owning process.") }
        guard cover.contains(ownWindow.frame), ownWindow.isOnScreen else {
            throw Failure(message: "SKIP: The generated " + panel.title + " window was not visible inside its cover.")
        }
        if record { return try await movieFrame(from: ownWindow) }
        let result: NSImage
        do {
            if quickWindow {
                guard let target = FrontWindowTarget.snapshot(for: .current), target.windowID == id else {
                    throw Failure(message: "Quick Window did not identify the generated chart.")
                }
                // Reuse a real source list to exercise a window that disappears after enumeration.
                let sources = try await SCShareableContent.currentProcess
                let permissions = CapturePermissions(system: .init(status: { _ in .allowed },
                    screenContent: { sources },
                    requestInput: { _ in false }, openSettings: { _ in false }))
                result = try await CaptureEngine.capture(.window(target), cursor: false, shadow: false, permissions: permissions)
                panel.animationBehavior = .none
                panel.orderOut(nil)
                do {
                    _ = try await CaptureEngine.capture(.window(target), cursor: false, shadow: false, permissions: permissions)
                    throw Failure(message: "Quick Window captured after its target disappeared.")
                } catch CaptureFailure.missingFrontWindow {}
            } else {
                result = try await CaptureEngine.captureWindow(ownWindow, cursor: false, shadow: false)
            }
        }
        catch {
            let native = error as NSError
            throw Failure(message: "\(native.domain) \(native.code): \(native.localizedDescription)")
        }
        guard let image = result.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw Failure(message: "The fixture did not return an image.")
        }
        return image
    }

    private static func movieFrame(from window: SCWindow) async throws -> CGImage {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        config.width = Int(window.frame.width)
        config.height = Int(window.frame.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        config.captureMicrophone = false
        config.ignoreShadowsSingleWindow = true
        let writer = SCRecordingOutputConfiguration()
        writer.outputURL = file
        writer.outputFileType = .mp4
        writer.videoCodecType = RecordingQuality.automatic.captureCodec(for: CGSize(width: config.width, height: config.height),
                                                                        available: writer.availableVideoCodecTypes)
        let callbacks = FixtureMovieDelegate()
        let output = SCRecordingOutput(configuration: writer, delegate: callbacks)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addRecordingOutput(output)
        try await stream.startCapture()
        do {
            try await Task.sleep(for: .seconds(1.2))
            let screenshot = try await CaptureEngine.captureWindow(window, cursor: false, shadow: false)
            guard let still = screenshot.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw Failure(message: "No screenshot was returned during the recording.")
            }
            try checkColorChart(still, size: window.frame.size)
        } catch {
            try? await stream.stopCapture()
            throw error
        }
        try await stream.stopCapture()
        for _ in 0..<100 where callbacks.result == nil { try await Task.sleep(for: .milliseconds(100)) }
        guard let result = callbacks.result else { throw Failure(message: "macOS did not finish the fixture movie.") }
        try result.get()
        let asset = AVURLAsset(url: file)
        let duration = try await asset.load(.duration)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard duration.seconds > 0, audioTracks.isEmpty else { throw Failure(message: "Expected a silent window recording.") }
        let expected = writer.videoCodecType == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              let description = try await track.load(.formatDescriptions).first,
              CMFormatDescriptionGetMediaSubType(description) == expected else {
            throw Failure(message: "The saved video did not use the selected recording codec.")
        }
        return try await AVAssetImageGenerator(asset: asset).image(at: .zero).image
    }
}
