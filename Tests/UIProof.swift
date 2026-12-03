import AppKit
import SwiftUI

@MainActor
enum UIProof {
    static func render(into destination: URL) async throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let studio = StudioController { _ in }
        studio.refresh(latest: nil, notice: nil)
        let bar = CaptureBarController { _ in }
        guard let studioWindow = studio.window, let barWindow = bar.window,
              let barContent = barWindow.contentView else { throw CocoaError(.fileWriteUnknown) }
        try await write(barContent, named: "capture-bar", to: destination)
        let recordingOptions = RecordingOptions()
        if let content = recordingOptions.makePanel().contentView {
            try await write(content, named: "recording-options", to: destination)
        }
        let permissions = CapturePermissions(system: .init(status: {
            switch $0 {
            case .screen: return .allowed
            case .microphone: return .notRequested
            case .camera: return .denied
            }
        }, screenContent: { throw CocoaError(.userCancelled) }, requestInput: { _ in false }, openSettings: { _ in false }))
        let preferences = PreferencesController(permissions: permissions, onChange: {})
        defer { preferences.close() }
        guard let preferencesWindow = preferences.window, let settingsView = preferencesWindow.contentView else {
            throw proofFailure("Permissions settings could not be rendered offscreen.")
        }
        preferencesWindow.setFrameAutosaveName("")
        preferencesWindow.setContentSize(NSSize(width: 490, height: 430))
        preferences.selectPermissions()
        try await write(settingsView, named: "settings-permissions", to: destination)
        preferences.selectSavedSettings()
        try await write(settingsView, named: "settings-saved", to: destination)
        let movie = destination.appendingPathComponent("Settings sample.mp4")
        try await VideoEditorSelfTest.writeBands(to: movie)
        defer { try? FileManager.default.removeItem(at: movie) }
        let videoEditor = VideoEditorController(url: movie) { _, _ in false }
        defer { videoEditor.close() }
        if let editorWindow = videoEditor.window, let editorView = editorWindow.contentView {
            editorWindow.setContentSize(NSSize(width: 760, height: 490))
            for _ in 0..<80 where timeline(in: editorView)?.duration == 0 {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await write(editorView, named: "video-editor-settings", to: destination)
        }
        for (style, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            studioWindow.appearance = NSAppearance(named: appearance)
            for (label, size) in [("default", NSSize(width: 574, height: 444)), ("small", NSSize(width: 500, height: 395))] {
                studioWindow.setContentSize(size)
                guard let content = studioWindow.contentView else { throw CocoaError(.fileWriteUnknown) }
                try await write(content, named: "studio-" + style + "-" + label, to: destination)
                try checkModesButton(in: content)
            }
        }
        let synthetic = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { rect in
            let gradient = NSGradient(colors: [.systemIndigo, .systemTeal])!
            gradient.draw(in: rect, angle: 20)
            let region = rect.insetBy(dx: 60, dy: 32)
            NSColor.white.setStroke()
            let path = NSBezierPath(roundedRect: region, xRadius: 8, yRadius: 8)
            path.lineWidth = 3; path.stroke()
            return true
        }
        let model = OverlayCardModel(url: destination.appendingPathComponent("Example.png"), action: { _ in }, hover: { _ in })
        model.media = OverlayMedia(image: synthetic, pixels: synthetic.size, detail: "320 × 180", movie: false)
        try CaptureRecovery.write(image: synthetic, to: model.url)
        studio.refresh(latest: model.url, notice: nil)
        if let content = studioWindow.contentView { try await write(content, named: "studio-with-capture", to: destination) }
        let editor = ImageEditorController(image: synthetic) { _ in true }
        if let content = editor.window?.contentView { try await write(content, named: "editor", to: destination) }
        let host = NSHostingView(rootView: OverlayCard(model: model))
        host.sizingOptions = []
        let overlayWindow = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 228, height: 192), styleMask: .borderless, backing: .buffered, defer: false)
        overlayWindow.contentView = host
        overlayWindow.setContentSize(CGSize(width: 228, height: 192))
        try await write(host, named: "preview", to: destination)
        var shared = try FilebinReceipt(localName: "Example", fileExtension: "png")
        shared.expiry = .distantFuture
        shared.state = .shared
        model.linkState = .ready(shared, copied: true)
        overlayWindow.setContentSize(CGSize(width: 224, height: 185))
        try await write(host, named: "preview-public-link", to: destination)
    }

    static func renderNative(into destination: URL) async throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var failures: [String] = []
        func capture(_ window: NSWindow, _ name: String) async {
            do { try await writeNative(window, named: name, to: destination); print("PASS native window: " + name) }
            catch { failures.append(name + ": " + error.localizedDescription) }
        }
        let sample = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { rect in
            NSGradient(colors: [.systemIndigo, .systemTeal])?.draw(in: rect, angle: 20)
            return true
        }
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("FramebarUI-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: fixture) }

        let editor = ImageEditorController(image: sample) { _ in true }
        guard let imageWindow = editor.window else { throw CocoaError(.fileWriteUnknown) }
        defer { editor.close() }
        imageWindow.setContentSize(NSSize(width: 825, height: 510))
        await capture(imageWindow, "editor")

        let options = RecordingOptions()
        let panel = options.makePanel()
        defer { withExtendedLifetime(options) { panel.close() } }
        await capture(panel, "recording-options")
        let advancedOptions = RecordingOptions()
        let expanded = advancedOptions.makePanel()
        defer { withExtendedLifetime(advancedOptions) { expanded.close() } }
        let compactHeight = expanded.frame.height
        guard let advanced = expanded.contentView?.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.title == "Advanced" }),
              let action = advanced.action, advanced.sendAction(action, to: advanced.target),
              expanded.frame.height > compactHeight else { throw proofFailure("Advanced recording options did not expand.") }
        await capture(expanded, "recording-options-advanced")

        let preferences = PreferencesController(onChange: {})
        guard let settingsWindow = preferences.window else { throw CocoaError(.fileWriteUnknown) }
        defer { preferences.close() }
        settingsWindow.setFrameAutosaveName("")
        settingsWindow.setContentSize(NSSize(width: 540, height: 460))
        await capture(settingsWindow, "settings")

        let movie = fixture.appendingPathComponent("Color study.mov")
        try await VideoEditorSelfTest.writeBands(to: movie)
        let video = VideoEditorController(url: movie) { _, _ in false }
        guard let videoWindow = video.window, let root = videoWindow.contentView,
              let timeline = timeline(in: root) else { throw proofFailure("Video editor timeline is missing.") }
        defer { video.close() }
        videoWindow.setContentSize(NSSize(width: 825, height: 510))
        for _ in 0..<80 where timeline.thumbnails.compactMap({ $0 }).isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard timeline.duration > 0, timeline.thumbnails.contains(where: { $0 != nil }) else {
            throw proofFailure("The video editor could not load its synthetic movie.")
        }
        await capture(videoWindow, "video-editor")

        let suite = "FramebarUI-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileWriteUnknown) }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(0, forKey: "historyDays")
        let library = CaptureLibrary(storageDirectory: fixture.appendingPathComponent("Library"), defaults: defaults,
                                     moveToTrash: { _ in throw proofFailure("Unexpected history cleanup.") })
        let image = try library.store(image: sample)
        try await library.store(movieAt: movie)
        guard library.entries.count == 2 else { throw proofFailure("Synthetic history entries are missing.") }
        let history = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                               styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        history.isReleasedWhenClosed = false
        history.title = "Capture History"
        history.contentViewController = NSHostingController(rootView:
            LibraryHistoryView(library: library, onOpen: { _ in }, onShare: { _, _ in }, onPin: { _ in }, onPreview: { _ in }))
        history.setContentSize(NSSize(width: 640, height: 360))
        defer { history.close() }
        await capture(history, "history")

        let studio = StudioController { _ in }
        guard let studioWindow = studio.window else { throw CocoaError(.fileWriteUnknown) }
        defer { studio.close() }
        studioWindow.setFrameAutosaveName("")
        studioWindow.setContentSize(NSSize(width: 560, height: 340))
        studio.refresh(latest: image, notice: nil)
        await capture(studioWindow, "studio-with-capture")
        if !failures.isEmpty { throw proofFailure(failures.joined(separator: "\n")) }
    }

    private static func checkModesButton(in content: NSView) throws {
        func find(_ view: NSView) -> NSPopUpButton? {
            if let menu = view as? NSPopUpButton, menu.identifier?.rawValue == "StudioCaptureModes" { return menu }
            for child in view.subviews {
                if let menu = find(child) { return menu }
            }
            return nil
        }
        guard let button = find(content), button.pullsDown, button.numberOfItems == 7,
              button.bounds.width >= 36, button.bounds.height >= 30,
              (button.cell as? NSPopUpButtonCell)?.arrowPosition == .noArrow,
              button.item(at: 0)?.image != nil, let parent = button.superview else {
            throw proofFailure("Studio's capture menu lost its icon, modes or usable target size.")
        }
        for x in [button.bounds.minX + 4, button.bounds.maxX - 4] {
            let point = button.convert(NSPoint(x: x, y: button.bounds.midY), to: parent)
            guard button.hitTest(point) === button else { throw proofFailure("The capture menu's edge is not clickable.") }
        }
    }

    private static func timeline(in view: NSView) -> VideoEditTimeline? {
        if let timeline = view as? VideoEditTimeline { return timeline }
        for child in view.subviews {
            if let found = timeline(in: child) { return found }
        }
        return nil
    }

    private static func proofFailure(_ message: String) -> NSError {
        NSError(domain: "Framebar.UIProof", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func writeNative(_ window: NSWindow, named name: String, to folder: URL) async throws {
        for attempt in 1...3 {
            let pixels = try await OwnWindowCaptureTest.capture(window)
            guard let context = CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 96,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let data = context.data?.assumingMemoryBound(to: UInt8.self) else { throw CocoaError(.fileWriteUnknown) }
            context.draw(pixels, in: CGRect(x: 0, y: 0, width: 24, height: 24))
            let cells = (0..<576).filter { data[$0 * 4 + 3] > 210 }.map { Int(data[$0 * 4]) + Int(data[$0 * 4 + 1]) + Int(data[$0 * 4 + 2]) }
            if cells.count > 300, let high = cells.max(), let low = cells.min(), high - low > 50,
               let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]) {
                try png.write(to: folder.appendingPathComponent(name + "-native.png"))
                return
            }
            if attempt < 3 { try await Task.sleep(for: .milliseconds(200)) }
        }
        throw proofFailure("macOS returned a blank native window image for " + name)
    }

    private static func write(_ view: NSView, named name: String, to folder: URL) async throws {
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(160))
        view.layoutSubtreeIfNeeded()
        guard let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.fileWriteUnknown) }
        view.cacheDisplay(in: view.bounds, to: image)
        guard let png = image.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: folder.appendingPathComponent(name + ".png"))
    }
}
