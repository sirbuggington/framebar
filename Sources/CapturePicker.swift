import AppKit
import ScreenCaptureKit

@MainActor
final class CaptureAppFocus {
    private var previousApp: NSRunningApplication?

    func take(fallback: NSRunningApplication? = nil) {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if let frontmost, frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = frontmost
        } else if let fallback, !fallback.isTerminated,
                  fallback.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp = fallback
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func forget() { previousApp = nil }

    func restore() {
        defer { previousApp = nil }
        guard let previousApp, !previousApp.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier else { return }
        NSApp.yieldActivation(to: previousApp)
        _ = previousApp.activate(from: .current, options: [])
    }
}

enum CapturePickerMode {
    case area(CaptureAreaPreset)
    case window([SCWindow])
}

enum CaptureChoice {
    case area(CaptureDisplayImage, CGRect)
    case window(SCWindow)
}

enum CaptureArrow: UInt16 {
    case left = 123, right = 124, down = 125, up = 126

    func move(_ p: CGPoint, coarse: Bool, viewSize: CGSize, pixelSize: CGSize, fixedArea: CGRect?) -> CGPoint {
        let sx = pixelSize.width / viewSize.width, sy = pixelSize.height / viewSize.height
        let step: CGFloat = coarse ? 10 : 1
        var x = (p.x * sx).rounded(), y = (p.y * sy).rounded()
        // Start at the actual fixed rectangle when its center was pinned
        // inside a screen edge, so every available step moves the area.
        if let fixedArea {
            x = (fixedArea.minX * sx).rounded() + floor((fixedArea.width * sx).rounded() / 2)
            y = (fixedArea.minY * sy).rounded() + floor((fixedArea.height * sy).rounded() / 2)
        }
        switch self {
        case .left: x -= step
        case .right: x += step
        case .down: y += step
        case .up: y -= step
        }
        return CGPoint(x: min(max(0, x), pixelSize.width) / sx,
                       y: min(max(0, y), pixelSize.height) / sy)
    }
}

private final class CapturePanel: NSPanel {
    weak var canvas: CaptureCanvas?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        // These panels contain a single control. Route Tab to its selection
        // commands before AppKit tries to advance the ordinary key-view loop.
        if event.type == .keyDown, event.keyCode == 48, let canvas,
           event.modifierFlags.intersection([.control, .command]).isEmpty {
            canvas.keyDown(with: event)
        } else {
            super.sendEvent(event)
        }
    }
}

@MainActor
final class CapturePicker: NSObject {
    private let appFocus = CaptureAppFocus()
    private var panels: [CapturePanel] = []
    private var continuation: CheckedContinuation<CaptureChoice, Error>?
    private var restoreFocusOnAccept = true

    func choose(_ mode: CapturePickerMode, frames: [CaptureDisplayImage],
                restoreFocusOnAccept: Bool = true) async throws -> CaptureChoice {
        try Task.checkCancellation()
        self.restoreFocusOnAccept = restoreFocusOnAccept
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let pointer = NSEvent.mouseLocation
            // The caller has already frozen every display, including open menus.
            appFocus.take()
            var keyPanel: CapturePanel?
            for frame in frames {
                let panel = CapturePanel(contentRect: frame.screen.frame, styleMask: [.borderless],
                                         backing: .buffered, defer: false)
                panel.isFloatingPanel = true
                panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 1)
                panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
                panel.hidesOnDeactivate = false
                panel.acceptsMouseMovedEvents = true
                panel.isReleasedWhenClosed = false
                panel.hasShadow = false
                panel.isOpaque = true
                panel.backgroundColor = .black
                panel.setFrame(frame.screen.frame, display: false)

                let bounds = CGRect(origin: .zero, size: frame.screen.frame.size)
                let root = NSView(frame: bounds)
                let backdrop = NSImageView(frame: bounds)
                backdrop.image = NSImage(cgImage: frame.image, size: bounds.size)
                backdrop.imageScaling = .scaleAxesIndependently
                root.addSubview(backdrop)
                let canvas = CaptureCanvas(snapshot: frame, mode: mode, picker: self)
                root.addSubview(canvas)
                panel.canvas = canvas
                panel.contentView = root
                panel.makeFirstResponder(canvas)
                panels.append(panel)
                panel.orderFrontRegardless()
                if frame.screen.frame.contains(pointer) {
                    keyPanel = panel
                    let point = panel.convertPoint(fromScreen: pointer)
                    canvas.movePointer(to: canvas.convert(point, from: nil))
                }
            }
            let first = keyPanel ?? panels.first
            first?.makeKeyAndOrderFront(nil)
            first?.makeFirstResponder(first?.canvas)
            first?.canvas?.focusSelection()
            NotificationCenter.default.addObserver(self, selector: #selector(displayChanged),
                        name: NSApplication.didChangeScreenParametersNotification, object: nil)
        }
    }

    @objc private func displayChanged() { cancel() }

    fileprivate func switchDisplay(from current: NSWindow?, backwards: Bool) {
        guard let index = panels.firstIndex(where: { $0 === current }), panels.count > 1 else { return }
        panels[index].canvas?.leaveSelection()
        let next = panels[(index + (backwards ? -1 : 1) + panels.count) % panels.count]
        next.makeKeyAndOrderFront(nil)
        next.makeFirstResponder(next.canvas)
        next.canvas?.focusSelection()
    }

    func cancel() { finish(.failure(CancellationError())) }

    func accept(_ choice: CaptureChoice) { finish(.success(choice)) }

    private func finish(_ result: Result<CaptureChoice, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        NotificationCenter.default.removeObserver(self)
        for panel in panels {
            panel.orderOut(nil)
            panel.close()
        }
        panels.removeAll()
        if case .success = result, !restoreFocusOnAccept {
            appFocus.forget()
        } else {
            appFocus.restore()
        }
        continuation.resume(with: result)
    }
}

