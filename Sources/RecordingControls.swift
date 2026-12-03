import AppKit
import ScreenCaptureKit

enum RecordingCameraPosition: Int, CaseIterable, Codable {
    case bottomRight, bottomLeft, topRight, topLeft, fullFrame
    var title: String {
        switch self {
        case .bottomRight: return "Bottom right"
        case .bottomLeft: return "Bottom left"
        case .topRight: return "Top right"
        case .topLeft: return "Top left"
        case .fullFrame: return "Full frame"
        }
    }
}

enum RecordingCameraSize: Int, CaseIterable, Codable {
    case small, medium, large
    var widthFraction: CGFloat {
        switch self {
        case .small: return 0.18
        case .medium: return 0.24
        case .large: return 0.32
        }
    }
}

enum RecordingCameraShape: Int, Codable { case rectangle, rounded, circle }
enum RecordingClickStyle: Int, Codable {
    case off, system, custom
    var rendered: Bool { self == .custom }
}
enum RecordingHighlightColor: String, CaseIterable, Codable {
    case blue = "Blue", amber = "Amber", red = "Red", green = "Green", purple = "Purple", white = "White", black = "Black"
    var color: CGColor {
        let rgb: (CGFloat, CGFloat, CGFloat)
        switch self {
        case .blue: rgb = (0.12, 0.47, 1)
        case .amber: rgb = (1, 0.62, 0.05)
        case .red: rgb = (0.95, 0.12, 0.14)
        case .green: rgb = (0.1, 0.75, 0.28)
        case .purple: rgb = (0.68, 0.22, 0.92)
        case .white: rgb = (1, 1, 1)
        case .black: rgb = (0, 0, 0)
        }
        return CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
    }
}
enum RecordingHighlightSize: Int, Codable { case small, medium, large }
enum RecordingHighlightShape: Int, Codable { case outline, filled }
struct RecordingHighlight: Codable {
    var color: RecordingHighlightColor = .blue
    var size: RecordingHighlightSize = .medium
    var shape: RecordingHighlightShape = .outline
    var animated = true
}

struct RecordingChoices: SavedScreenSettings {
    static let defaultsKey = "savedRecordingSettings.v1"

    enum Target: Int, Codable { case area, window, display }
    var target: Target
    var gif: Bool
    var fps: Int
    var longestEdge: Int
    var cursor: Bool
    var clickStyle: RecordingClickStyle
    var highlight: RecordingHighlight
    var quality: RecordingQuality
    var systemAudio: Bool
    var microphone: Bool
    var camera: Bool
    var cameraPosition: RecordingCameraPosition
    var cameraSize: RecordingCameraSize
    var cameraShape: RecordingCameraShape
    var smartZoom: Bool
    var hideDesktopIcons: Bool
}

struct RecordingFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

