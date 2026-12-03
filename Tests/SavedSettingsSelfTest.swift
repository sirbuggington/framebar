import AppKit
import SwiftUI

@MainActor
enum SavedSettingsSelfTest {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    // Hidden grid rows temporarily detach their controls from the view hierarchy.
    @MainActor
    private struct Controls {
        let items: [NSControl]

        init(_ window: NSWindow?) throws {
            guard let root = window?.contentView else { throw Failure("Missing settings window.") }
            root.layoutSubtreeIfNeeded()
            var seen = Set<ObjectIdentifier>()
            var result = [NSControl]()
            func walk(_ view: NSView) {
                guard seen.insert(ObjectIdentifier(view)).inserted else { return }
                if let control = view as? NSControl { result.append(control) }
                if let grid = view as? NSGridView {
                    for row in 0..<grid.numberOfRows {
                        for col in 0..<grid.numberOfColumns {
                            if let cell = grid.cell(atColumnIndex: col, rowIndex: row).contentView { walk(cell) }
                        }
                    }
                }
                view.subviews.forEach(walk)
            }
            walk(root)
            items = result
        }

        func picker(_ label: String) throws -> NSPopUpButton {
            guard let item = items.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == label }) else {
                throw Failure("Missing picker " + label)
            }
            return item
        }

        func button(_ title: String) throws -> NSButton {
            guard let item = items.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw Failure("Missing button " + title)
            }
            return item
        }

        func select(_ label: String, _ title: String) throws {
            let popup = try picker(label)
            popup.selectItem(withTitle: title)
            guard popup.titleOfSelectedItem == title else { throw Failure("Missing option " + title) }
            if let action = popup.action { _ = popup.sendAction(action, to: popup.target) }
        }

        func click(_ button: NSButton) throws {
            guard button.isEnabled, let action = button.action, button.sendAction(action, to: button.target) else {
                throw Failure("Button did not respond: " + button.title)
            }
        }
    }

    static func run(clickMovie: URL, plainMovie: URL) async throws {
        let suite = "Framebar-SavedSettings-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func freshStore() -> UserDefaults { UserDefaults(suiteName: suite)! }

        func recording(_ verify: (Controls) throws -> Void) throws {
            let options = RecordingOptions(defaults: freshStore())
            let panel = options.makePanel()
            defer { panel.close(); withExtendedLifetime(options) {} }
            try verify(Controls(panel))
        }
        try recording { controls in
            try controls.select("Capture target", "Entire display")
            try controls.select("Frame rate", "60 fps")
            try controls.select("Longest edge", "3840 px")
            try controls.button("System audio").state = .on
            try controls.button("Save click positions").state = .on
            let save = try controls.button("Save these settings")
            let cancel = try controls.button("Cancel")
            guard save.frame.minX >= 0, save.frame.maxX <= cancel.frame.minX else {
                throw Failure("Recording save button overlaps another action.")
            }
            try controls.click(save)
            try controls.select("Frame rate", "15 fps") // Session only
        }
        try recording { controls in
            guard try controls.picker("Frame rate").titleOfSelectedItem == "60 fps",
                  try controls.picker("Longest edge").titleOfSelectedItem == "3840 px",
                  try controls.picker("Capture target").titleOfSelectedItem == "Entire display",
                  try controls.button("Save click positions").state == .on,
                  try controls.button("System audio").state == .on else { throw Failure("Saved recording setup did not reopen.") }
            try controls.select("MP4 quality", "Compact · smallest file")
            try controls.select("File format", "Animated GIF")
            try controls.select("Frame rate", "6 fps")
            try controls.click(controls.button("Save these settings"))
        }
        try recording { controls in
            guard try controls.picker("File format").titleOfSelectedItem == "Animated GIF",
                  try controls.picker("Frame rate").titleOfSelectedItem == "6 fps",
                  try controls.button("System audio").state == .off,
                  try !controls.button("Save click positions").isEnabled else { throw Failure("GIF recording default did not replace MP4.") }
            try controls.select("File format", "MP4 video")
            guard try controls.picker("MP4 quality").titleOfSelectedItem == "Compact · smallest file" else {
                throw Failure("Saving a GIF setup discarded the selected MP4 quality.")
            }
        }

        var exports = 0
        func editor(_ url: URL, _ verify: (Controls, VideoEditorController) throws -> Void) async throws {
            let editor = VideoEditorController(url: url, defaults: freshStore()) { _, _ in exports += 1; return false }
            defer { editor.close() }
            let controls = try Controls(editor.window)
            let save = try controls.button("Save these settings")
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !save.isEnabled, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            guard save.isEnabled else { throw Failure("Editor setup never loaded.") }
            guard editor.window?.isDocumentEdited == false else { throw Failure("Opening with defaults marked a movie edited.") }
            try verify(controls, editor)
        }
        try await editor(clickMovie) { controls, _ in
            try controls.select("Aspect ratio", "Square · 1:1")
            try controls.select("Background", "Coast gradient")
            try controls.select("Focus zoom", "Follow clicks")
            try controls.select("MP4 quality", "Compact · smallest file")
            try controls.select("Export format", "Animated GIF · 12 fps")
            try controls.click(controls.button("Save these settings"))
            try controls.select("Background", "Paper") // Session only
        }
        try await editor(plainMovie) { controls, _ in
            guard try controls.picker("Focus zoom").titleOfSelectedItem == "Off",
                  try controls.picker("Background").titleOfSelectedItem == "Coast gradient",
                  try controls.picker("Aspect ratio").titleOfSelectedItem == "Square · 1:1",
                  try controls.picker("Export format").titleOfSelectedItem == "Animated GIF · 12 fps",
                  try controls.button("GIF has no audio").state == .on else { throw Failure("Incompatible clip did not restore available settings.") }
            try controls.select("Export format", "MP4 video")
            guard try controls.picker("MP4 quality").titleOfSelectedItem == "Compact · smallest file",
                  try controls.button("Mute audio").state == .off else { throw Failure("Forced GIF audio state or quality leaked into MP4.") }
            try controls.click(controls.button("Save these settings"))
        }
        try await reset("Recording", in: defaults)
        try await editor(clickMovie) { controls, _ in
            guard try controls.picker("Focus zoom").titleOfSelectedItem == "Follow clicks",
                  try controls.picker("Export format").titleOfSelectedItem == "MP4 video" else {
                throw Failure("Recording reset or a clip without clicks erased an editor choice.")
            }
        }
        try recording { controls in
            guard try controls.picker("Frame rate").titleOfSelectedItem == "30 fps",
                  try controls.picker("Capture target").titleOfSelectedItem == "Selected area" else { throw Failure("Recording reset failed.") }
        }
        try await reset("Video Editor", in: defaults)
        try await editor(clickMovie) { controls, _ in
            guard try controls.picker("Aspect ratio").titleOfSelectedItem == "Original", exports == 0 else {
                throw Failure("Reset failed or saving settings exported a movie.")
            }
        }
    }

    private static func reset(_ screen: String, in defaults: UserDefaults) async throws {
        let host = NSHostingView(rootView: SavedSettingsPage().defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 490, height: 430),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        // SwiftUI creates its keyboard focus targets once the window is ordered.
        // Keep the window invisible and send events only to this test process.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        var seen = Set<ObjectIdentifier>()
        var next = host.nextKeyView
        var targets = [CGRect]()
        while let view = next, seen.insert(ObjectIdentifier(view)).inserted {
            let rect = view.convert(view.bounds, to: nil)
            if rect.minX > host.bounds.midX && rect.width > 0 && rect.height > 0 { targets.append(rect) }
            next = view.nextKeyView
        }
        let rows = targets.sorted { $0.midY > $1.midY }
        guard let rect = (screen == "Recording" ? rows.first : rows.last) else {
            throw Failure("Missing Reset button for " + screen)
        }
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(with: type, location: .init(x: rect.midX, y: rect.midY),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw Failure("Missing test click.") }
            return event
        }
        let up = try event(.leftMouseUp)
        NSApp.postEvent(up, atStart: false)
        window.sendEvent(try event(.leftMouseDown))
        window.sendEvent(up)
        try await Task.sleep(for: .milliseconds(50))
    }
}
