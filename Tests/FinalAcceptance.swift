import AppKit

@MainActor
enum FinalAcceptance {
    private struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    static func run() throws {
        try recordingPrivacyControls()
        try previewMenuActions()
        try cornerLinkFeedback()
        try OverlaySelfTest.run()
        try privateClipboard()
    }

    private static func recordingPrivacyControls() throws {
        let options = RecordingOptions()
        let panel = options.makePanel()
        defer { withExtendedLifetime(options) {} }
        guard let root = panel.contentView, !panel.isVisible else {
            throw Failure(reason: "Recording options could not be inspected offscreen.")
        }

        // Grid rows can detach their controls when hidden. Include their
        // content views so disabled settings are checked in every state.
        var controls: [NSControl] = []
        var grids: [NSGridView] = []
        var seen = Set<ObjectIdentifier>()
        func collect(_ view: NSView) {
            guard seen.insert(ObjectIdentifier(view)).inserted else { return }
            if let control = view as? NSControl { controls.append(control) }
            if let grid = view as? NSGridView {
                grids.append(grid)
                for row in 0..<grid.numberOfRows {
                    for column in 0..<grid.numberOfColumns {
                        if let content = grid.cell(atColumnIndex: column, rowIndex: row).contentView { collect(content) }
                    }
                }
            }
            view.subviews.forEach(collect)
        }
        collect(root)
        func hidden(_ control: NSControl) -> Bool {
            if control.isHiddenOrHasHiddenAncestor { return true }
            for grid in grids {
                for row in 0..<grid.numberOfRows where grid.row(at: row).isHidden {
                    for column in 0..<grid.numberOfColumns {
                        if let content = grid.cell(atColumnIndex: column, rowIndex: row).contentView,
                           content === control || control.isDescendant(of: content) { return true }
                    }
                }
            }
            return false
        }
        func button(_ title: String) throws -> NSButton {
            guard let match = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw Failure(reason: "Missing recording control: " + title)
            }
            return match
        }
        func picker(_ label: String, default title: String) throws -> NSPopUpButton {
            let matches = controls.compactMap { $0 as? NSPopUpButton }.filter { $0.accessibilityLabel() == label }
            guard matches.count == 1, let match = matches.first, match.titleOfSelectedItem == title else {
                throw Failure(reason: "Expected a recording picker labeled “" + label + "” with default “" + title + "”.")
            }
            return match
        }
        func apply(_ control: NSControl) throws {
            guard let action = control.action, control.sendAction(action, to: control.target) else {
                throw Failure(reason: "Changing a recording option did not reach its action.")
            }
        }

        let microphone = try button("Microphone")
        let systemAudio = try button("System audio")
        let camera = try button("Camera")
        let positions = try button("Save click positions")
        let icons = try button("Hide desktop icons")
        let pointer = try button("Show pointer")
        let source = try picker("Capture target", default: "Selected area")
        let format = try picker("File format", default: "MP4 video")
        let frameRate = try picker("Frame rate", default: "30 fps")
        let edge = try picker("Longest edge", default: "1920 px")
        let quality = try picker("MP4 quality", default: "Automatic · high quality")
        let clicks = try picker("Click highlight", default: "Off")
        let color = try picker("Highlight color", default: "Blue")
        let highlightSize = try picker("Highlight size", default: "Medium")
        let highlightShape = try picker("Highlight shape", default: "Outline")
        let animate = try button("Animate highlight")
        let styling: [NSControl] = [color, highlightSize, highlightShape, animate]
        let cameraPosition = try picker("Camera position", default: "Bottom right")
        let cameraSize = try picker("Camera size", default: "Medium")
        let cameraShape = try picker("Camera shape", default: "Rectangle")
        let advanced = try button("Advanced")
        let cancel = try button("Cancel")
        let proceed = try button("Continue")
        guard advanced.accessibilityLabel() == "Advanced recording options",
              panel.initialFirstResponder === source, cancel.keyEquivalent == "\u{1b}",
              proceed.keyEquivalent == "\r", panel.defaultButtonCell === proceed.cell else {
            throw Failure(reason: "Recording options lost keyboard navigation or an accessibility label.")
        }
        guard !hidden(positions), positions.isEnabled, positions.state == .off else {
            throw Failure(reason: "The main MP4 recording options did not offer opt-in click saving.")
        }
        try apply(advanced)
        guard [microphone, systemAudio, camera, positions].allSatisfy({ $0.isEnabled && $0.state == .off }),
              clicks.isEnabled, pointer.state == .on else {
            throw Failure(reason: "An audio, camera or click-position option was enabled on a fresh recording.")
        }
        guard !cameraPosition.isEnabled, !cameraSize.isEnabled, !cameraShape.isEnabled else {
            throw Failure(reason: "Camera appearance was available before enabling the camera.")
        }
        guard clicks.itemTitles == ["Off", "System highlight", "Custom highlight"],
              styling.allSatisfy({ !$0.isEnabled && hidden($0) }), animate.state == .on,
              quality.isEnabled, quality.itemTitles == ["Automatic · high quality", "Balanced · smaller file",
                                                       "Compact · smallest file", "Compatible · H.264"],
              cameraShape.itemTitles == ["Rectangle", "Rounded rectangle", "Circle"] else {
            throw Failure(reason: "The click, quality or camera shape choices were incomplete.")
        }
        clicks.selectItem(withTitle: "System highlight")
        try apply(clicks)
        guard styling.allSatisfy({ !$0.isEnabled && hidden($0) }) else {
            throw Failure(reason: "System highlight offered settings that only affect a custom highlight.")
        }
        clicks.selectItem(withTitle: "Custom highlight")
        try apply(clicks)
        guard styling.allSatisfy({ $0.isEnabled && !hidden($0) }),
              Set(color.itemTitles) == Set(["Blue", "Amber", "Red", "Green", "Purple", "White", "Black"]),
              highlightSize.itemTitles == ["Small", "Medium", "Large"],
              highlightShape.itemTitles == ["Outline", "Filled"] else {
            throw Failure(reason: "Custom highlight did not expose its color, size, shape and motion options.")
        }
        source.selectItem(withTitle: "One window")
        try apply(source)
        guard !icons.isEnabled else { throw Failure(reason: "One-window recording offered a desktop-only setting.") }
        source.selectItem(withTitle: "Entire display")
        try apply(source)
        guard icons.isEnabled else { throw Failure(reason: "Display recording could not hide desktop icons.") }