@MainActor
final class RecordingOptions: NSObject, NSWindowDelegate {
    private let defaults: UserDefaults
    private let saveDefaults = SaveSettingsButton()
    private let source = NSPopUpButton()
    private let format = NSPopUpButton()
    private let rate = NSPopUpButton()
    private let size = NSPopUpButton()
    private let cursor = NSButton(checkboxWithTitle: "Show pointer", target: nil, action: nil)
    private let clicks = NSPopUpButton()
    private let highlightColor = NSPopUpButton()
    private let highlightSize = NSPopUpButton()
    private let highlightShape = NSPopUpButton()
    private let animate = NSButton(checkboxWithTitle: "Animate highlight", target: nil, action: nil)
    private let quality = NSPopUpButton()
    private let system = NSButton(checkboxWithTitle: "System audio", target: nil, action: nil)
    private let mic = NSButton(checkboxWithTitle: "Microphone", target: nil, action: nil)
    private let camera = NSButton(checkboxWithTitle: "Camera", target: nil, action: nil)
    private let cameraPosition = NSPopUpButton()
    private let cameraSize = NSPopUpButton()
    private let cameraShape = NSPopUpButton()
    private let smartZoom = NSButton(checkboxWithTitle: "Save click positions", target: nil, action: nil)
    private let hideIcons = NSButton(checkboxWithTitle: "Hide desktop icons", target: nil, action: nil)
    private let advanced = NSButton(title: "Advanced", target: nil, action: nil)
    private let continueButton = NSButton(title: "Continue", target: nil, action: nil)
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private var panel: NSPanel?
    private var mainGrid: NSGridView?
    private var advancedGrid: NSGridView?
    private var expanded = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
    }

    func choose() -> RecordingChoices? {
        let panel = makePanel()
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        let result = NSApp.runModal(for: panel)
        panel.orderOut(nil)
        guard result == .OK else { return nil }
        var recording = selections()
        if recording.gif { recording.quality = .compatible }
        if !clicks.isEnabled { recording.clickStyle = .off }
        if !hideIcons.isEnabled { recording.hideDesktopIcons = false }
        return recording
    }

    func makePanel() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 406, height: 218),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Record your screen"
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.autorecalculatesKeyViewLoop = true
        self.panel = panel
        source.addItems(withTitles: ["Selected area", "One window", "Entire display"])
        source.target = self
        source.action = #selector(sourceChanged)
        format.addItems(withTitles: ["MP4 video", "Animated GIF"])
        format.target = self
        format.action = #selector(formatChanged)
        cursor.state = .on
        smartZoom.toolTip = "Save clicks inside the recorded picture so the editor can zoom to them."
        cameraPosition.addItems(withTitles: RecordingCameraPosition.allCases.map(\.title))
        cameraSize.addItems(withTitles: ["Small", "Medium", "Large"])
        cameraSize.selectItem(at: RecordingCameraSize.medium.rawValue)
        cameraShape.addItems(withTitles: ["Rectangle", "Rounded rectangle", "Circle"])
        clicks.addItems(withTitles: ["Off", "System highlight", "Custom highlight"])
        clicks.target = self
        clicks.action = #selector(clicksChanged)
        highlightColor.addItems(withTitles: RecordingHighlightColor.allCases.map(\.rawValue))
        highlightSize.addItems(withTitles: ["Small", "Medium", "Large"])
        highlightSize.selectItem(at: RecordingHighlightSize.medium.rawValue)
        highlightShape.addItems(withTitles: ["Outline", "Filled"])
        animate.state = .on
        RecordingQuality.configure(quality)
        for control in [camera as NSControl, cameraPosition as NSControl] {
            control.target = self
            control.action = #selector(cameraChanged)
        }
        for (control, title) in [(source, "Capture target"), (format, "File format"), (rate, "Frame rate"),
                                 (size, "Longest edge"), (cameraPosition, "Camera position"), (cameraSize, "Camera size"),
                                 (cameraShape, "Camera shape"), (clicks, "Click highlight"), (quality, "MP4 quality"),
                                 (highlightColor, "Highlight color"), (highlightSize, "Highlight size"), (highlightShape, "Highlight shape")] {
            control.setAccessibilityLabel(title)
        }
        let includes = NSStackView(views: [system, mic, camera])
        includes.spacing = 12
        includes.alignment = .firstBaseline
        let fullFrameNote = NSTextField(wrappingLabelWithString:
            "Framebar temporarily records the selected screen source as well as your camera. The export shows only your camera. If export fails, the recovery folder may contain the screen recording.")
        fullFrameNote.preferredMaxLayoutWidth = 260
        fullFrameNote.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let main = grid([
            [label("Capture"), source], [label("Format"), format], [label("Include"), includes],
            [label("Camera position"), cameraPosition], [label("Camera size"), cameraSize],
            [label("Camera shape"), cameraShape], [NSGridCell.emptyContentView, fullFrameNote],
            [label("Follow clicks"), smartZoom]
        ])
        let extra = grid([
            [label("Frame rate"), rate], [label("Longest edge"), size], [label("MP4 quality"), quality],
            [label("Pointer"), cursor], [label("Click highlight"), clicks],
            [label("Color and size"), NSStackView(views: [highlightColor, highlightSize])],
            [label("Style"), NSStackView(views: [highlightShape, animate])],
            [label("Desktop"), hideIcons]
        ])
        mainGrid = main
        advancedGrid = extra
        advanced.target = self
        advanced.action = #selector(toggleAdvanced)
        advanced.isBordered = false
        advanced.imagePosition = .imageLeading
        advanced.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        advanced.setAccessibilityLabel("Advanced recording options")
        for (button, action, key) in [(continueButton, #selector(confirm), "\r"), (cancelButton, #selector(dismiss), "\u{1b}")] {
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            button.keyEquivalent = key
            button.sizeToFit()
        }
        saveDefaults.target = self
        saveDefaults.action = #selector(saveSettings)
        saveDefaults.toolTip = "Use these choices the next time you open Recording."
        saveDefaults.sizeToFit()
        panel.defaultButtonCell = continueButton.cell as? NSButtonCell
        panel.initialFirstResponder = source
        for child in [main as NSView, advanced, extra, saveDefaults, cancelButton, continueButton] {
            panel.contentView?.addSubview(child)
        }
        formatChanged()
        if let saved = RecordingChoices.load(from: defaults) { restore(saved) }
        cameraChanged()
        return panel
    }

    private func grid(_ rows: [[NSView]]) -> NSGridView {
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 10
        grid.columnSpacing = 14
        let labelWidth = rows.compactMap { ($0.first as? NSTextField)?.intrinsicContentSize.width }.max() ?? 0
        grid.column(at: 0).width = max(99, ceil(labelWidth) + 6)
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 1).xPlacement = .leading
        return grid
    }

    @objc private func saveSettings() {
        saveDefaults.showResult(selections().save(to: defaults))
    }

    private func restore(_ saved: RecordingChoices) {
        source.selectItem(at: saved.target.rawValue)
        sourceChanged()
        format.selectItem(at: saved.gif ? 1 : 0)
        formatChanged()
        if let item = rate.menu?.item(withTag: saved.fps) { rate.select(item) }
        if let item = size.menu?.item(withTag: saved.longestEdge) { size.select(item) }
        quality.selectItem(at: saved.quality.rawValue)
        cursor.state = saved.cursor ? .on : .off
        clicks.selectItem(at: saved.clickStyle.rawValue)
        highlightColor.selectItem(withTitle: saved.highlight.color.rawValue)
        highlightSize.selectItem(at: saved.highlight.size.rawValue)
        highlightShape.selectItem(at: saved.highlight.shape.rawValue)
        animate.state = saved.highlight.animated ? .on : .off
        system.state = system.isEnabled && saved.systemAudio ? .on : .off
        mic.state = mic.isEnabled && saved.microphone ? .on : .off
        camera.state = saved.camera ? .on : .off
        cameraPosition.selectItem(at: saved.cameraPosition.rawValue)
        cameraSize.selectItem(at: saved.cameraSize.rawValue)
        cameraShape.selectItem(at: saved.cameraShape.rawValue)
        smartZoom.state = saved.smartZoom ? .on : .off
        hideIcons.state = saved.hideDesktopIcons ? .on : .off
    }

    private func selections() -> RecordingChoices {
        let gif = format.indexOfSelectedItem == 1
        return RecordingChoices(target: .init(rawValue: source.indexOfSelectedItem) ?? .area,
                                gif: gif, fps: rate.selectedTag(),
                                longestEdge: size.selectedTag(),
                                cursor: cursor.state == .on, clickStyle: .init(rawValue: clicks.indexOfSelectedItem) ?? .off,
                                highlight: .init(color: RecordingHighlightColor.allCases[highlightColor.indexOfSelectedItem],
                                                 size: .init(rawValue: highlightSize.indexOfSelectedItem) ?? .medium,
                                                 shape: .init(rawValue: highlightShape.indexOfSelectedItem) ?? .outline,
                                                 animated: animate.state == .on),
                                quality: .init(rawValue: quality.indexOfSelectedItem) ?? .automatic,
                                systemAudio: !gif && system.state == .on,
                                microphone: !gif && mic.state == .on, camera: camera.state == .on,
                                cameraPosition: .init(rawValue: cameraPosition.indexOfSelectedItem) ?? .bottomRight,
                                cameraSize: .init(rawValue: cameraSize.indexOfSelectedItem) ?? .medium,
                                cameraShape: .init(rawValue: cameraShape.indexOfSelectedItem) ?? .rectangle,
                                smartZoom: smartZoom.isEnabled && smartZoom.state == .on,
                                hideDesktopIcons: hideIcons.state == .on)
    }

    @objc private func cameraChanged() {
        cameraPosition.isEnabled = camera.state == .on
        cameraSize.isEnabled = camera.state == .on && cameraPosition.indexOfSelectedItem != RecordingCameraPosition.fullFrame.rawValue
        cameraShape.isEnabled = cameraSize.isEnabled
        updateSmartZoom()
        layoutPanel()
    }

    @objc private func toggleAdvanced() {
        expanded.toggle()
        layoutPanel()
    }

    @objc private func clicksChanged() { layoutPanel() }

    @objc private func confirm() { NSApp.stopModal(withCode: .OK) }
    @objc private func dismiss() { NSApp.stopModal(withCode: .cancel) }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if NSApp.modalWindow === sender { dismiss(); return false }
        return true
    }

    private func layoutPanel() {
        guard let panel, let main = mainGrid, let extra = advancedGrid else { return }
        main.row(at: 3).isHidden = camera.state != .on
        main.row(at: 4).isHidden = !cameraSize.isEnabled
        main.row(at: 5).isHidden = !cameraSize.isEnabled
        main.row(at: 6).isHidden = camera.state != .on || cameraPosition.indexOfSelectedItem != RecordingCameraPosition.fullFrame.rawValue
        extra.row(at: 2).isHidden = !quality.isEnabled
        let custom = clicks.isEnabled && clicks.indexOfSelectedItem == RecordingClickStyle.custom.rawValue
        for control in [highlightColor as NSControl, highlightSize, highlightShape, animate] { control.isEnabled = custom }
        extra.row(at: 5).isHidden = !custom
        extra.row(at: 6).isHidden = !custom
        extra.isHidden = !expanded
        advanced.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        advanced.setAccessibilityExpanded(expanded)
        advanced.sizeToFit()
        let mainSize = main.fittingSize
        let extraSize = extra.fittingSize
        let inset: CGFloat = 22
        let width = max(410, ceil(max(mainSize.width, extraSize.width)) + inset * 2)
        let footerY: CGFloat = 14
        let footerTop = footerY + continueButton.frame.height
        var y = footerTop + 18
        if expanded {
            extra.frame = NSRect(x: inset, y: y, width: width - inset * 2, height: extraSize.height)
            y += extraSize.height + 14
        }
        advanced.setFrameOrigin(NSPoint(x: inset - 2, y: y))
        y += advanced.frame.height + 14
        main.frame = NSRect(x: inset, y: y, width: width - inset * 2, height: mainSize.height)
        let oldTop = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        panel.setContentSize(.init(width: width, height: ceil(main.frame.maxY + inset)))
        if panel.isVisible { panel.setFrameTopLeftPoint(oldTop) }
        saveDefaults.setFrameOrigin(NSPoint(x: inset, y: footerY))
        continueButton.setFrameOrigin(NSPoint(x: width - inset - continueButton.frame.width, y: footerY))
        cancelButton.setFrameOrigin(NSPoint(x: continueButton.frame.minX - 8 - cancelButton.frame.width, y: footerY))
        panel.recalculateKeyViewLoop()
    }

    private func updateSmartZoom() {
        let fullCamera = camera.state == .on && cameraPosition.indexOfSelectedItem == RecordingCameraPosition.fullFrame.rawValue
        clicks.isEnabled = !fullCamera
        smartZoom.isEnabled = format.indexOfSelectedItem != 1 && !fullCamera
        if !smartZoom.isEnabled { smartZoom.state = .off }
    }
    @objc private func sourceChanged() {
        hideIcons.isEnabled = source.indexOfSelectedItem != RecordingChoices.Target.window.rawValue
    }

    @objc private func formatChanged() {
        let gif = format.indexOfSelectedItem == 1
        rate.removeAllItems()
        for fps in gif ? [6, 10, 15] : [15, 30, 60] {
            rate.addItem(withTitle: "\(fps) fps")
            rate.lastItem?.tag = fps
        }
        rate.selectItem(at: 1)
        size.removeAllItems()
        for edge in gif ? [480, 720, 960] : [1280, 1920, 3840] {
            size.addItem(withTitle: "\(edge) px")
            size.lastItem?.tag = edge
        }
        size.selectItem(at: 1)
        system.isEnabled = !gif
        mic.isEnabled = !gif
        quality.isEnabled = !gif
        updateSmartZoom()
        if gif { system.state = .off; mic.state = .off }
        layoutPanel()
    }

    private func label(_ title: String) -> NSTextField {
        let field = NSTextField(labelWithString: title)
        field.textColor = .secondaryLabelColor
        return field
    }

    static func pick(_ names: [String], title: String) throws -> Int {
        guard !names.isEmpty else { throw RecordingFailure("No available capture sources were found.") }
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
        // NSPopUpButton silently ignores duplicate titles when added by title.
        for name in names { menu.menu?.addItem(NSMenuItem(title: name, action: nil, keyEquivalent: "")) }
        menu.selectItem(at: 0)
        let alert = NSAlert()
        alert.messageText = title
        alert.accessoryView = menu
        alert.addButton(withTitle: "Start recording")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
        return menu.indexOfSelectedItem
    }
}

