import AppKit
import SwiftUI

@MainActor
final class CaptureBarController: NSWindowController, NSPopoverDelegate {
    private let appFocus = CaptureAppFocus()
    var frontWindow: (() -> FrontWindowTarget?)?
    private(set) var windowTarget: FrontWindowTarget?
    private let action: (String) -> Void
    private var sizing: NSPopover?
    private var menuOpen = false
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var deactivateObserver: NSObjectProtocol?
    var ignoredClickWindow: (() -> NSWindow?)?

    init(activities: CaptureActivities = CaptureActivities(), action: @escaping (String) -> Void) {
        self.action = action
        let panel = CaptureToolPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "All-in-One Capture"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.onHide = { [weak self] returnToPreviousApp in
            self?.windowTarget = nil
            self?.stopOutsideClickMonitoring()
            self?.sizing?.close()
            if returnToPreviousApp { self?.appFocus.restore() }
            else { self?.appFocus.forget() }
        }
        let view = NSHostingView(rootView: CaptureBar(activities: activities) { [weak self] id, button in
            if id == "more" { self?.showMore(from: button) } else { self?.action(id) }
        })
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver) }
    }

    func present(toggle: Bool = true) {
        guard let panel = window as? CaptureToolPanel,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        if toggle && panel.isVisible { dismiss(); return }
        if !panel.isVisible { windowTarget = frontWindow?() }
        let frame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: max(frame.minX, frame.midX - panel.frame.width / 2),
                                     y: frame.minY + min(frame.height * 0.12, 88)))
        appFocus.take()
        panel.makeKeyAndOrderFront(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.focusFirst()
        startOutsideClickMonitoring()
    }

    /// Escape, Hide, or a still capture should return to the app the user was using.
    func dismiss() { (window as? CaptureToolPanel)?.dismissToPreviousApp() }

    /// A new Framebar window owns focus immediately. Never activate an external app here.
    func hideForFramebarWindow() { window?.orderOut(nil) }

    func shouldDismissForLocalClick(in clickedWindow: NSWindow?) -> Bool {
        guard !menuOpen, let panel = window, panel.isVisible else { return false }
        if clickedWindow === panel { return false }
        if let popoverWindow = sizing?.contentViewController?.view.window, clickedWindow === popoverWindow { return false }
        if let ignored = ignoredClickWindow?(), clickedWindow === ignored { return false }
        return true
    }

    private func startOutsideClickMonitoring() {
        stopOutsideClickMonitoring()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                if self?.shouldDismissForLocalClick(in: event.window) == true {
                    self?.window?.orderOut(nil)
                }
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.menuOpen, self.window?.isVisible == true else { return }
                self.window?.orderOut(nil)
            }
        }
        deactivateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.menuOpen, self.window?.isVisible == true else { return }
                self.window?.orderOut(nil)
            }
        }
    }

    private func stopOutsideClickMonitoring() {
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor); self.localClickMonitor = nil }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor); self.globalClickMonitor = nil }
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver); self.deactivateObserver = nil }
    }

    private func showMore(from button: CaptureBarButton) {
        let menu = NSMenu(title: "More capture tools")
        func item(_ title: String, _ id: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            return item
        }
        menu.addItem(item("Scrolling capture…", "scroll"))
        menu.addItem(item("Copy text or QR code", "ocrArea"))
        menu.addItem(item("Capture last area", "lastArea"))
        let delay = NSMenuItem(title: "Capture after a delay", action: nil, keyEquivalent: "")
        let times = NSMenu(title: delay.title)
        for seconds in [3, 5, 10] { times.addItem(item("\(seconds) seconds", "timer\(seconds)")) }
        delay.submenu = times
        menu.addItem(delay)
        menu.addItem(item("Area size…", "size"))
        menu.addItem(.separator())
        for (title, id) in [("Capture history…", "history"), ("Open file…", "openFile"), ("Capture Studio…", "studio"),
                            ("Settings…", "settings"), ("Shared links…", "links")] { menu.addItem(item(title, id)) }
        menu.addItem(.separator())
        menu.addItem(item("Hide capture bar", "hideBar"))
        menu.addItem(item("Quit Framebar", "quit"))
        menuOpen = true
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.minY), in: button)
        menuOpen = false
        if !NSApp.isActive && window?.isVisible == true { window?.orderOut(nil) }
    }

    @objc private func menuAction(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String else { return }
        guard id == "size" else { action(id); return }
        // Let native menu tracking finish before assigning the popover its focus.
        DispatchQueue.main.async { [weak self] in self?.showSize() }
    }

    private func showSize() {
        guard let panel = window as? CaptureToolPanel, panel.isVisible, let anchor = panel.buttons.last else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let host = NSHostingController(rootView: CaptureSizeSettings { [weak popover] in popover?.close() })
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host
        popover.contentSize = host.view.fittingSize
        sizing = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        sizing = nil
        guard let panel = window as? CaptureToolPanel, panel.isVisible, NSApp.isActive, let more = panel.buttons.last else { return }
        panel.makeFirstResponder(more)
    }
}

