import AppKit

@MainActor
enum RecordingConcurrencySelfTest {
    static func run() throws {
        let activities = CaptureActivities()
        guard activities.begin("record"), !activities.canOpenTools,
              !activities.begin("record"), !activities.begin("area") else {
            throw RecordingFailure("Recording setup did not keep exclusive use of the picker.")
        }
        activities.recordingStarted()
        guard activities.canOpenTools, !activities.begin("record") else {
            throw RecordingFailure("A running recording blocked the tools or allowed a second recording.")
        }
        for id in ["area", "window", "screen", "lastArea", "ocrArea", "scroll"] {
            guard activities.begin(id), activities.capture == id, !activities.begin("area") else {
                throw RecordingFailure("A screenshot tool could not independently claim the picker while recording.")
            }
            activities.endCapture()
            guard activities.recording == .recording else {
                throw RecordingFailure("Completing a screenshot stopped the recording.")
            }
        }
        var actions = [String]()
        let bar = CaptureBarController(activities: activities) { actions.append($0) }
        guard let panel = bar.window, let content = panel.contentView, !panel.isVisible else {
            throw RecordingFailure("The recording controls could not be checked offscreen.")
        }
        content.layoutSubtreeIfNeeded()
        func buttons(_ view: NSView) -> [NSButton] {
            if let button = view as? NSButton { return [button] }
            return view.subviews.flatMap(buttons)
        }
        let controls = buttons(content)
        for (label, id) in [("Area", "area"), ("Window", "window"), ("Fullscreen", "screen"), ("Stop", "stop")] {
            guard let button = controls.first(where: { $0.accessibilityLabel() == label }), button.isEnabled else {
                throw RecordingFailure("The recording capture bar is missing its " + label + " button.")
            }
            button.performClick(nil)
            guard actions.last == id else { throw RecordingFailure("The recording capture bar invoked the wrong tool.") }
        }
        func press(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                               windowNumber: panel.windowNumber, context: nil, characters: text,
                                               charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code)
            else { throw RecordingFailure("Could not create a capture bar key event.") }
            panel.sendEvent(event)
        }
        actions.removeAll()
        try press("1", code: 18)
        guard actions.isEmpty else { throw RecordingFailure("A hidden bar accepted a number shortcut.") }
        // Exercise AppKit's panel dispatch without taking keyboard focus or opening a native menu.
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        guard let more = controls.first(where: { $0.accessibilityLabel() == "More capture tools" }),
              let stop = controls.first(where: { $0.accessibilityLabel() == "Stop" }) else {
            throw RecordingFailure("Missing numbered capture bar buttons.")
        }
        let menuProbe = MenuProbe()
        more.target = menuProbe
        more.action = #selector(MenuProbe.choose(_:))
        try press("1", code: 18)
        try press("2", code: 19)
        try press("3", code: 20)
        try press("4", code: 21)
        try press("5", code: 23)
        try press("2", code: 84, flags: .numericPad)
        try press("1", code: 18, repeated: true)
        try press("3", code: 20, flags: .command)
        stop.isEnabled = false
        try press("4", code: 21)
        guard actions == ["screen", "window", "area", "stop", "window"], menuProbe.timesChosen == 1 else {
            throw RecordingFailure("A capture bar shortcut activated the wrong button or ran twice.")
        }
        guard activities.begin("scroll") else { throw RecordingFailure("Starting a concurrent scroll failed.") }
        activities.recordingStopped()
        guard activities.capture == "scroll", activities.recording.control.action == nil,
              activities.menuSavingTitle == "Saving…" else {
            throw RecordingFailure("Stopping the recording interrupted the scrolling capture.")
        }
        activities.updateSavingProgress(47)
        guard activities.menuSavingTitle == "Saving 47%" else { throw RecordingFailure("Menu bar save progress was missing.") }
        activities.updateSavingProgress(nil)
        guard activities.menuSavingTitle == "Saving…" else { throw RecordingFailure("An unmeasurable save phase kept a stale percentage.") }
        activities.endRecording(saved: true)
        guard activities.capture == "scroll", !activities.begin("record"), activities.menuSavingTitle == "Saved 100%" else {
            throw RecordingFailure("Completing the movie released a picker owned by the scrolling capture.")
        }
        activities.endCapture()
        guard activities.begin("record"), activities.menuSavingTitle == nil else { throw RecordingFailure("The next recording remained blocked or kept stale progress.") }
        activities.endRecording()
        guard activities.canOpenTools, activities.begin("area") else {
            throw RecordingFailure("Cancelling recording setup left the picker locked.")
        }
    }

    private final class MenuProbe: NSObject {
        var timesChosen = 0
        @objc func choose(_ sender: NSButton) { timesChosen += 1 }
    }
}
