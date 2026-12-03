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
        guard let content = bar.window?.contentView, bar.window?.isVisible == false else {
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
}