private final class CaptureToolPanel: NSPanel {
    var onHide: ((Bool) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var buttons: [CaptureBarButton] {
        func find(_ view: NSView) -> [CaptureBarButton] {
            if let button = view as? CaptureBarButton { return [button] }
            return view.subviews.flatMap(find)
        }
        return (contentView.map(find) ?? []).sorted { $0.tag < $1.tag }
    }

    func focusFirst() {
        guard let first = buttons.first else { return }
        makeFirstResponder(first)
        NSAccessibility.post(element: first, notification: .focusedUIElementChanged)
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown, event.modifierFlags.intersection([.control, .command, .option]).isEmpty else {
            super.sendEvent(event); return
        }
        if event.keyCode == 53 { cancelOperation(nil); return }
        if !event.modifierFlags.contains(.shift), let text = event.charactersIgnoringModifiers,
           text.utf8.count == 1, let digit = Int(text), (1...5).contains(digit) {
            if isVisible, !event.isARepeat, let button = buttons.first(where: { $0.tag == digit - 1 }), button.isEnabled {
                button.performClick(nil)
            }
            return
        }
        let controls = buttons.filter(\.isEnabled)
        guard !controls.isEmpty else { super.sendEvent(event); return }
        let index = controls.firstIndex { $0 === firstResponder } ?? 0
        switch event.keyCode {
        case 48, 123, 124:
            let back = event.keyCode == 123 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
            let next = controls[(index + (back ? -1 : 1) + controls.count) % controls.count]
            makeFirstResponder(next)
            NSAccessibility.post(element: next, notification: .focusedUIElementChanged)
        case 36, 49, 76:
            if !event.isARepeat, let focused = firstResponder as? CaptureBarButton, focused.isEnabled {
                focused.performClick(nil)
            }
        default: super.sendEvent(event)
        }
    }

    override func cancelOperation(_ sender: Any?) { dismissToPreviousApp() }
    override func performClose(_ sender: Any?) { dismissToPreviousApp() }
    func dismissToPreviousApp() { hide(nil, returnToPreviousApp: true) }
    override func orderOut(_ sender: Any?) {
        // This is also used by AppKit and external callers. An ordinary orderOut
        // must never queue an activation that steals focus from the next window.
        hide(sender, returnToPreviousApp: false)
    }
    private func hide(_ sender: Any?, returnToPreviousApp: Bool) {
        let wasVisible = isVisible
        super.orderOut(sender)
        if wasVisible { onHide?(returnToPreviousApp) }
    }
}

private final class CaptureBarButton: NSButton {
    var handler: ((CaptureBarButton) -> Void)?
    private var hovering = false
    private var tracking: NSTrackingArea?
    private let icon = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    override var acceptsFirstResponder: Bool { true }

