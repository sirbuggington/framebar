import AppKit
import ScreenCaptureKit

private actor ScrollFrameReader {
    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private var stitcher: ScrollStitcher

    init(filter: SCContentFilter, configuration: SCStreamConfiguration, axis: ScrollAxis) {
        self.filter = filter
        self.configuration = configuration
        stitcher = ScrollStitcher(axis: axis)
    }

    func sample() async throws -> (ScrollSample, Int, Int) {
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        try Task.checkCancellation()
        let update = try stitcher.add(image)
        guard let size = stitcher.dimensions else { throw ScrollStitchError.noFrames }
        return (update, size.width, size.height)
    }

    func finish() throws -> CGImage { try stitcher.finish() }
}

private enum ScrollControlError: LocalizedError {
    case lostDisplay, missingFilter
    var errorDescription: String? {
        switch self {
        case .lostDisplay: return "The display or its resolution changed. Select the area again."
        case .missingFilter: return "The scrolling controls couldn’t be excluded. Select the area again."
        }
    }
}

@MainActor
final class ScrollingController: NSObject {
    private let onFinish: (NSImage) -> Void
    private let onError: (Error) -> Void
    private var session: UUID?
    private var task: Task<Void, Never>?
    private var selection: (SCDisplay, CGRect)?
    private var panel: NSPanel?
    private var direction: NSSegmentedControl?
    private var status: NSTextField?
    private var detail: NSTextField?
    private var action: NSButton?
    private var recording = false
    private var finishRequested = false
    private var finishMatchedOnly = false
    private var needsMatch = false

    var isBusy: Bool { session != nil }

    init(onFinish: @escaping (NSImage) -> Void, onError: @escaping (Error) -> Void) {
        self.onFinish = onFinish
        self.onError = onError
    }

