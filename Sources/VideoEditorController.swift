import AppKit
import AVFoundation
import AVKit

@MainActor
final class VideoEditorController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
    private let url: URL
    private let defaults: UserDefaults
    private let onExport: (URL, MovieProgress) async throws -> Bool
    private var source: VideoEditorSource?
    private var edit = VideoEditSettings()
    private let player = AVPlayer()
    private let playerView = AVPlayerView()
    private let timeline = VideoEditTimeline()
    private let focusPicker = VideoFocusPicker()
    private let aspect = NSPopUpButton()
    private let backdrop = NSPopUpButton()
    private let customColor = NSColorWell()
    private let outputFormat = NSPopUpButton()
    private let outputQuality = NSPopUpButton()
    private let mode = NSPopUpButton()
    private static let clickHelp = "This video has no saved clicks to follow. If it’s a copy, try the original in History. For a new MP4, turn on “Save click positions” and click inside the recorded area."
    private let clickHint = NSTextField(wrappingLabelWithString: VideoEditorController.clickHelp)
    private let padding = NSSlider()
    private let shadow = NSSlider()
    private let motionBlur = NSSlider()
    private let zoom = NSSlider()
    private let mute = NSButton(checkboxWithTitle: "Mute audio", target: nil, action: nil)
    private let play = NSButton()
    private let save = NSButton()
    private let saveDefaults = SaveSettingsButton()
    private var unavailableSavedFollowClicks = false
    private let cancel = NSButton()
    private let clockLabel = NSTextField(labelWithString: "0:00.0")
    private let trimLabel = NSTextField(labelWithString: "")
    private let rangeFeedback = NSTextField(wrappingLabelWithString: "")
    private let zoomRangeLabel = NSTextField(labelWithString: "")
    private let zoomValue = NSTextField(labelWithString: "")
    private let paddingValue = NSTextField(labelWithString: "")
    private let shadowValue = NSTextField(labelWithString: "")
    private let blurValue = NSTextField(labelWithString: "")
    private let status = NSTextField(wrappingLabelWithString: "Opening recording…")
    private let progress = NSProgressIndicator()
    private var progressDisplay = MovieProgressDisplay()
    private let inspector = NSStackView()
    private let zoomOptions = NSStackView()
    private let manualTarget = NSStackView()
    private let rangeOptions = NSStackView()
    private let shadowOptions = NSStackView()
    private let blurOptions = NSStackView()
    private var trimStart = 0.0
    private var trimEnd = 0.0
    private var playhead = 0.0
    private var timeObserver: Any?
    private var playbackObserver: NSKeyValueObservation?
    private var loadTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?
    private var closed = false
    private var seeking = false
    private var nextSeek: CMTime?
    private var playAfterSeek = false
    private var rangeIssue: String?
    private var exportsGIF: Bool { outputFormat.indexOfSelectedItem == 1 }
    private struct Draft: Equatable {
        var settings: VideoEditSettings
        var start: Double
        var end: Double
    }
    private var savedDraft: Draft?
    private var exportFolder: URL?
    private var draft: Draft { Draft(settings: edit, start: trimStart, end: trimEnd) }
    private var hasUnsavedChanges: Bool { savedDraft.map { $0 != draft } ?? false }

    init(url: URL, defaults: UserDefaults = .standard, onExport: @escaping (URL, MovieProgress) async throws -> Bool) {
        self.url = url
        self.defaults = defaults
        self.onExport = onExport
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 645),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Video Editor"
        window.subtitle = url.deletingPathExtension().lastPathComponent
        window.minSize = NSSize(width: 760, height: 490)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(appWillTerminate(_:)), name: NSApplication.willTerminateNotification, object: nil)
        build(window)
        window.contentMinSize = NSSize(width: 760, height: 490)
        window.setContentSize(NSSize(width: 1000, height: 645))
        window.center()
        loadTask = Task { [weak self] in
            do {
                let source = try await VideoEditorSource.load(url)
                guard !Task.isCancelled else { return }
                self?.install(source)
            } catch {
                guard !Task.isCancelled else { return }
                self?.status.stringValue = error.localizedDescription
            }
        }
    }
    required init?(coder: NSCoder) { fatalError("Use init(url:onExport:)") }

    private func column(_ stack: NSStackView, spacing: CGFloat) {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
    }
    private func row(_ views: [NSView], spacing: CGFloat = 7) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }
    private func full(_ view: NSView, in stack: NSStackView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    private func heading(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        return label
    }
    private func caption(_ title: String, wrapping: Bool = false) -> NSTextField {
        let label = wrapping ? NSTextField(wrappingLabelWithString: title) : NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        return label
    }
    private func line(in stack: NSStackView) {
        let separator = NSBox()
        separator.boxType = .separator
        full(separator, in: stack)
    }
    private func button(_ title: String, _ action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.bezelStyle = .rounded
        b.controlSize = .small
        return b
    }
    private func symbol(_ name: String, for button: NSButton, label: String) {
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }
    private func pin(_ view: NSView, to parent: NSView, inset: CGFloat = 0) {
        view.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            view.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
            view.topAnchor.constraint(equalTo: parent.topAnchor, constant: inset),
            view.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -inset)
        ])
    }

    private func build(_ window: NSWindow) {
        let root = NSView()
        window.contentView = root
        let main = NSView()
        let rail = NSVisualEffectView()
        rail.material = .sidebar
        rail.blendingMode = .withinWindow
        for view in [main, rail] {
            root.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            view.topAnchor.constraint(equalTo: root.topAnchor).isActive = true
            view.bottomAnchor.constraint(equalTo: root.bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            main.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            main.trailingAnchor.constraint(equalTo: rail.leadingAnchor),
            rail.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            rail.widthAnchor.constraint(equalToConstant: 239)
        ])
        playerView.player = player
        playerView.controlsStyle = .none
        playerView.videoGravity = .resizeAspect
        let video = NSView()
        video.wantsLayer = true
        video.layer?.backgroundColor = NSColor(white: 0.065, alpha: 1).cgColor
        pin(playerView, to: video, inset: 14)
        main.addSubview(video)
        video.translatesAutoresizingMaskIntoConstraints = false
        let transport = row([])
        play.target = self
        play.action = #selector(playPause)
        play.bezelStyle = .rounded
        symbol("play.fill", for: play, label: "Play")
        play.keyEquivalent = " "
        play.keyEquivalentModifierMask = []
        play.isEnabled = false
        clockLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        trimLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        trimLabel.textColor = .secondaryLabelColor
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for view in [play, clockLabel, spacer, trimLabel] { transport.addArrangedSubview(view) }
        timeline.toolTip = "Drag the blue handles to trim. Click to scrub. Use the arrow keys for fine adjustments."
        timeline.setAccessibilityElement(true)
        timeline.setAccessibilityRole(.slider)
        timeline.setAccessibilityLabel("Video timeline")
        timeline.onChange = { [weak self] part, time in self?.changeTimeline(part, to: time) }
        let reset = button("Reset trim", #selector(resetTrim))
        let trimTools = row([button("Set in", #selector(markStart)), button("Set out", #selector(markEnd)), reset])
        let bottom = NSStackView()
        column(bottom, spacing: 4)
        full(transport, in: bottom)
        full(timeline, in: bottom)
        bottom.addArrangedSubview(trimTools)
        rangeFeedback.font = .systemFont(ofSize: 11)
        rangeFeedback.textColor = .secondaryLabelColor
        rangeFeedback.setAccessibilityLabel("Timeline feedback")
        full(rangeFeedback, in: bottom)
        rangeFeedback.isHidden = true
        main.addSubview(bottom)
        bottom.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            video.leadingAnchor.constraint(equalTo: main.leadingAnchor),
            video.trailingAnchor.constraint(equalTo: main.trailingAnchor),
            video.topAnchor.constraint(equalTo: main.topAnchor),
            video.bottomAnchor.constraint(equalTo: bottom.topAnchor, constant: -12),
            bottom.leadingAnchor.constraint(equalTo: main.leadingAnchor, constant: 16),
            bottom.trailingAnchor.constraint(equalTo: main.trailingAnchor, constant: -16),
            bottom.bottomAnchor.constraint(equalTo: main.bottomAnchor, constant: -13),
            timeline.heightAnchor.constraint(equalToConstant: 63)
        ])

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let document = VideoInspectorDocument()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        column(inspector, spacing: 9)
        document.addSubview(inspector)
        inspector.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            inspector.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 15),
            inspector.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -15),
            inspector.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
            inspector.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16)
        ])
        buildInspector()
        inspector.isHidden = true
        let footer = NSStackView()
        column(footer, spacing: 6)
        status.font = .systemFont(ofSize: 11)
        status.textColor = .secondaryLabelColor
        full(status, in: footer)
        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        full(progress, in: footer)
        progress.isHidden = true
        save.title = "Save"
        save.toolTip = "Save an edited copy to History and show it in the corner to copy or drag."
        save.bezelStyle = .rounded
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        save.target = self
        save.action = #selector(saveDocument(_:))
        save.isEnabled = false
        cancel.title = "Cancel export"
        cancel.bezelStyle = .rounded
        cancel.target = self
        cancel.action = #selector(cancelExport)
        outputFormat.addItems(withTitles: ["MP4 video", "Animated GIF · 12 fps"])
        outputFormat.target = self
        outputFormat.action = #selector(updateAudioControl)
        outputFormat.isEnabled = false
        outputFormat.setAccessibilityLabel("Export format")
        outputFormat.toolTip = "GIFs are silent and fit within 960 pixels on the longest edge."
        full(outputFormat, in: footer)
        RecordingQuality.configure(outputQuality)
        outputQuality.isEnabled = false
        full(outputQuality, in: footer)
        saveDefaults.target = self
        saveDefaults.action = #selector(saveSettings)
        saveDefaults.toolTip = "Use this style and export format for future videos. Each clip keeps its own timing."
        saveDefaults.isEnabled = false
        full(saveDefaults, in: footer)
        full(save, in: footer)
        full(cancel, in: footer)
        cancel.isHidden = true
        for view in [scroll, footer] { view.translatesAutoresizingMaskIntoConstraints = false; rail.addSubview(view) }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: rail.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: rail.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: rail.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),
            footer.leadingAnchor.constraint(equalTo: rail.leadingAnchor, constant: 15),
            footer.trailingAnchor.constraint(equalTo: rail.trailingAnchor, constant: -15),
            footer.bottomAnchor.constraint(equalTo: rail.bottomAnchor, constant: -14)
        ])
    }

    private func buildInspector() {
        func popup(_ name: String, _ control: NSPopUpButton, _ titles: [String]) {
            inspector.addArrangedSubview(caption(name))
            control.addItems(withTitles: titles)
            control.setAccessibilityLabel(name)
            control.target = self
            control.action = #selector(controlsChanged)
            full(control, in: inspector)
        }
        func slider(_ name: String, _ control: NSSlider, _ value: NSTextField, range: ClosedRange<Double>,
                    initial: Double, in stack: NSStackView) {
            value.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            control.minValue = range.lowerBound
            control.maxValue = range.upperBound
            control.doubleValue = initial
            control.isContinuous = true
            control.setAccessibilityLabel(name)
            control.target = self
            control.action = #selector(controlsChanged)
            let header = row([caption(name), value])
            stack.addArrangedSubview(header)
            full(control, in: stack)
        }
        inspector.addArrangedSubview(heading("Canvas"))
        popup("Aspect ratio", aspect, VideoCanvasAspect.allCases.map(\.rawValue))
        popup("Background", backdrop, VideoCanvasColor.allCases.map(\.rawValue))
        customColor.color = NSColor(cgColor: edit.customColor) ?? .black
        customColor.target = self
        customColor.action = #selector(controlsChanged)
        customColor.setAccessibilityLabel("Custom background color")
        customColor.toolTip = "Choose a background color"
        inspector.addArrangedSubview(customColor)
        slider("Padding", padding, paddingValue, range: 0...20, initial: 0, in: inspector)
        column(shadowOptions, spacing: 4)
        slider("Shadow", shadow, shadowValue, range: 0...100, initial: 0, in: shadowOptions)
        full(shadowOptions, in: inspector)
        line(in: inspector)
        inspector.addArrangedSubview(heading("Camera"))
        popup("Focus zoom", mode, VideoFocusMode.allCases.map(\.rawValue))
        mode.autoenablesItems = false
        mode.item(withTitle: VideoFocusMode.smart.rawValue)?.isEnabled = false
        clickHint.font = .systemFont(ofSize: 11)
        clickHint.textColor = .secondaryLabelColor
        clickHint.isHidden = true
        full(clickHint, in: inspector)
        column(zoomOptions, spacing: 7)
        slider("Magnification", zoom, zoomValue, range: 1.05...4, initial: 1.7, in: zoomOptions)
        column(blurOptions, spacing: 4)
        slider("Motion blur", motionBlur, blurValue, range: 0...100, initial: 0, in: blurOptions)
        full(blurOptions, in: zoomOptions)
        column(manualTarget, spacing: 5)
        let focusHint = caption("Choose the zoom center in the thumbnail below.", wrapping: true)
        focusHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        full(focusHint, in: manualTarget)
        focusPicker.toolTip = "Click or drag to choose the center of the zoom. Use arrow keys to adjust."
        focusPicker.setAccessibilityElement(true)
        focusPicker.setAccessibilityRole(.group)
        focusPicker.setAccessibilityLabel("Zoom focus position")
        focusPicker.onPick = { [weak self] point in
            self?.edit.focus = point
            self?.refreshComposition()
        }
        full(focusPicker, in: manualTarget)
        focusPicker.heightAnchor.constraint(equalToConstant: 86).isActive = true
        full(manualTarget, in: zoomOptions)
        column(rangeOptions, spacing: 4)
        zoomRangeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        rangeOptions.addArrangedSubview(zoomRangeLabel)
        rangeOptions.addArrangedSubview(row([button("Start here", #selector(setZoomIn)), button("End here", #selector(setZoomOut))]))
        full(rangeOptions, in: zoomOptions)
        full(zoomOptions, in: inspector)
        line(in: inspector)
        mute.target = self
        mute.action = #selector(controlsChanged)
        mute.isEnabled = false
        inspector.addArrangedSubview(mute)
        updateInspector()
    }

    private func install(_ source: VideoEditorSource) {
        self.source = source
        trimEnd = source.duration.seconds
        timeline.duration = trimEnd
        edit.zoomIn = min(trimEnd * 0.25, (trimEnd - minimumZoomRange) / 2)
        edit.zoomOut = trimEnd - edit.zoomIn
        let hasClicks = !source.clicks.isEmpty
        let followClicks = mode.item(withTitle: VideoFocusMode.smart.rawValue)
        followClicks?.isEnabled = hasClicks
        if let saved = SavedVideoSettings.load(from: defaults) { restore(saved, hasClicks: hasClicks) }
        savedDraft = draft
        followClicks?.toolTip = hasClicks ? nil : clickHint.stringValue
        clickHint.isHidden = hasClicks
        LocalDiagnostics.shared.record(hasClicks ? .editorHasClicks : .editorNoClicks)
        let item = AVPlayerItem(asset: source.asset)
        player.replaceCurrentItem(with: item)
        refreshComposition()
        player.actionAtItemEnd = .pause
        play.isEnabled = true
        inspector.isHidden = false
        outputFormat.isEnabled = true
        updateAudioControl()
        save.isEnabled = true
        saveDefaults.isEnabled = true
        status.stringValue = ""
        status.isHidden = true
        playbackObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.refreshPlayButton() }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 12), queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.seeking else { return }
                let t = self.player.currentTime().seconds
                guard t.isFinite else { return }
                self.playhead = min(self.trimEnd, max(self.trimStart, t))
                self.updatePlayhead()
            }
        }
        updateTrim()
        updateInspector()
        buildThumbnails(source)
    }

    private func buildThumbnails(_ source: VideoEditorSource) {
        let generator = AVAssetImageGenerator(asset: source.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 440, height: 240)
        let count = 10
        timeline.thumbnails = Array(repeating: nil, count: count)
        thumbnailTask = Task { [weak self] in
            for i in 0..<count {
                guard !Task.isCancelled else { return }
                let t = source.duration.seconds * (Double(i) + 0.4) / Double(count)
                if let frame = try? await generator.image(at: CMTime(seconds: t, preferredTimescale: 60000)),
                   !Task.isCancelled, let self {
                    let image = NSImage(cgImage: frame.image, size: NSSize(width: frame.image.width, height: frame.image.height))
                    self.timeline.thumbnails[i] = image
                    self.updateFocusThumbnail()
                }
            }
        }
    }
    private func updateFocusThumbnail() {
        guard let source, !timeline.thumbnails.isEmpty else { return }
        let index = min(timeline.thumbnails.count - 1, Int(playhead / source.duration.seconds * Double(timeline.thumbnails.count)))
        if let image = timeline.thumbnails[max(0, index)] ?? timeline.thumbnails.compactMap({ $0 }).first,
           focusPicker.thumbnail !== image { focusPicker.thumbnail = image }
    }
    private func updateInspector() {
        zoomOptions.isHidden = edit.focusMode == .off
        manualTarget.isHidden = edit.focusMode == .smart
        rangeOptions.isHidden = edit.focusMode != .timed
        blurOptions.isHidden = edit.focusMode != .timed && edit.focusMode != .smart
        shadowOptions.isHidden = !(source.map { edit.layout(for: $0.displaySize).hasMargin } ?? false)
        customColor.isHidden = edit.background != .custom
        paddingValue.stringValue = "\(Int((edit.padding * 100).rounded()))%"
        shadowValue.stringValue = "\(Int((edit.shadow * 100).rounded()))%"
        blurValue.stringValue = "\(Int((edit.motionBlur * 100).rounded()))%"
        zoomValue.stringValue = String(format: "%.2f×", edit.zoom)
        zoomRangeLabel.stringValue = "\(stamp(edit.zoomIn)) – \(stamp(edit.zoomOut))"
        timeline.zoomRange = edit.focusMode == .timed ? edit.zoomIn...edit.zoomOut : nil
        updateRangeFeedback()
    }
    @objc private func updateAudioControl() {
        outputQuality.isHidden = exportsGIF
        outputQuality.isEnabled = !exportsGIF && exportTask == nil
        let hasAudio = source?.audioTracks.isEmpty == false
        mute.isEnabled = hasAudio && !exportsGIF
        mute.title = exportsGIF ? "GIF has no audio" : "Mute audio"
        mute.toolTip = exportsGIF ? "GIF playback and export are silent." : (hasAudio ? nil : "This recording has no audio track.")
        mute.state = (exportsGIF || edit.muted) ? .on : .off
        player.isMuted = exportsGIF || edit.muted
    }
    private func restore(_ saved: SavedVideoSettings, hasClicks: Bool) {
        aspect.selectItem(withTitle: saved.aspect.rawValue)
        backdrop.selectItem(withTitle: saved.background.rawValue)
        customColor.color = saved.color.nsColor
        edit.customColor = customColor.color.cgColor
        unavailableSavedFollowClicks = saved.focusMode == .smart && !hasClicks
        let availableMode: VideoFocusMode = unavailableSavedFollowClicks ? .off : saved.focusMode
        if unavailableSavedFollowClicks {
            clickHint.stringValue = "Your saved Follow clicks setting needs recorded clicks. Zoom is off for this video."
        }
        mode.selectItem(withTitle: availableMode.rawValue)
        padding.doubleValue = saved.padding * 100
        shadow.doubleValue = saved.shadow * 100
        motionBlur.doubleValue = saved.motionBlur * 100
        zoom.doubleValue = saved.zoom
        edit.focus = CGPoint(x: min(1, max(0, saved.focus.x)), y: min(1, max(0, saved.focus.y)))
        focusPicker.focus = edit.focus
        edit.muted = saved.muted
        mute.state = saved.muted ? .on : .off
        outputFormat.selectItem(at: saved.gif ? 1 : 0)
        outputQuality.selectItem(at: saved.quality.rawValue)
        readControls()
    }

    @objc private func saveSettings() {
        guard source != nil, exportTask == nil else { return }
        guard let color = NSColor(cgColor: edit.customColor)?.usingColorSpace(.sRGB) else {
            saveDefaults.showResult(false)
            return
        }
        let saved = SavedVideoSettings(aspect: edit.aspect, background: edit.background,
            color: EditorInk(r: color.redComponent, g: color.greenComponent, b: color.blueComponent),
            padding: edit.padding, shadow: edit.shadow, motionBlur: edit.motionBlur,
            focusMode: unavailableSavedFollowClicks ? .smart : edit.focusMode,
            zoom: edit.zoom, focus: edit.focus, muted: edit.muted, gif: exportsGIF,
            quality: RecordingQuality(rawValue: outputQuality.indexOfSelectedItem) ?? .automatic)
        saveDefaults.showResult(saved.save(to: defaults))
    }

    @objc private func controlsChanged(_ sender: NSControl) {
        if sender === mode && unavailableSavedFollowClicks {
            unavailableSavedFollowClicks = false
            clickHint.stringValue = Self.clickHelp
            mode.item(withTitle: VideoFocusMode.smart.rawValue)?.toolTip = Self.clickHelp
        }
        readControls()
        updateAudioControl()
        rangeIssue = nil
        updateInspector()
        refreshComposition()
    }

    private func readControls() {
        edit.aspect = VideoCanvasAspect.allCases[max(0, aspect.indexOfSelectedItem)]
        edit.background = VideoCanvasColor.allCases[max(0, backdrop.indexOfSelectedItem)]
        if edit.background == .custom, let color = customColor.color.usingColorSpace(.sRGB) {
            edit.customColor = color.withAlphaComponent(1).cgColor
        }
        edit.focusMode = VideoFocusMode.allCases[max(0, mode.indexOfSelectedItem)]
        edit.padding = CGFloat(padding.doubleValue / 100)
        edit.shadow = CGFloat(shadow.doubleValue / 100)
        edit.motionBlur = motionBlur.doubleValue / 100
        edit.zoom = CGFloat(zoom.doubleValue)
        if !exportsGIF { edit.muted = mute.state == .on }
    }
    private func refreshComposition() {
        window?.isDocumentEdited = hasUnsavedChanges
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 35_000_000) } catch { return }
            guard let self, let source = self.source, let item = self.player.currentItem else { return }
            guard let video = try? await source.composition(for: self.edit),
                  !Task.isCancelled, !self.closed, self.player.currentItem === item else { return }
            item.videoComposition = video
            if self.player.rate == 0 { self.requestSeek(self.playhead) }
        }
    }

    private func stamp(_ s: Double) -> String {
        let deciseconds = Int(max(0, s) * 10 + 0.00001)
        return String(format: "%d:%02d.%d", deciseconds / 600, (deciseconds / 10) % 60, deciseconds % 10)
    }
    private var minimumRange: Double {
        guard let source else { return 0 }
        return min(source.duration.seconds, source.frameDuration.seconds)
    }
    private var minimumZoomRange: Double {
        guard let source else { return 0 }
        return min(source.duration.seconds, 2 * source.frameDuration.seconds)
    }
    private func updateRangeFeedback() {
        var message = rangeIssue
        if message == nil && edit.focusMode == .timed {
            if edit.zoomIn >= trimEnd || edit.zoomOut <= trimStart {
                message = "The timed zoom is outside this trim. Move a zoom endpoint or extend the trim."
            } else if edit.zoomIn < trimStart || edit.zoomOut > trimEnd {
                message = "Only the part of the timed zoom inside the trim will be exported."
            }
        }
        rangeFeedback.stringValue = message ?? ""
        rangeFeedback.isHidden = message == nil
    }
    private func rangeConflict(_ message: String) {
        rangeIssue = message
        updateRangeFeedback()
    }
    private func time(_ seconds: Double) -> CMTime {
        if let source, seconds >= source.duration.seconds { return source.duration }
        return CMTime(seconds: seconds, preferredTimescale: 60000)
    }
    private func updatePlayhead() {
        clockLabel.stringValue = stamp(playhead)
        timeline.playhead = playhead
        timeline.setAccessibilityValue(stamp(playhead))
        updateFocusThumbnail()
    }
    private func updateTrim() {
        window?.isDocumentEdited = hasUnsavedChanges
        timeline.start = trimStart
        timeline.end = trimEnd
        trimLabel.stringValue = "\(stamp(trimStart)) – \(stamp(trimEnd))   ·   \(stamp(trimEnd - trimStart))"
        trimLabel.toolTip = "Trim start, end, and selected duration"
        player.currentItem?.forwardPlaybackEndTime = time(trimEnd)
        updatePlayhead()
        updateRangeFeedback()
    }
    private func changeTimeline(_ part: VideoEditTimeline.Part, to seconds: Double) {
        guard let source else { return }
        player.pause()
        playAfterSeek = false
        rangeIssue = nil
        switch part {
        case .playhead: playhead = min(trimEnd, max(trimStart, seconds))
        case .start:
            let proposed = max(0, seconds)
            guard trimEnd - proposed >= minimumRange - 0.0000001 else {
                rangeConflict("Choose a trim start at least one frame before the end.")
                return
            }
            trimStart = proposed
            playhead = trimStart
        case .end:
            let proposed = min(source.duration.seconds, seconds)
            guard proposed - trimStart >= minimumRange - 0.0000001 else {
                rangeConflict("Choose a trim end at least one frame after the start.")
                return
            }
            trimEnd = proposed
            playhead = trimEnd
        }
        updateTrim()
        requestSeek(playhead)
    }
    private func requestSeek(_ seconds: Double) {
        // AVPlayer presents no image at the exact end of some assets.
        let displayed = seconds == source?.duration.seconds ? max(0, seconds - minimumRange / 2) : seconds
        nextSeek = time(displayed)
        sendPendingSeek()
    }
    private func sendPendingSeek() {
        guard !seeking, !closed else { return }
        guard let target = nextSeek else {
            if playAfterSeek { playAfterSeek = false; player.play() }
            return
        }
        nextSeek = nil
        seeking = true
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.seeking = false
                self?.sendPendingSeek()
            }
        }
    }
    private func refreshPlayButton() {
        let paused = player.timeControlStatus == .paused
        symbol(paused ? "play.fill" : "pause.fill", for: play, label: paused ? "Play" : "Pause")
    }
    @objc private func playPause() {
        guard source != nil else { return }
        if player.timeControlStatus != .paused || playAfterSeek {
            playAfterSeek = false
            player.pause()
        } else {
            playAfterSeek = true
            if playhead >= trimEnd - minimumRange / 2 || playhead < trimStart { playhead = trimStart }
            requestSeek(playhead)
        }
    }
    @objc private func markStart() { changeTimeline(.start, to: playhead) }
    @objc private func markEnd() { changeTimeline(.end, to: playhead) }
    @objc private func resetTrim() {
        guard let source else { return }
        trimStart = 0
        trimEnd = source.duration.seconds
        rangeIssue = nil
        updateTrim()
    }
    @objc private func setZoomIn() {
        guard source != nil else { return }
        guard edit.zoomOut - playhead >= minimumZoomRange - 0.0000001 else {
            rangeConflict("The zoom needs two frames. Choose an earlier start or move its end first.")
            return
        }
        edit.zoomIn = playhead
        rangeIssue = nil
        updateInspector()
        refreshComposition()
    }
    @objc private func setZoomOut() {
        guard source != nil else { return }
        guard playhead - edit.zoomIn >= minimumZoomRange - 0.0000001 else {
            rangeConflict("The zoom needs two frames. Choose a later end or move its start first.")
            return
        }
        edit.zoomOut = playhead
        rangeIssue = nil
        updateInspector()
        refreshComposition()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(saveDocument(_:)) || (save.isEnabled && !closed && window?.attachedSheet == nil)
    }

    @objc func saveDocument(_ sender: Any?) {
        guard let source, !closed, exportTask == nil, window?.attachedSheet == nil else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("FramebarVideoExport-" + UUID().uuidString, isDirectory: true)
        let gif = exportsGIF
        let output = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + " Edited").appendingPathExtension(gif ? "gif" : "mp4")
        let renderedMovie = gif ? folder.appendingPathComponent("Rendered.mp4") : output
        let exportingDraft = draft
        do {
            let range = CMTimeRange(start: time(trimStart), end: time(trimEnd))
            var renderSettings = edit
            if gif { renderSettings.muted = true }
            let quality = RecordingQuality(rawValue: outputQuality.indexOfSelectedItem) ?? .automatic
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            exportFolder = folder
            setExporting(true)
            exportTask = Task { [weak self] in
                let saveProgress = MovieProgress { [weak self] title, fraction in
                    guard let self, !self.closed else { return }
                    self.showProgress(title, fraction: fraction)
                }
                defer {
                    self?.exportTask = nil
                    self?.setExporting(false)
                }
                do {
                    let session = try await source.exportSession(edit: renderSettings, range: range,
                        maximumEdge: gif ? 960 : 3840, quality: gif ? .compatible : quality)
                    try Task.checkCancellation()
                    let render = saveProgress.part(0...(gif ? 0.55 : 0.94), gif ? "Rendering GIF frames" : "Exporting MP4")
                    try await render.export(session, to: renderedMovie)
                    if gif {
                        try Task.checkCancellation()
                        let encode = saveProgress.part(0.55...0.94, "Encoding GIF")
                        try await RecordingExport.gif(from: renderedMovie, to: output, fps: 12, progress: encode)
                        try FileManager.default.removeItem(at: renderedMovie)
                    }
                    try Task.checkCancellation()
                    guard let self, !self.closed else { throw CancellationError() }
                    let saved = try await self.onExport(output, saveProgress.part(0.94...1, "Saving to history"))
                    self.exportFolder = nil
                    if saved {
                        self.savedDraft = exportingDraft
                        self.window?.isDocumentEdited = self.hasUnsavedChanges
                        if self.hasUnsavedChanges {
                            self.status.stringValue = "Copy saved. Your newer edits are still open."
                        } else {
                            self.close()
                        }
                    } else {
                        self.status.stringValue = "Couldn’t save to History. Your edit is still open."
                    }
                } catch {
                    try? FileManager.default.removeItem(at: folder)
                    self?.exportFolder = nil
                    self?.status.stringValue = Task.isCancelled ? "Export cancelled." : error.localizedDescription
                }
            }
        } catch {
            status.isHidden = false
            status.stringValue = error.localizedDescription
        }
    }
    private func showProgress(_ title: String, fraction: Double?) {
        if let percent = progressDisplay.measured(fraction) {
            progress.stopAnimation(nil)
            progress.isIndeterminate = false
            progress.doubleValue = Double(percent) / 100
            status.stringValue = "\(title) · \(percent)%"
        } else {
            progress.isIndeterminate = true
            progress.startAnimation(nil)
            status.stringValue = title + "…"
        }
    }

    private func setExporting(_ active: Bool) {
        save.isEnabled = !active
        saveDefaults.isEnabled = !active
        outputFormat.isEnabled = !active
        outputQuality.isEnabled = !active && !exportsGIF
        cancel.isHidden = !active
        progress.isHidden = !active
        status.isHidden = false
        progress.stopAnimation(nil)
        progress.isIndeterminate = false
        if active {
            progressDisplay = MovieProgressDisplay()
            progress.doubleValue = 0
            status.stringValue = exportsGIF ? "Rendering GIF frames…" : "Exporting MP4…"
        }
    }
    @objc private func cancelExport() { exportTask?.cancel() }

    func confirmDiscardForTermination() -> Bool { confirmLeaving(quitting: true) }

    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmLeaving(quitting: false) }

    private func confirmLeaving(quitting: Bool) -> Bool {
        let exporting = exportFolder != nil
        guard exporting || hasUnsavedChanges else { return true }
        let alert = NSAlert()
        alert.messageText = exporting ? "Cancel this export?" : "Discard your video edits?"
        alert.informativeText = exporting
            ? "The edited copy of “\(url.lastPathComponent)” is still exporting."
            : "Save an edited copy of “\(url.lastPathComponent)” to keep these changes."
        if exporting && hasUnsavedChanges { alert.informativeText += " Your unsaved edits will also be discarded." }
        alert.addButton(withTitle: exporting ? "Keep Exporting" : "Keep Editing")
        let leave = quitting ? "Quit" : "Close"
        alert.addButton(withTitle: exporting ? "Cancel Export and " + leave : "Discard and " + leave)
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ notification: Notification) { finishSession() }

    @objc private func appWillTerminate(_ notification: Notification) {
        finishSession()
        // The process can exit before the cancelled task resumes.
        if let exportFolder { try? FileManager.default.removeItem(at: exportFolder) }
    }
    private func finishSession() {
        guard !closed else { return }
        closed = true
        NotificationCenter.default.removeObserver(self, name: NSApplication.willTerminateNotification, object: nil)
        player.pause()
        loadTask?.cancel()
        refreshTask?.cancel()
        thumbnailTask?.cancel()
        exportTask?.cancel()
        // The export task cleans up after its encoder or file copy stops.
        playbackObserver?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver); self.timeObserver = nil }
        player.replaceCurrentItem(with: nil)
        playerView.player = nil
    }
}

private final class VideoInspectorDocument: NSView {
    override var isFlipped: Bool { true }
}