@MainActor
private final class CaptureCanvas: NSView {
    private let snapshot: CaptureDisplayImage
    private let mode: CapturePickerMode
    private weak var picker: CapturePicker?
    private var pointer: CGPoint?
    private var anchor: CGPoint?
    private var selection: CGRect?
    private var hoverWindow: SCWindow?
    private var tracking: NSTrackingArea?
    private var pendingSpeech: Task<Void, Never>?
    private var usingKeyboard = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(snapshot: CaptureDisplayImage, mode: CapturePickerMode, picker: CapturePicker) {
        self.snapshot = snapshot
        self.mode = mode
        self.picker = picker
        super.init(frame: CGRect(origin: .zero, size: snapshot.screen.frame.size))
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        switch mode {
        case .area: setAccessibilityLabel("Capture area")
        case .window: setAccessibilityLabel("Capture window")
        }
        setAccessibilityHelp(keyboardHelp)
    }

    required init?(coder: NSCoder) { nil }

    private var keyboardHelp: String {
        switch mode {
        case .area(let preset):
            let action: String
            switch preset {
            case .fixed(let w, let h): action = "The area is \(w) by \(h) pixels. Press Return to capture."
            case .aspect(let w, let h): action = "The aspect ratio is \(w) to \(h). Press Return to set the first corner, then Return to capture."
            case .free: action = "Press Return to set the first corner, then Return to capture."
            }
            return "Arrow keys move one pixel. Hold Shift to move ten. \(action) Tab switches displays. Escape cancels."
        case .window:
            return "Tab selects the next window. Shift Tab selects the previous window. Option Tab switches displays. Return captures. Escape cancels."
        }
    }

    private var currentWindowName: String {
        guard let window = hoverWindow else { return "No window selected" }
        let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let app = window.owningApplication
        let owner = [app?.applicationName, app?.bundleIdentifier].compactMap { $0 }.first { !$0.isEmpty }
        return [title.isEmpty ? "Untitled window" : title, owner].compactMap { $0 }.joined(separator: " — ")
    }

    private var spokenSelection: String {
        switch mode {
        case .window: return currentWindowName
        case .area(let preset):
            if let selection {
                let x = Int((selection.minX * sx).rounded()), y = Int((selection.minY * sy).rounded())
                let w = Int((selection.width * sx).rounded()), h = Int((selection.height * sy).rounded())
                let size = "Top left X \(x), Y \(y). Width \(w), height \(h) pixels."
                return selection.isEmpty ? "\(size) Move to the opposite corner." : size
            }
            if case .fixed(let w, let h) = preset {
                return "The \(w) by \(h) pixel area exceeds this display."
            }
            guard let p = pointer else { return "Choose the first corner." }
            let position = "X \(Int((p.x * sx).rounded())), Y \(Int((p.y * sy).rounded()))."
            return anchor == nil ? position : "\(position) Move to the opposite corner."
        }
    }

    override func accessibilityValue() -> Any? { spokenSelection }

    func focusSelection() {
        if pointer == nil { movePointer(to: CGPoint(x: bounds.midX, y: bounds.midY)) }
        NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
        reportSelection(prefix: "\(snapshot.screen.localizedName). \(keyboardHelp)")
    }

