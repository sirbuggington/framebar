import AppKit

enum OverlayPinGeometry {
    static let minimumCanvas = CGSize(width: 90, height: 48)

    static func initialFrame(pixels: CGSize, visible: CGRect, backingScale: CGFloat, index: Int) -> CGRect {
        let scale = min(1 / max(1, backingScale), max(120, visible.width * 0.4) / pixels.width,
                        max(120, visible.height * 0.48) / pixels.height)
        let width = min(visible.width, max(minimumCanvas.width, pixels.width * scale))
        let height = min(visible.height, max(minimumCanvas.height, pixels.height * scale))
        let offset = CGFloat(index % 6) * 18
        return CGRect(x: min(visible.maxX - width, visible.midX - width / 2 + offset),
                      y: max(visible.minY, visible.midY - height / 2 - offset), width: width, height: height)
    }

    static func resizedFrame(from start: CGRect, factor: CGFloat, aspect: CGFloat, maximum: CGSize) -> CGRect {
        let imageWidth = min(start.width, start.height * aspect)
        let fitted = min(max(1, imageWidth * factor), maximum.width, maximum.height * aspect)
        let width = min(maximum.width, max(minimumCanvas.width, fitted))
        let height = min(maximum.height, max(minimumCanvas.height, fitted / aspect))
        return CGRect(x: start.minX, y: start.maxY - height, width: width, height: height)
    }
}

@MainActor
final class OverlayPinPanel: NSPanel {
    var onClose: (() -> Void)?
    private let imageAspect: CGFloat
    private var locked = false
    override var canBecomeKey: Bool { !locked }
    override var canBecomeMain: Bool { false }