    func start() {
        guard !isBusy else { return }
        let id = UUID()
        session = id
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let selection = try await CaptureEngine.selectRegion()
                guard session == id else { return }
                self.selection = selection
                showPanel(display: selection.0, area: selection.1)
            } catch {
                fail(error, id: id)
            }
        }
    }

    @objc func cancel() {
        guard let id = session else { return }
        task?.cancel()
        fail(CancellationError(), id: id)
    }

    private func reset() {
        session = nil
        task = nil
        selection = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        direction = nil
        status = nil
        detail = nil
        action = nil
        recording = false
        finishRequested = false
        finishMatchedOnly = false
        needsMatch = false
    }

    private func fail(_ error: Error, id: UUID) {
        guard session == id else { return }
        reset()
        onError(error)
    }

    private func showPanel(display: SCDisplay, area: CGRect) {
        let size = NSSize(width: 396, height: 154)
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "Scrolling Capture"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isMovableByWindowBackground = true
        let axis = NSSegmentedControl(labels: ["Scroll down", "Scroll right"],
                                      trackingMode: .selectOne, target: nil, action: nil)
        axis.selectedSegment = 0
        axis.setAccessibilityLabel("Scroll direction")
        let message = NSTextField(wrappingLabelWithString: "Choose a direction, then start the capture.")
        message.font = .systemFont(ofSize: 13, weight: .medium)
        let count = NSTextField(labelWithString: "Keep the pointer over the content as you scroll.")
        count.font = .systemFont(ofSize: 12)
        count.textColor = .secondaryLabelColor
        count.lineBreakMode = .byTruncatingTail

        let stop = NSButton(title: "Start", target: self, action: #selector(performAction))
        stop.bezelStyle = .rounded
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(self.cancel))
        cancel.bezelStyle = .rounded
        let buttons = NSStackView(views: [cancel, stop])
        buttons.orientation = .horizontal
        buttons.spacing = 8

        guard let content = window.contentView else { return }
        for control in [axis, message, count, buttons] as [NSView] {
            control.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(control)
        }
        NSLayoutConstraint.activate([
            axis.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            axis.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            message.leadingAnchor.constraint(equalTo: axis.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            message.topAnchor.constraint(equalTo: axis.bottomAnchor, constant: 8),
            count.leadingAnchor.constraint(equalTo: axis.leadingAnchor),
            count.trailingAnchor.constraint(equalTo: message.trailingAnchor),
            count.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 3),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10)
        ])
        direction = axis
        status = message
        detail = count
        action = stop
        panel = window
        if let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }) {
            let visible = screen.visibleFrame.insetBy(dx: 12, dy: 12)
            let sx = screen.frame.width / display.frame.width
            let sy = screen.frame.height / display.frame.height
            let target = CGRect(x: screen.frame.minX + area.minX * sx, y: screen.frame.maxY - area.maxY * sy,
                                width: area.width * sx, height: area.height * sy)
            let frame = window.frame.size
            let corners = [CGPoint(x: visible.maxX - frame.width, y: visible.maxY - frame.height),
                           CGPoint(x: visible.minX, y: visible.maxY - frame.height),
                           CGPoint(x: visible.maxX - frame.width, y: visible.minY), visible.origin]
            func overlap(_ origin: CGPoint) -> CGFloat {
                let intersection = CGRect(origin: origin, size: frame).intersection(target)
                return intersection.isNull ? 0 : intersection.width * intersection.height
            }
            if let corner = corners.min(by: { overlap($0) < overlap($1) }) { window.setFrameOrigin(corner) }
        } else {
            window.center()
        }
        window.orderFrontRegardless()
    }

    @objc private func performAction() {
        guard let id = session, let selection else { return }
        if recording {
            finishRequested = true
            finishMatchedOnly = needsMatch
            action?.isEnabled = false
            return
        }
        recording = true
        direction?.isEnabled = false
        let axis: ScrollAxis = direction?.selectedSegment == 1 ? .horizontal : .vertical
        action?.title = "Finish"
        action?.isEnabled = false
        status?.stringValue = "Capturing the starting view…"
        task = Task { [weak self] in
            guard let self else { return }
            do {
                try await record(selection.0, area: selection.1, axis: axis, id: id)
            } catch {
                fail(error, id: id)
            }
        }
    }

    private func record(_ selected: SCDisplay, area: CGRect, axis: ScrollAxis, id: UUID) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == selected.displayID }),
              display.frame.size == selected.frame.size,
              CGRect(origin: .zero, size: display.frame.size).contains(area) else { throw ScrollControlError.lostDisplay }
        let pid = ProcessInfo.processInfo.processIdentifier
        let app = content.applications.filter { $0.processID == pid }
        let icons = CaptureEngine.desktopIcons(in: content, hidden: UserDefaults.standard.bool(forKey: "hideCaptureDesktopIcons"))
        let filter: SCContentFilter
        if app.isEmpty {
            let ownWindowIDs = Set(NSApp.windows.map { $0.windowNumber })
            let windows = content.windows.filter { $0.owningApplication?.processID == pid || ownWindowIDs.contains(Int($0.windowID)) }
            guard let number = panel?.windowNumber, windows.contains(where: { Int($0.windowID) == number }) else {
                throw ScrollControlError.missingFilter
            }
            filter = SCContentFilter(display: display, excludingWindows: windows + icons)
        } else {
            filter = SCContentFilter(display: display, excludingApplications: app, exceptingWindows: icons)
        }
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.sourceRect = area
        config.width = Int((area.width * scale).rounded())
        config.height = Int((area.height * scale).rounded())
        guard min(config.width, config.height) >= 48,
              max(config.width, config.height) <= ScrollStitcher.maxSide,
              config.width <= ScrollStitcher.maxFramePixels / config.height else { throw ScrollStitchError.invalidFrame }
        config.showsCursor = false
        let reader = ScrollFrameReader(filter: filter, configuration: config, axis: axis)
        let instruction = axis == .vertical ? "Scroll down slowly, then click Finish." : "Scroll right slowly, then click Finish."
        var hasFrames = false
        var stopped = false

        while session == id {
            try Task.checkCancellation()
            if finishRequested && (finishMatchedOnly || stopped) { break }
            if !stopped {
                do {
                    let (update, width, height) = try await reader.sample()
                    try Task.checkCancellation()
                    guard session == id else { return }
                    hasFrames = true
                    if finishRequested && finishMatchedOnly { break }
                    detail?.stringValue = "Captured \(width) × \(height) pixels"
                    switch update {
                    case .first, .added, .stationary:
                        needsMatch = false
                        status?.stringValue = instruction
                    case .unmatched:
                        needsMatch = true
                        status?.stringValue = "Couldn’t match this view. Scroll back toward the last captured spot."
                    case .limitReached:
                        stopped = true
                        needsMatch = true
                        status?.stringValue = "Size limit reached. Finish to save the captured part."
                    }
                } catch {
                    try Task.checkCancellation()
                    guard hasFrames else { throw error }
                    if finishRequested && finishMatchedOnly { break }
                    stopped = true
                    needsMatch = true
                    status?.stringValue = "Capture stopped. Finish to save the captured part."
                    detail?.stringValue = error.localizedDescription
                }
                if finishRequested && !needsMatch { break }
                // If the final sample fails to line up, get explicit partial-save intent.
                if needsMatch { finishRequested = false }
                action?.isEnabled = true
                action?.title = needsMatch ? "Finish captured part" : "Finish"
            }
            try await Task.sleep(nanoseconds: 180_000_000)
        }
        try Task.checkCancellation()
        guard session == id else { return }
        status?.stringValue = "Assembling your capture…"
        action?.isEnabled = false
        let image = try await reader.finish()
        try Task.checkCancellation()
        guard session == id else { return }
        let result = FramebarImageInput.image(from: image, logicalSize: CGSize(width: CGFloat(image.width) / scale,
                                                                              height: CGFloat(image.height) / scale))
        reset()
        onFinish(result)
    }
}