@MainActor
final class RecordingIndicator {
    private let panel: NSPanel
    private let text = NSTextField(labelWithString: "")
    private let dot = NSImageView(image: NSImage(systemSymbolName: "record.circle.fill",
                                                accessibilityDescription: "Screen recording") ?? NSImage())
    private let progress = NSProgressIndicator()
    private let button = NSButton(title: "Stop", target: nil, action: nil)
    private var timer: Timer?
    private var began: Date?

    init(target: AnyObject, action: Selector) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 304, height: 46),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        let backdrop = NSVisualEffectView(frame: panel.contentRect(forFrameRect: panel.frame))
        backdrop.material = .hudWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 12
        backdrop.layer?.masksToBounds = true
        panel.contentView = backdrop
        dot.contentTintColor = .systemRed
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = true
        progress.minValue = 0
        progress.maxValue = 100
        progress.widthAnchor.constraint(equalToConstant: 16).isActive = true
        progress.heightAnchor.constraint(equalToConstant: 16).isActive = true
        text.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        button.target = target
        button.action = action
        button.bezelStyle = .rounded
        let row = NSStackView(views: [dot, progress, text, button])
        row.spacing = 9
        row.translatesAutoresizingMaskIntoConstraints = false
        backdrop.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: backdrop.centerYAnchor)
        ])
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 16, y: frame.maxY - 16))
        }
        set("Starting recording…", action: "Stop")
        panel.orderFrontRegardless()
    }

    func running() {
        began = Date()
        updateClock()
        timer?.invalidate()
        let clock = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateClock() }
        }
        RunLoop.main.add(clock, forMode: .common)
        timer = clock
    }

    private func updateClock() {
        guard let began else { return }
        let seconds = max(0, Int(Date().timeIntervalSince(began)))
        text.stringValue = String(format: "Recording %02d:%02d", seconds / 60, seconds % 60)
    }

    func set(_ title: String, action: String?) {
        progress.stopAnimation(nil)
        progress.isHidden = true
        dot.isHidden = false
        setStatus(title, action: action)
    }

    func saving(_ title: String, percent: Int?, action: String?) {
        dot.isHidden = true
        progress.isHidden = false
        progress.isIndeterminate = percent == nil
        if let percent {
            progress.stopAnimation(nil)
            progress.doubleValue = Double(percent)
            setStatus("\(title) · \(percent)%", action: action)
        } else {
            progress.startAnimation(nil)
            setStatus(title + "…", action: action)
        }
    }

    private func setStatus(_ title: String, action: String?) {
        timer?.invalidate()
        timer = nil
        began = nil
        text.stringValue = title
        button.title = action ?? "Stop"
        button.isEnabled = action != nil
    }

    func reveal() { panel.orderFrontRegardless() }
    func saved() {
        saving("Saved", percent: 100, action: nil)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            close()
        }
    }
    func close() { timer?.invalidate(); panel.close() }
}