    init(image: NSImage, pixels: CGSize, title: String, screen: NSScreen, index: Int) {
        imageAspect = pixels.width / pixels.height
        let frame = OverlayPinGeometry.initialFrame(pixels: pixels, visible: screen.visibleFrame,
                                                    backingScale: screen.backingScaleFactor, index: index)
        super.init(contentRect: frame, styleMask: [.borderless, .closable, .resizable, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        self.title = title
        configureForOverlay()
        becomesKeyOnlyIfNeeded = false
        minSize = OverlayPinGeometry.minimumCanvas
        if abs(frame.width / frame.height - imageAspect) < 0.00001 {
            contentAspectRatio = pixels
        }
        let view = OverlayPinView(image: image, pixels: pixels, title: title)
        contentView = view
        initialFirstResponder = view
        NotificationCenter.default.addObserver(self, selector: #selector(keepControlsVisible),
            name: NSWindow.didEndLiveResizeNotification, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(keepControlsVisible),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func setLocked(_ value: Bool) {
        locked = value
        (contentView as? OverlayPinView)?.updateControls(locked: value)
        ignoresMouseEvents = value
        if value, isKeyWindow, isVisible {
            orderOut(nil)
            orderFrontRegardless()
        }
    }

    func resize(by factor: CGFloat, from start: CGRect) {
        guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
        let resized = OverlayPinGeometry.resizedFrame(from: start, factor: factor, aspect: imageAspect, maximum: visible.size)
        setFrame(resized, display: true)
        move(to: resized.origin)
    }

    func scale(by factor: CGFloat) {
        resize(by: factor, from: frame)
    }

    func move(to origin: CGPoint) {
        // The controls sit in the upper trailing corner. Keep them reachable
        // when the image itself extends over a screen edge or display seam.
        guard let view = contentView as? OverlayPinView else { return }
        let controls = view.controlsRect.offsetBy(dx: origin.x, dy: origin.y)
        let screens = NSScreen.screens.map(\.visibleFrame)
        let corners = [CGPoint(x: controls.minX, y: controls.minY), CGPoint(x: controls.maxX, y: controls.minY),
                       CGPoint(x: controls.minX, y: controls.maxY), CGPoint(x: controls.maxX, y: controls.maxY)]
        if corners.allSatisfy({ point in screens.contains { $0.contains(point) } }) {
            setFrameOrigin(origin)
            return
        }
        let corrections = screens.map { screen in
            CGPoint(x: max(screen.minX - controls.minX, min(0, screen.maxX - controls.maxX)),
                    y: max(screen.minY - controls.minY, min(0, screen.maxY - controls.maxY)))
        }
        if let nearest = corrections.min(by: { hypot($0.x, $0.y) < hypot($1.x, $1.y) }) {
            setFrameOrigin(CGPoint(x: origin.x + nearest.x, y: origin.y + nearest.y))
        }
    }

    @objc private func keepControlsVisible() { move(to: frame.origin) }

    override func performClose(_ sender: Any?) { close() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if !locked, event.type == .keyDown, modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func close() {
        onClose?()
        onClose = nil
        super.close()
    }

    override func keyDown(with event: NSEvent) {
        guard !locked else { return }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1
        var origin = frame.origin
        switch event.keyCode {
        case 123: origin.x -= step
        case 124: origin.x += step
        case 125: origin.y -= step
        case 126: origin.y += step
        case 53: close(); return
        default:
            switch event.charactersIgnoringModifiers {
            case "=", "+": scale(by: 1.15); return
            case "-": scale(by: 1 / 1.15); return
            default: super.keyDown(with: event); return
            }
        }
        move(to: origin)
    }
}

@MainActor
private final class OverlayPinView: NSView {
    private let image: NSImage
    private let pixels: CGSize
    private let toolbar = NSVisualEffectView()
    private var tracking: NSTrackingArea?
    private var controlsVisible = false
    private var dragStart: (mouse: CGPoint, frame: CGRect, resizing: Bool)?
    private var pin: OverlayPinPanel? { window as? OverlayPinPanel }
    override var acceptsFirstResponder: Bool { true }
    var controlsRect: CGRect {
        layoutSubtreeIfNeeded()
        return toolbar.frame
    }

    init(image: NSImage, pixels: CGSize, title: String) {
        self.image = image
        self.pixels = pixels
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Pinned " + title)
        setAccessibilityHelp("Drag to move. Drag the lower right corner to resize. Arrow keys move the pin. Open the options menu to change opacity or lock the pin.")
        toolbar.material = .popover
        toolbar.blendingMode = .withinWindow
        toolbar.state = .active
        toolbar.wantsLayer = true
        toolbar.layer?.cornerRadius = 7
        toolbar.layer?.masksToBounds = true
        toolbar.isHidden = true
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toolbar)
        let buttons = NSStackView(views: [
            makeButton("xmark", "Close pin", #selector(closePin)),
            makeButton("lock.open", "Lock and let clicks pass through", #selector(lockPin)),
            makeButton("ellipsis", "Pin options", #selector(showOptions(_:)))
        ])
        buttons.spacing = 0
        buttons.translatesAutoresizingMaskIntoConstraints = false
        toolbar.addSubview(buttons)
        NSLayoutConstraint.activate([
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            toolbar.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            buttons.leadingAnchor.constraint(equalTo: toolbar.leadingAnchor, constant: 2),
            buttons.trailingAnchor.constraint(equalTo: toolbar.trailingAnchor, constant: -2),
            buttons.topAnchor.constraint(equalTo: toolbar.topAnchor, constant: 1),
            buttons.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: -1)
        ])
    }

    required init?(coder: NSCoder) { nil }

    private func makeButton(_ symbol: String, _ label: String, _ selector: Selector) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage(),
                              target: self, action: selector)
        button.bezelStyle = .inline
        button.isBordered = false
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 23).isActive = true
        return button
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        var fit = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let minimum = OverlayPinGeometry.minimumCanvas
        if bounds.width <= minimum.width, bounds.height <= minimum.height {
            fit = min(fit, 1 / max(1, window?.backingScaleFactor ?? 1))
        }
        let size = CGSize(width: pixels.width * fit, height: pixels.height * fit)
        let target = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                            width: size.width, height: size.height)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1,
                   respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        guard controlsVisible else { return }
        let handle = NSBezierPath()
        for offset in [CGFloat(7), CGFloat(12)] {
            handle.move(to: CGPoint(x: bounds.maxX - offset, y: 3))
            handle.line(to: CGPoint(x: bounds.maxX - 3, y: offset))
        }
        NSColor.black.withAlphaComponent(0.65).setStroke()
        handle.lineWidth = 3
        handle.stroke()
        NSColor.white.setStroke()
        handle.lineWidth = 1
        handle.stroke()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { updateControls(locked: window?.ignoresMouseEvents == true) }
    override func mouseExited(with event: NSEvent) { showControls(false) }

    func updateControls(locked: Bool) {
        let inside = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        showControls(!locked && inside)
    }

    private func showControls(_ visible: Bool) {
        controlsVisible = visible
        toolbar.isHidden = !visible
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let pin else { return }
        pin.makeKey()
        pin.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        let resizing = point.x >= bounds.maxX - 18 && point.y <= bounds.minY + 18
        dragStart = (NSEvent.mouseLocation, pin.frame, resizing)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStart else { return }
        let dx = NSEvent.mouseLocation.x - start.mouse.x
        let dy = NSEvent.mouseLocation.y - start.mouse.y
        if start.resizing {
            let horizontal = dx / start.frame.width
            let vertical = -dy / start.frame.height
            pin?.resize(by: 1 + (abs(horizontal) >= abs(vertical) ? horizontal : vertical), from: start.frame)
        } else {
            pin?.move(to: CGPoint(x: start.frame.minX + dx, y: start.frame.minY + dy))
        }
    }

    override func mouseUp(with event: NSEvent) { dragStart = nil }

    override func menu(for event: NSEvent) -> NSMenu? { optionsMenu() }
    @objc private func showOptions(_ sender: NSButton) {
        optionsMenu().popUp(positioning: nil, at: NSPoint(x: sender.bounds.minX, y: sender.bounds.minY), in: sender)
    }
    @objc private func closePin() { pin?.close() }
    @objc private func lockPin() { pin?.setLocked(true) }
    @objc private func larger() { pin?.scale(by: 1.2) }
    @objc private func smaller() { pin?.scale(by: 1 / 1.2) }
    @objc private func selectOpacity(_ sender: NSMenuItem) { pin?.alphaValue = CGFloat(sender.tag) / 100 }

    private func optionsMenu() -> NSMenu {
        let menu = NSMenu(title: "Pin options")
        let opacity = NSMenu(title: "Opacity")
        for percent in [25, 50, 75, 100] {
            let item = opacity.addItem(withTitle: "\(percent)%", action: #selector(selectOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.tag = percent
            item.state = Int(((pin?.alphaValue ?? 1) * 100).rounded()) == percent ? .on : .off
        }
        menu.addItem(withTitle: "Opacity", action: nil, keyEquivalent: "").submenu = opacity
        for (label, selector) in [("Increase Size", #selector(larger)), ("Decrease Size", #selector(smaller)),
                                  ("Lock and Pass Clicks Through", #selector(lockPin)), ("Close Pin", #selector(closePin))] {
            menu.addItem(withTitle: label, action: selector, keyEquivalent: "").target = self
        }
        return menu
    }
}