        microphone.state = .on
        systemAudio.state = .on
        positions.state = .on
        format.selectItem(withTitle: "Animated GIF")
        try apply(format)
        let unavailableInGIF = [microphone, systemAudio, positions]
        guard unavailableInGIF.allSatisfy({ !$0.isEnabled && $0.state == .off }),
              !quality.isEnabled, hidden(quality), clicks.isEnabled, frameRate.titleOfSelectedItem == "10 fps",
              edge.titleOfSelectedItem == "720 px" else {
            throw Failure(reason: "Switching to GIF retained audio or click tracking.")
        }
        format.selectItem(withTitle: "MP4 video")
        try apply(format)
        guard unavailableInGIF.allSatisfy({ $0.isEnabled && $0.state == .off }),
              quality.isEnabled, !hidden(quality), clicks.isEnabled, frameRate.titleOfSelectedItem == "30 fps",
              edge.titleOfSelectedItem == "1920 px" else {
            throw Failure(reason: "Returning to MP4 silently re-enabled a previously cleared preference.")
        }

        positions.state = .on
        camera.state = .on
        try apply(camera)
        guard cameraPosition.isEnabled, cameraSize.isEnabled, cameraShape.isEnabled else {
            throw Failure(reason: "An enabled camera inset could not be positioned, sized or shaped.")
        }
        cameraPosition.selectItem(withTitle: "Full frame")
        try apply(cameraPosition)
        guard !positions.isEnabled, positions.state == .off, !clicks.isEnabled,
              styling.allSatisfy({ !$0.isEnabled && hidden($0) }),
              !cameraSize.isEnabled, !cameraShape.isEnabled else {
            throw Failure(reason: "A full-frame camera recording would retain screen click tracking.")
        }
        camera.state = .off
        try apply(camera)
        guard positions.isEnabled, positions.state == .off, clicks.isEnabled,
              !cameraPosition.isEnabled, !cameraSize.isEnabled, !cameraShape.isEnabled else {
            throw Failure(reason: "Switching back to screen recording silently restored click tracking.")
        }
    }

    private static func previewMenuActions() throws {
        for suffix in ["png", "mp4", "gif"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("synthetic-preview." + suffix)
            var invoked: [String] = []
            let model = OverlayCardModel(url: url, action: { invoked.append($0) }, hover: { _ in })
            let menu = model.contextMenu()
            let items = menu.items.filter { !$0.isSeparatorItem }
            for expected in ["open", "copy", "save", "share", "dismiss"] {
                guard let item = items.first(where: { ($0.representedObject as? String) == expected }),
                      let action = item.action, NSApp.sendAction(action, to: item.target, from: item),
                      invoked.last == expected else {
                    throw Failure(reason: "The " + suffix + " preview failed to deliver the " + expected + " action.")
                }
            }
            let openTitle = items.first(where: { ($0.representedObject as? String) == "open" })?.title ?? ""
            if suffix == "gif", openTitle != "Preview GIF" || items.contains(where: { ["pin", "ocr"].contains($0.representedObject as? String ?? "") }) {
                throw Failure(reason: "GIF preview advertised editing or a still-frame action.")
            }
            if suffix == "mp4", items.contains(where: { ($0.representedObject as? String) == "ocr" }) {
                throw Failure(reason: "The movie preview offered a still-image OCR action.")
            }
            if suffix == "png", !items.contains(where: { ($0.representedObject as? String) == "ocr" }) {
                throw Failure(reason: "The screenshot preview did not offer Copy Text.")
            }
        }
    }

    private static func cornerLinkFeedback() throws {
        let suite = "FramebarCorner-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let overlay = OverlayController(defaults: defaults) { _, _ in }
        // Keep the real panels offscreen throughout the check.
        overlay.hide()
        let folder = FileManager.default.temporaryDirectory
        let a = folder.appendingPathComponent("corner-a.png"), b = folder.appendingPathComponent("corner-b.png")
        guard let first = overlay.showShareCard(for: a) else { throw Failure(reason: "Missing corner preview.") }
        overlay.updateLink(.uploading(40), for: first)
        overlay.present(b)
        guard overlay.showShareCard(for: a) === first, overlay.showShareCard(for: b) === first,
              first.linkState == .uploading(40) else { throw Failure(reason: "A busy share lost its preview.") }
        var receipt = try FilebinReceipt(localName: "example", fileExtension: "png")
        receipt.state = .shared
        receipt.expiry = .distantFuture
        overlay.updateLink(.ready(receipt, copied: true), for: first)
        guard case .ready(receipt, true) = first.linkState else { throw Failure(reason: "Link missed its own preview.") }
        first.action("dismiss")
        guard let second = overlay.showShareCard(for: b), second !== first, second.linkState == .idle else {
            throw Failure(reason: "The next capture inherited the previous public link.")
        }
        overlay.updateLink(.failed("Late event"), for: first)
        guard second.linkState == .idle else { throw Failure(reason: "A late upload event changed another capture.") }
        second.action("dismiss")
    }

    private static func privateClipboard() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("FramebarClipboard-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: folder) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = folder.appendingPathComponent("pixels.png")
        guard let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGOQm9YDAAIWAUHdvTSjAAAAAElFTkSuQmCC") else {
            throw Failure(reason: "The private clipboard fixture could not be read.")
        }
        try png.write(to: image)
        guard CaptureCopy.copyToPasteboard(image, to: board),
              board.data(forType: .png) == png, board.string(forType: .fileURL) == nil else {
            throw Failure(reason: "Copy Screenshot did not place the exact image on the private clipboard.")
        }

        let suite = "Framebar-AutoCopy-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        PreferencesController.registerDefaults(in: defaults)
        var played = [Data]()
        let sounds = CaptureSounds(defaults: defaults) { clip, _ in played.append(clip); return true }
        board.clearContents()
        sounds.play(.screenshot)
        guard CaptureCopy.copyAutomatically(image, to: board, defaults: defaults, sounds: sounds),
              board.data(forType: .png) == png, board.string(forType: .fileURL) == nil,
              played == [CaptureSoundAssets.rangefinder, CaptureSoundAssets.copy] else {
            throw Failure(reason: "A default screenshot should copy its pixels and play the shutter and copy click.")
        }
        defaults.set(false, forKey: CaptureSounds.enabledKey)
        board.clearContents()
        guard CaptureCopy.copyAutomatically(image, to: board, defaults: defaults, sounds: sounds),
              board.data(forType: .png) == png, played.count == 2 else {
            throw Failure(reason: "Muting sounds should still allow automatic copying.")
        }
        defaults.set(true, forKey: CaptureSounds.enabledKey)
        defaults.set(false, forKey: "autoCopy")
        let before = board.changeCount
        guard !CaptureCopy.copyAutomatically(image, to: board, defaults: defaults, sounds: sounds),
              board.changeCount == before, played.count == 2 else {
            throw Failure(reason: "Disabling automatic copying should leave the clipboard alone and skip the click.")
        }
        defaults.set(true, forKey: "autoCopy")

        for ext in ["mp4", "gif"] {
            let recording = folder.appendingPathComponent("clip." + ext)
            try Data("synthetic recording".utf8).write(to: recording)
            let previous = board.changeCount
            guard !CaptureCopy.copyAutomatically(recording, to: board, defaults: defaults, sounds: sounds),
                  board.changeCount == previous, played.count == 2 else {
                throw Failure(reason: "Recordings should never be copied automatically.")
            }
            let positions = recording.deletingPathExtension().appendingPathExtension("framecursor.json")
            try Data(#"{"version":1,"clicks":[]}"#.utf8).write(to: positions)
            guard CaptureCopy.copyToPasteboard(recording, to: board),
                  let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  urls.map({ $0.resolvingSymlinksInPath() }) == [recording.resolvingSymlinksInPath()],
                  board.pasteboardItems?.count == 1, board.data(forType: .png) == nil else {
                throw Failure(reason: "Copy Recording did not supply just the selected " + ext + " file.")
            }
        }

        board.clearContents()
        guard board.setString("previous clipboard contents", forType: .string) else {
            throw Failure(reason: "The private test clipboard could not be initialized.")
        }
        let change = board.changeCount
        guard !CaptureCopy.copyAutomatically(folder.appendingPathComponent("removed.png"), to: board,
                                             defaults: defaults, sounds: sounds), played.count == 2,
              board.changeCount == change, board.string(forType: .string) == "previous clipboard contents" else {
            throw Failure(reason: "Copying a missing capture erased the previous clipboard contents.")
        }
    }
}