    func leaveSelection() {
        pendingSpeech?.cancel()
        pointer = nil
        anchor = nil
        selection = nil
        hoverWindow = nil
        needsDisplay = true
    }

    private func reportSelection(prefix: String? = nil, coalesce: Bool = false) {
        NSAccessibility.post(element: self, notification: .valueChanged)
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        pendingSpeech?.cancel()
        let message = [prefix, spokenSelection].compactMap { $0 }.joined(separator: " ")
        pendingSpeech = Task { @MainActor [weak self] in
            // Read the final position after a held key or mouse drag settles.
            if coalesce { try? await Task.sleep(for: .milliseconds(160)) }
            guard !Task.isCancelled, self?.window?.isKeyWindow == true else { return }
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseMoved,
                                                         .mouseEnteredAndExited, .enabledDuringMouseDrag],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        switch mode {
        case .area: addCursorRect(bounds, cursor: .crosshair)
        case .window: addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: min(max(0, p.x), bounds.width), y: min(max(0, p.y), bounds.height))
    }

    private var sx: CGFloat { CGFloat(snapshot.image.width) / bounds.width }
    private var sy: CGFloat { CGFloat(snapshot.image.height) / bounds.height }

    func movePointer(to point: CGPoint, shift: Bool = false) {
        pointer = point
        switch mode {
        case .area(let preset):
            selection = region(for: preset, at: point, shift: shift)
        case .window(let windows):
            let display = snapshot.display.frame
            let global = CGPoint(x: display.minX + point.x * display.width / bounds.width,
                                 y: display.minY + point.y * display.height / bounds.height)
            hoverWindow = windows.first { $0.frame.contains(global) }
        }
        needsDisplay = true
    }

