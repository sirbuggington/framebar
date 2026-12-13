import AppKit

private struct SmokeFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main
enum FramebarTests {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let shortcutOnly = CommandLine.arguments.contains("--foreground-shortcut")
        if shortcutOnly || CommandLine.arguments.contains("--foreground-check") {
            // A Swift async main services tasks but does not dispatch AppKit
            // activation and key-window events. Use the native event loop for
            // the opt-in foreground helper.
            Task { @MainActor in
                do { try await ForegroundAcceptance.run(shortcutOnly: shortcutOnly); exit(0) }
                catch { print(error.localizedDescription); exit(1) }
            }
            NSApp.run()
            exit(1)
        }
        Task { @MainActor in await backgroundChecks(); exit(0) }
        // Keep ordinary offscreen AppKit checks on the actual main thread.
        RunLoop.main.add(Port(), forMode: .default)
        RunLoop.main.run()
    }

    @MainActor
    private static func backgroundChecks() async {
        if let index = CommandLine.arguments.firstIndex(of: "--render-ui-native"), index + 1 < CommandLine.arguments.count {
            do { try await UIProof.renderNative(into: URL(fileURLWithPath: CommandLine.arguments[index + 1])); print("Rendered native window controls") }
            catch { print(error.localizedDescription); exit(1) }
            return
        }
        if let index = CommandLine.arguments.firstIndex(of: "--render-ui"), index + 1 < CommandLine.arguments.count {
            do { try await UIProof.render(into: URL(fileURLWithPath: CommandLine.arguments[index + 1])); print("Rendered native UI") }
            catch { print(error.localizedDescription); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--own-window") {
            do { try await OwnWindowCaptureTest.run(); print("PASS captured only the test process's synthetic window") }
            catch { print("FAIL " + error.localizedDescription); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--own-recording") {
            do { try await OwnWindowCaptureTest.run(record: true); print("PASS recorded and decoded only the test window") }
            catch { print("FAIL " + error.localizedDescription); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--filebin-live") {
            do { try await verifyTemporaryLink(); print("PASS public link creation, download and removal") }
            catch { print("FAIL " + error.localizedDescription); exit(1) }
            return
        }
        let checks: [(String, @MainActor () async throws -> Void)] = [
            ("device-local diagnostics", { try LocalDiagnosticsSelfTest.run() }),
            ("screen access and optional recording permissions", { try await PermissionsSelfTest.run() }),
            ("capture tools during recording", { try RecordingConcurrencySelfTest.run() }),
            ("private camera source recovery", { try CameraSourceRecoverySelfTest.run() }),
            ("Retina crop and keyboard selection", { try CaptureSelfTest.run() }),
            ("capture and recording sound effects", { try await CaptureSoundsSelfTest.run() }),
            ("scroll stitching", { try ScrollStitchTests.run() }),
            ("image editing and flattened redaction", { try EditorSelfTest.run() }),
            ("link sharing and recovery", { try await LinkSharingSelfTest.run() }),
            ("history, Vision text and QR", { try await LibrarySelfTest.run() }),
            ("video composition and export", { try await VideoEditorSelfTest.run() }),
            ("recording exports", { try await RecordingSelfTest.run() }),
            ("capture studio and export copy", { try checkShell() }),
            ("recording controls and preview actions", { try FinalAcceptance.run() }),
            ("background margin balancing", { try AutoBalanceSelfTest.run() }),
            ("alpha backgrounds and overlapping spotlights", { try FrameEffectsSelfTest.run() }),
            ("window backgrounds and padding", { try await WindowBackdropSelfTest.run() })
        ]
        var failures = 0
        for (label, test) in checks {
            do { try await test(); print("PASS " + label) }
            catch { failures += 1; print("FAIL " + label + " — " + error.localizedDescription) }
        }
        if failures > 0 { exit(1) }
    }

    @MainActor
    private static func checkShell() throws {
        let studio = StudioController { _ in }
        studio.refresh(latest: nil, notice: nil)
        guard let window = studio.window, let view = window.contentView, !window.isVisible else {
            throw SmokeFailure(message: "Studio could not initialize offscreen.")
        }
        view.layoutSubtreeIfNeeded()
        guard view.bounds.width >= 460, view.bounds.height > 330,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw SmokeFailure(message: "Studio did not lay out.")
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        if let index = CommandLine.arguments.firstIndex(of: "--studio-render"), index + 1 < CommandLine.arguments.count,
           let image = rep.representation(using: .png, properties: [:]) {
            try image.write(to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
        }
        let bar = CaptureBarController { _ in }
        guard let panel = bar.window, panel.frame.width > 300, panel.frame.height > 40, !panel.isVisible else {
            throw SmokeFailure(message: "All-in-one capture controls did not fit their panel.")
        }
        guard !bar.shouldDismissForLocalClick(in: nil) else {
            throw SmokeFailure(message: "Hidden capture bar reported it should dismiss on click.")
        }
        guard panel.level == .statusBar,
              panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]),
              !panel.collectionBehavior.contains(.stationary) else {
            throw SmokeFailure(message: "Capture bar did not configure full-screen space overlay behavior.")
        }
        panel.collectionBehavior = []
        panel.level = .normal
        bar.refreshSpaceAttachment()
        guard panel.level == .statusBar,
              panel.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]) else {
            throw SmokeFailure(message: "Capture bar did not refresh its space attachment before presenting.")
        }
        let pixelSize = CGSize(width: 64, height: 40)
        let surface = CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 256,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        surface.setFillColor(NSColor.systemTeal.cgColor); surface.fill(CGRect(origin: .zero, size: pixelSize))
        let sample = NSImage(cgImage: surface.makeImage()!, size: pixelSize)
        var exported: NSImage?
        var didSave = false
        let editor = ImageEditorController(image: sample, startsUnsaved: true) { exported = $0; return didSave }
        func controls(in view: NSView) -> [NSButton] {
            (view as? NSButton).map { [$0] } ?? view.subviews.flatMap { controls(in: $0) }
        }
        guard let editView = editor.window?.contentView,
              let button = controls(in: editView).first(where: { $0.action == NSSelectorFromString("exportImage") }) else {
            throw SmokeFailure(message: "The editor has no Export Image button.")
        }
        editView.layoutSubtreeIfNeeded()
        guard editView.bounds.height >= 490,
              editView.subviews.compactMap({ $0 as? EditorCanvas }).first.map({ $0.bounds.height >= 300 }) == true else {
            throw SmokeFailure(message: "The editor opened with a collapsed drawing area.")
        }
        button.performClick(nil)
        guard editor.window?.isDocumentEdited == true else { throw SmokeFailure(message: "An unsuccessful export discarded the save reminder.") }
        didSave = true
        button.performClick(nil)
        guard editor.window?.isDocumentEdited == false else { throw SmokeFailure(message: "A saved flattened export still prompted to save.") }
        guard let saved = exported?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw SmokeFailure(message: "Export Image did not hand the rendered capture to the library.")
        }
        guard saved.width == 64, saved.height == 40 else {
            throw SmokeFailure(message: "Export Image changed a 64 by 40 pixel bitmap to \(saved.width) by \(saved.height).")
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "FramebarRecoveryTest-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let recoveryHome = scratch.appendingPathComponent("Recovery", isDirectory: true)
        let recovery = CaptureRecovery(root: recoveryHome, defaults: defaults)
        let retained = try recovery.preserve(sample)
        let reopened = CaptureRecovery(root: recoveryHome, defaults: defaults)
        guard reopened.files.map(\.path).contains(retained.resolvingSymlinksInPath().standardizedFileURL.path) else {
            throw SmokeFailure(message: "The completed capture was lost after reopening recovery.")
        }
        reopened.resolved(retained)
        guard reopened.files.isEmpty else { throw SmokeFailure(message: "Recovered copy remained after saving.") }
        let source = scratch.appendingPathComponent("sample.png")
        let target = scratch.appendingPathComponent("copy.png")
        let data = Data([23,70,100])
        try data.write(to: source)
        try CaptureCopy.write(source, to: target)
        try Data([0]).write(to: target)
        try CaptureCopy.write(source, to: target)
        guard try Data(contentsOf: target) == data, try Data(contentsOf: source) == data else {
            throw SmokeFailure(message: "Export did not preserve the source or replace the selected file correctly.")
        }
        guard let none = FramebarKeyBinding.modifierChoices.first(where: { $0.mask == 0 }),
              let option = FramebarKeyBinding.modifierChoices.first(where: { $0.name == "Option" }),
              let control = FramebarKeyBinding.modifierChoices.first(where: { $0.name == "Control" }),
              let space = FramebarKeyBinding.keyChoices.first(where: { $0.fallback == "Space" }),
              let f5 = FramebarKeyBinding.keyChoices.first(where: { $0.fallback == "F5" }),
              let f19 = FramebarKeyBinding.keyChoices.first(where: { $0.fallback == "F19" }),
              let keyS = FramebarKeyBinding.keyChoices.first(where: { $0.fallback == "S" }) else {
            throw SmokeFailure(message: "Single-modifier, function-key, or Space shortcut choices are missing.")
        }
        let optionSpace = FramebarKeyBinding(key: space.code, modifiers: option.mask)
        let controlS = FramebarKeyBinding(key: keyS.code, modifiers: control.mask)
        let bareF5 = FramebarKeyBinding(key: f5.code, modifiers: none.mask)
        let bareF19 = FramebarKeyBinding(key: f19.code, modifiers: none.mask)
        let bareS = FramebarKeyBinding(key: keyS.code, modifiers: none.mask)
        guard optionSpace.isValid, optionSpace.label == "⌥Space",
              controlS.isValid, controlS.label.hasPrefix("⌃"),
              bareF5.isValid, bareF5.label == "F5",
              bareF19.isValid, bareF19.label == "F19",
              !bareS.isValid else {
            throw SmokeFailure(message: "Shortcut validation or label formatting failed.")
        }
        let barSize = CGSize(width: 362, height: 58)
        let startSlices = MagneticSnapGenie.slices(barSize: barSize, progress: 0)
        let endSlices = MagneticSnapGenie.slices(barSize: barSize, progress: 1)
        guard startSlices.count == MagneticSnapGenie.sliceCount,
              endSlices.count == MagneticSnapGenie.sliceCount,
              let topStart = startSlices.first, let botStart = startSlices.last,
              let topEnd = endSlices.first, let botEnd = endSlices.last,
              botStart.frame.width < topStart.frame.width,
              abs(topEnd.frame.width - barSize.width) < 0.5,
              abs(botEnd.frame.width - barSize.width) < 0.5,
              topStart.frame.minY > botStart.frame.minY,
              botStart.frame.minY >= 0,
              MagneticSnapGenie.progress(elapsed: 0, opening: true) == 0,
              MagneticSnapGenie.progress(elapsed: MagneticSnapGenie.openDuration, opening: true) == 1,
              MagneticSnapGenie.progress(elapsed: 0, opening: false) == 1,
              MagneticSnapGenie.progress(elapsed: MagneticSnapGenie.closeDuration, opening: false) == 0,
              MagneticSnapGenie.opacity(elapsed: MagneticSnapGenie.openDuration, opening: true) == 1,
              MagneticSnapGenie.opacity(elapsed: MagneticSnapGenie.closeDuration, opening: false) == 0 else {
            throw SmokeFailure(message: "Magnetic Snap genie animation geometry or easing failed.")
        }
    }

    private static func verifyTemporaryLink() async throws {
        // The live check only submits the synthetic media generated here.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOQm9YDAAIWAUHdvTSjAAAAAElFTkSuQmCC") else {
            throw SmokeFailure(message: "Invalid fixture")
        }
        let fixture = dir.appendingPathComponent("synthetic.png")
        try png.write(to: fixture)
        var issues: [String] = []
        do { try await verifyProviderRoundTrip(fixture, bytes: png) }
        catch { issues.append("Image: " + error.localizedDescription) }
        let movie = dir.appendingPathComponent("synthetic.mp4")
        try await VideoEditorSelfTest.writeBands(to: movie, width: 3840, height: 2160, frameCount: 3)
        let source = try await VideoEditorSource.load(movie)
        guard source.displaySize == CGSize(width: 3840, height: 2160) else { throw SmokeFailure(message: "The generated movie was not 4K.") }
        do { try await verifyProviderRoundTrip(movie, bytes: Data(contentsOf: movie)) }
        catch { issues.append("Video: " + error.localizedDescription) }
        if !issues.isEmpty { throw SmokeFailure(message: issues.joined(separator: " · ")) }
    }

    private static func verifyProviderRoundTrip(_ fixture: URL, bytes: Data) async throws {
        let started = ContinuousClock.now
        let snapshot = try SharingSnapshot.prepare(fixture)
        defer { snapshot.discard() }
        let receipt = try FilebinReceipt(localName: "Synthetic", fileExtension: fixture.pathExtension)
        let provider = FilebinService()
        do {
            _ = try await provider.publish(file: snapshot.file, bytes: snapshot.bytes, sha256: snapshot.sha256, receipt: receipt)
            let shared = ContinuousClock.now
            guard try await provider.confirms(receipt, bytes: snapshot.bytes, sha256: snapshot.sha256) else {
                throw SmokeFailure(message: "The existing link could not be verified.")
            }
            print("Live " + fixture.pathExtension + " · " + String(bytes.count) + " bytes · new link " +
                  String(describing: started.duration(to: shared)) + " · verify existing " +
                  String(describing: shared.duration(to: .now)))
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: try receipt.endpoint())
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (payload, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any],
                  let files = object["files"] as? [[String: Any]],
                  files.first?["sha256"] as? String == snapshot.sha256,
                  let bin = object["bin"] as? [String: Any], bin["readonly"] as? Bool == true else {
                throw SmokeFailure(message: "Recipient could not see the verified file.")
            }
            let download = try receipt.endpoint(file: true)
            var file = try await session.data(from: download)
            if file.1.mimeType == "text/html" { file = try await session.data(from: download) }
            guard file.0 == bytes else { throw SmokeFailure(message: "Recipient bytes did not match the fixture.") }
        } catch {
            do { _ = try await provider.remove(receipt) }
            catch { print("Could not confirm removal of the generated test file.") }
            throw error
        }
        guard try await provider.remove(receipt) == .deleted,
              try await provider.remove(receipt) == .absent else {
            throw SmokeFailure(message: "Removal could not be confirmed.")
        }
    }
}