    init(index: Int) {
        super.init(frame: CGRect(x: 0, y: 0, width: 65, height: 49))
        tag = index
        isBordered = false
        self.title = ""
        wantsLayer = true
        layer?.cornerRadius = 8
        target = self
        action = #selector(chosen)
        icon.contentTintColor = .white
        icon.imageScaling = .scaleProportionallyDown
        caption.font = .systemFont(ofSize: 13)
        caption.textColor = NSColor.white.withAlphaComponent(0.85)
        caption.alignment = .center
        let shortcut = NSTextField(labelWithString: String(index + 1))
        shortcut.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        shortcut.textColor = .secondaryLabelColor
        for view in [icon, caption, shortcut] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: centerXAnchor), icon.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            icon.widthAnchor.constraint(equalToConstant: 25), icon.heightAnchor.constraint(equalToConstant: 22),
            caption.centerXAnchor.constraint(equalTo: centerXAnchor), caption.topAnchor.constraint(equalTo: icon.bottomAnchor, constant: 3),
            shortcut.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            shortcut.topAnchor.constraint(equalTo: topAnchor, constant: 3)
        ])
    }

    required init?(coder: NSCoder) { nil }
    func configure(title: String, symbol: String, help: String?, enabled: Bool) {
        caption.stringValue = title
        let configuration = NSImage.SymbolConfiguration(pointSize: 19, weight: .medium)
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
        let label = title == "More" ? "More capture tools" : title
        setAccessibilityLabel(label)
        setAccessibilityRole(title == "More" ? .menuButton : .button)
        let hint = enabled ? [help, "Press \(tag + 1) for \(label)."].compactMap { $0 }.joined(separator: " ") : help
        setAccessibilityHelp(hint)
        toolTip = hint
        isEnabled = enabled
        alphaValue = enabled ? 1 : 0.55
    }
    @objc private func chosen() { handler?(self) }
    override func accessibilityPerformShowMenu() -> Bool {
        guard tag == 4 else { return false }
        performClick(nil)
        return true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; needsDisplay = true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override func draw(_ dirtyRect: NSRect) {
        if hovering || isHighlighted {
            NSColor.white.withAlphaComponent(isHighlighted ? 0.20 : 0.12).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        }
        if window?.firstResponder === self, window?.isKeyWindow == true {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 7, yRadius: 7)
            path.lineWidth = 2
            path.stroke()
        }
    }
}

private struct BarControl: NSViewRepresentable {
    let title: String
    let symbol: String
    let index: Int
    var enabled = true
    var help: String?
    let perform: (CaptureBarButton) -> Void
    func makeNSView(context: Context) -> CaptureBarButton { CaptureBarButton(index: index) }
    func updateNSView(_ button: CaptureBarButton, context: Context) {
        button.handler = perform
        button.configure(title: title, symbol: symbol, help: help, enabled: enabled)
    }
}

private struct CaptureBar: View {
    @ObservedObject var activities: CaptureActivities
    let perform: (String, CaptureBarButton) -> Void
    var body: some View {
        let recording = activities.recording.control
        let modes = [("screen", "Fullscreen", "display"), ("window", "Window", "macwindow"),
                     ("area", "Area", "viewfinder"), (recording.action ?? "", recording.title, recording.symbol),
                     ("more", "More", "ellipsis")]
        HStack(spacing: 3) {
            ForEach(modes.indices, id: \.self) { index in
                let (id, title, symbol) = modes[index]
                if id == "more" { Divider().frame(height: 31).padding(.horizontal, 3) }
                BarControl(title: title, symbol: symbol, index: index, enabled: !id.isEmpty,
                           help: index == 3 ? recording.help : nil) { perform(id, $0) }
                    .frame(width: 65, height: 49)
            }
        }
        .padding(.horizontal, 7).frame(height: 58)
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 14))
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(white: 0.13)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.17)).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
        .padding(.horizontal, 9).padding(.vertical, 8).fixedSize()
    }
}

private struct CaptureSizeSettings: View {
    let close: () -> Void
    @AppStorage("areaPreset") private var preset = "free"
    @AppStorage("areaWidth") private var width = 1280
    @AppStorage("areaHeight") private var height = 720
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Area size", selection: $preset) {
                Text("Free selection").tag("free")
                Text("Fixed dimensions").tag("fixed")
                Text("Lock aspect ratio").tag("aspect")
            }
            if preset != "free" {
                HStack {
                    DimensionField(title: "Width", value: $width)
                    Text(preset == "aspect" ? "∶" : "×").foregroundStyle(.secondary)
                    DimensionField(title: "Height", value: $height)
                }.textFieldStyle(.roundedBorder).monospacedDigit()
            }
            HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction) }
        }.padding(16).frame(width: 250).onExitCommand(perform: close)
    }
}