    // Snap both ends to the backing pixel grid before converting back to points.
    private func region(for preset: CaptureAreaPreset, at point: CGPoint, shift: Bool) -> CGRect? {
        let end = CGPoint(x: (point.x * sx).rounded(), y: (point.y * sy).rounded())
        let full = CGSize(width: snapshot.image.width, height: snapshot.image.height)
        let pixels: CGRect
        if case let .fixed(width, height) = preset {
            let w = CGFloat(width), h = CGFloat(height)
            guard width > 0, height > 0, w <= full.width, h <= full.height else { return nil }
            let x = min(max(0, (end.x - w / 2).rounded()), full.width - w)
            let y = min(max(0, (end.y - h / 2).rounded()), full.height - h)
            pixels = CGRect(x: x, y: y, width: w, height: h)
        } else {
            guard let anchor else { return nil }
            let start = CGPoint(x: (anchor.x * sx).rounded(), y: (anchor.y * sy).rounded())
            let dx = end.x - start.x, dy = end.y - start.y
            var w = abs(dx), h = abs(dy)
            let ratio: CGFloat?
            if case let .aspect(width, height) = preset, width > 0 && height > 0 {
                ratio = CGFloat(width) / CGFloat(height)
            } else {
                ratio = shift ? 1 : nil
            }
            if let ratio {
                let limitX = dx < 0 ? start.x : full.width - start.x
                let limitY = dy < 0 ? start.y : full.height - start.y
                w = min(max(w, h * ratio), min(limitX, limitY * ratio))
                h = (w / ratio).rounded()
                w = w.rounded()
            }
            pixels = CGRect(x: dx < 0 ? start.x - w : start.x, y: dy < 0 ? start.y - h : start.y,
                            width: w, height: h)
        }
        return CGRect(x: pixels.minX / sx, y: pixels.minY / sy, width: pixels.width / sx, height: pixels.height / sy)
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        usingKeyboard = false
        movePointer(to: point(event), shift: event.modifierFlags.contains(.shift))
        if window?.isKeyWindow == true, NSWorkspace.shared.isVoiceOverEnabled { reportSelection(coalesce: true) }
    }
    override func mouseExited(with event: NSEvent) {
        guard anchor == nil else { return }
        pointer = nil
        selection = nil
        hoverWindow = nil
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        anchor = point(event)
        mouseMoved(with: event)
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseUp(with event: NSEvent) {
        guard anchor != nil else { return }
        mouseMoved(with: event)
        anchor = nil
        switch mode {
        case .area:
            acceptArea()
        case .window:
            if let hoverWindow { picker?.accept(.window(hoverWindow)) }
        }
    }
    override func rightMouseDown(with event: NSEvent) { picker?.cancel() }
    override func cancelOperation(_ sender: Any?) { picker?.cancel() }

    @discardableResult
    private func acceptArea() -> Bool {
        guard let selection, (selection.width * sx).rounded() >= 1, (selection.height * sy).rounded() >= 1 else { return false }
        picker?.accept(.area(snapshot, snapshot.displayRect(fromView: selection)))
        return true
    }

    private func handleAreaKey(_ event: NSEvent, preset: CaptureAreaPreset) -> Bool {
        let shifted = event.modifierFlags.contains(.shift)
        let p = pointer ?? CGPoint(x: bounds.midX, y: bounds.midY)
        if let arrow = CaptureArrow(rawValue: event.keyCode) {
            usingKeyboard = true
            let fixedArea: CGRect?
            if case .fixed = preset { fixedArea = selection } else { fixedArea = nil }
            let pixels = CGSize(width: snapshot.image.width, height: snapshot.image.height)
            // Shift on a key means a larger step. The square constraint only
            // applies when dragging the mouse.
            movePointer(to: arrow.move(p, coarse: shifted, viewSize: bounds.size, pixelSize: pixels, fixedArea: fixedArea))
            reportSelection(coalesce: true)
            return true
        }
        switch event.keyCode {
        case 48:
            picker?.switchDisplay(from: window, backwards: shifted)
        case 36, 76:
            guard !event.isARepeat else { return true }
            usingKeyboard = true
            if case .fixed = preset {
                movePointer(to: p)
                if !acceptArea() { reportSelection() }
            } else if anchor == nil {
                anchor = p
                movePointer(to: p)
                reportSelection(prefix: "First corner set.")
            } else if !acceptArea() {
                reportSelection(prefix: "The area needs a width and a height.")
            }
        default: return false
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { picker?.cancel(); return }
        guard event.modifierFlags.intersection([.command, .control]).isEmpty else { super.keyDown(with: event); return }
        if event.keyCode == 48 && event.modifierFlags.contains(.option) {
            picker?.switchDisplay(from: window, backwards: event.modifierFlags.contains(.shift))
            return
        }
        if case .area(let preset) = mode, handleAreaKey(event, preset: preset) { return }
        if case .window(let windows) = mode {
            switch event.keyCode {
            case 36, 76:
                if let hoverWindow { picker?.accept(.window(hoverWindow)) }
                return
            case 48:
                let visible = windows.filter { $0.frame.intersects(snapshot.display.frame) }
                guard !visible.isEmpty else { reportSelection(); return }
                let backwards = event.modifierFlags.contains(.shift)
                let index = visible.firstIndex { $0.windowID == hoverWindow?.windowID } ?? (backwards ? 0 : -1)
                hoverWindow = visible[(index + (backwards ? -1 : 1) + visible.count) % visible.count]
                needsDisplay = true
                reportSelection(coalesce: event.isARepeat)
                return
            default: break
            }
        }
        super.keyDown(with: event)
    }

    private var highlightedRect: CGRect? {
        switch mode {
        case .area: return selection
        case .window:
            guard let window = hoverWindow else { return nil }
            let display = snapshot.display.frame
            return window.frame.offsetBy(dx: -display.minX, dy: -display.minY)
                .applying(CGAffineTransform(scaleX: bounds.width / display.width,
                                            y: bounds.height / display.height)).intersection(bounds)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let highlight = highlightedRect
        let mask = NSBezierPath(rect: bounds)
        if let highlight, !highlight.isEmpty { mask.appendRect(highlight) }
        mask.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.43).setFill()
        mask.fill()
        if let highlight, !highlight.isEmpty {
            let outline = NSBezierPath(rect: highlight)
            NSColor.white.setStroke()
            outline.lineWidth = 1
            outline.stroke()
        }
        guard let pointer else { return }
        let instruction: String
        switch mode {
        case .area(let preset):
            drawCrosshair(at: pointer)
            drawMagnifier(at: pointer)
            if case .fixed(let w, let h) = preset {
                instruction = selection == nil ? "\(w) × \(h) px exceeds this display  ·  Esc to cancel"
                                               : "\(w) × \(h) px  ·  Click or press Return to capture  ·  Esc to cancel"
            } else if usingKeyboard {
                let action = anchor == nil ? "Return sets first corner" : "Return captures"
                instruction = "Arrows move  ·  Shift for 10 px  ·  \(action)  ·  Esc to cancel"
            } else if case .aspect(let w, let h) = preset {
                instruction = "\(w)∶\(h) area  ·  Drag, or use arrows and Return  ·  Esc to cancel"
            } else {
                instruction = "Drag (Shift for square), or use arrows and Return  ·  Esc to cancel"
            }
        case .window:
            if hoverWindow != nil {
                instruction = "\(currentWindowName)  ·  Tab to cycle  ·  Click or Return to capture"
            } else {
                instruction = "Click a window  ·  Tab to cycle  ·  Esc to cancel"
            }
        }
        // Keep the hint away from a selection along the bottom edge.
        let y = pointer.y > bounds.height - 90 ? 25 : bounds.height - 53
        drawBadge(instruction, center: CGPoint(x: bounds.midX, y: y), monospaced: false)
    }

    private func drawCrosshair(at point: CGPoint) {
        let cross = NSBezierPath()
        cross.move(to: CGPoint(x: 0, y: point.y))
        cross.line(to: CGPoint(x: bounds.maxX, y: point.y))
        cross.move(to: CGPoint(x: point.x, y: 0))
        cross.line(to: CGPoint(x: point.x, y: bounds.maxY))
        cross.lineWidth = 0.7
        NSColor.white.withAlphaComponent(0.65).setStroke()
        cross.stroke()
    }

    private func drawMagnifier(at point: CGPoint) {
        let diameter: CGFloat = 86, gap: CGFloat = 18
        let left = point.x + diameter + gap <= bounds.width ? point.x + gap : point.x - diameter - gap
        let top = point.y + diameter + 42 <= bounds.height ? point.y + gap : point.y - diameter - 37
        let lens = CGRect(x: max(0, left), y: max(0, top), width: diameter, height: diameter)
        let border = NSBezierPath(ovalIn: lens)
        let px = min(snapshot.image.width - 1, max(0, Int(floor(point.x * sx))))
        let py = min(snapshot.image.height - 1, max(0, Int(floor(point.y * sy))))
        let side: CGFloat = 15
        let sample = CGRect(x: CGFloat(px) - 7, y: CGFloat(py) - 7, width: side, height: side)
        let valid = sample.intersection(CGRect(x: 0, y: 0, width: snapshot.image.width, height: snapshot.image.height))
        NSGraphicsContext.saveGraphicsState()
        border.addClip()
        NSColor.black.setFill()
        lens.fill()
        if !valid.isEmpty, let crop = snapshot.image.cropping(to: valid) {
            let zoom = diameter / side
            let dest = CGRect(x: lens.minX + (valid.minX - sample.minX) * zoom,
                              y: lens.minY + (valid.minY - sample.minY) * zoom,
                              width: valid.width * zoom, height: valid.height * zoom)
            NSGraphicsContext.current?.imageInterpolation = .none
            NSImage(cgImage: crop, size: valid.size).draw(in: dest, from: .zero, operation: .copy,
                                                          fraction: 1, respectFlipped: true, hints: nil)
            let marker = NSBezierPath(rect: CGRect(x: lens.midX - zoom / 2, y: lens.midY - zoom / 2,
                                                    width: zoom, height: zoom))
            NSColor.black.setStroke(); marker.lineWidth = 2; marker.stroke()
            NSColor.white.setStroke(); marker.lineWidth = 0.8; marker.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.setStroke()
        border.lineWidth = 1.5
        border.stroke()
        let label: String
        if let selection, !selection.isEmpty {
            label = "\(Int((selection.width * sx).rounded())) × \(Int((selection.height * sy).rounded())) px"
        } else {
            label = "\(px), \(py)"
        }
        drawBadge(label, center: CGPoint(x: lens.midX, y: lens.maxY + 13), monospaced: true)
    }

    private func drawBadge(_ text: String, center: CGPoint, monospaced: Bool) {
        let font = monospaced ? NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
                              : NSFont.systemFont(ofSize: 13, weight: .medium)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white,
                                                         .paragraphStyle: paragraph]
        let string = text as NSString
        let measured = string.size(withAttributes: attributes)
        let w = min(max(1, bounds.width - 8), ceil(measured.width) + 20)
        let h = ceil(measured.height) + (monospaced ? 6 : 12)
        let x = min(max(4, center.x - w / 2), bounds.width - w - 4)
        let y = min(max(4, center.y - h / 2), bounds.height - h - 4)
        let badge = CGRect(x: x, y: y, width: w, height: h)
        NSColor(white: 0.09, alpha: 0.94).setFill()
        NSBezierPath(roundedRect: badge, xRadius: h / 2, yRadius: h / 2).fill()
        string.draw(in: badge.insetBy(dx: 9, dy: (h - ceil(measured.height)) / 2), withAttributes: attributes)
    }
}
