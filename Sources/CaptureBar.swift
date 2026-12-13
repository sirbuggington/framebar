import AppKit
import QuartzCore
import SwiftUI

enum MagneticSnapGenie {
    static let openDuration: CFTimeInterval = 0.265
    static let closeDuration: CFTimeInterval = 0.215
    static let travelPadding: CGFloat = 48
    static let sliceCount = 28
    static let keyframeSamples = 18

    struct SliceGeometry {
        let frame: CGRect
        let contentsRect: CGRect
    }

    static func progress(elapsed: CFTimeInterval, opening: Bool) -> Double {
        let duration = opening ? openDuration : closeDuration
        let t = max(0.0, min(1.0, elapsed / duration))
        if opening {
            let c = 1.0 - t
            return 1.0 - c * c * c * c
        } else {
            return 1.0 - t * t * t
        }
    }

    static func opacity(elapsed: CFTimeInterval, opening: Bool) -> Float {
        let duration = opening ? openDuration : closeDuration
        let t = max(0.0, min(1.0, elapsed / duration))
        if opening {
            return Float(smoothstep(0.0, 0.24, t))
        } else {
            return Float(1.0 - smoothstep(0.70, 1.0, t))
        }
    }

    static func slices(barSize: CGSize, progress p: Double) -> [SliceGeometry] {
        let clampedP = max(0.0, min(1.0, p))
        let w = barSize.width
        let h = barSize.height
        let restBottom = travelPadding
        let restTop = travelPadding + h
        let topY = restTop - CGFloat(lerp(34.0, 0.0, clampedP))
        let botY = restBottom - CGFloat(lerp(42.0, 0.0, pow(clampedP, 1.15)))
        let topScale = lerp(0.46, 1.0, clampedP)
        let botScale = lerp(0.14, 1.0, pow(clampedP, 1.25))
        var result: [SliceGeometry] = []
        result.reserveCapacity(sliceCount)
        var yEdges: [CGFloat] = []
        yEdges.reserveCapacity(sliceCount + 1)
        for i in 0...sliceCount {
            let v = CGFloat(i) / CGFloat(sliceCount)
            yEdges.append((lerp(topY, botY, v) * 2.0).rounded() / 2.0)
        }
        for i in 0..<sliceCount {
            let v0 = Double(i) / Double(sliceCount)
            let v1 = Double(i + 1) / Double(sliceCount)
            let vMid = (v0 + v1) * 0.5
            let s = 0.5 - 0.5 * cos(.pi * vMid)
            let widthScale = lerp(topScale, botScale, s)
            let sliceW = max(1.0, w * CGFloat(widthScale))
            let sliceX = (w - sliceW) * 0.5
            let sliceTopY = yEdges[i]
            let sliceBotY = yEdges[i + 1]
            let sliceH = max(0.5, sliceTopY - sliceBotY)
            let frame = CGRect(x: sliceX, y: sliceBotY, width: sliceW, height: sliceH)
            let contentsRect = CGRect(x: 0, y: 1.0 - v1, width: 1.0, height: v1 - v0)
            result.append(SliceGeometry(frame: frame, contentsRect: contentsRect))
        }
        return result
    }

    static func liveTransform(barSize: CGSize, progress p: Double) -> CATransform3D {
        let c = max(0.0, min(1.0, p))
        guard c < 1.0 else { return CATransform3DIdentity }
        let sx = CGFloat(lerp(0.46, 1.0, c))
        let sy = CGFloat(lerp(0.38, 1.0, pow(c, 1.12)))
        let dy = -CGFloat(lerp(42.0, 0.0, pow(c, 1.08)))
        let px = barSize.width * 0.5
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, px, dy, 0)
        t = CATransform3DScale(t, sx, sy, 1)
        t = CATransform3DTranslate(t, -px, 0, 0)
        return t
    }

    private static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
    private static func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }
    private static func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = max(0.0, min(1.0, (x - e0) / (e1 - e0)))
        return t * t * (3.0 - 2.0 * t)
    }
}

@MainActor
private final class CaptureBarStageView: NSView {
    let hostingView: NSView
    private let motionContainer = NSView()
    private var animating = false
    private var isOpening = true
    private var animationStartTime: CFTimeInterval = 0
    private var animationDuration: CFTimeInterval = MagneticSnapGenie.openDuration
    private var startProgress: Double = 0.0
    private var pendingCompletion: DispatchWorkItem?
    private var animationID: UInt64 = 0
    private var hoverTrackingArea: NSTrackingArea?

    init(hostingView: NSView, barSize: CGSize) {
        self.hostingView = hostingView
        let totalSize = CGSize(width: barSize.width, height: barSize.height + MagneticSnapGenie.travelPadding)
        super.init(frame: CGRect(origin: .zero, size: totalSize))
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        motionContainer.wantsLayer = true
        motionContainer.clipsToBounds = false
        motionContainer.layer?.masksToBounds = false
        motionContainer.layer?.actions = ["transform": NSNull(), "position": NSNull(), "bounds": NSNull()]
        motionContainer.frame = CGRect(x: 0, y: MagneticSnapGenie.travelPadding, width: barSize.width, height: barSize.height)
        hostingView.clipsToBounds = false
        hostingView.frame = motionContainer.bounds
        motionContainer.addSubview(hostingView)
        addSubview(motionContainer)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard motionContainer.frame.contains(point) else { return nil }
        return super.hitTest(point)
    }

    override func updateTrackingAreas() {
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(forWindowPoint: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(forWindowPoint: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        (window as? CaptureToolPanel)?.setHoveredButton(nil)
    }

    func updateHoverForCurrentPointer() {
        guard let window else { return }
        updateHover(forWindowPoint: window.mouseLocationOutsideOfEventStream)
    }

    func updateHover(forWindowPoint windowPoint: NSPoint) {
        guard !animating, let panel = window as? CaptureToolPanel, panel.isVisible else { return }
        let point = convert(windowPoint, from: nil)
        guard motionContainer.frame.contains(point) else {
            panel.setHoveredButton(nil)
            return
        }
        let hit = panel.buttons.first { button in
            guard button.isEnabled else { return false }
            let targetView = button.superview ?? button
            let rect = targetView.convert(targetView.bounds, to: self)
            return rect.contains(point)
        }
        panel.setHoveredButton(hit)
    }

    func updateBarSize(_ barSize: CGSize) {
        let total = CGSize(width: barSize.width, height: barSize.height + MagneticSnapGenie.travelPadding)
        frame = CGRect(origin: .zero, size: total)
        motionContainer.frame = CGRect(x: 0, y: MagneticSnapGenie.travelPadding, width: barSize.width, height: barSize.height)
        hostingView.frame = motionContainer.bounds
    }

    private func currentProgress() -> Double {
        guard animating else { return isOpening ? 1.0 : 0.0 }
        let elapsed = max(0.0, CACurrentMediaTime() - animationStartTime)
        let frac = min(1.0, elapsed / max(0.001, animationDuration))
        let p: Double
        if isOpening {
            let eased = 1.0 - pow(1.0 - frac, 4.0)
            p = startProgress + (1.0 - startProgress) * eased
        } else {
            let eased = 1.0 - pow(frac, 3.0)
            p = startProgress * eased
        }
        return max(0.0, min(1.0, p))
    }

    func animateOpen(panel: NSWindow, wasVisible: Bool) {
        let currentP = animating ? currentProgress() : (wasVisible ? 1.0 : 0.0)
        pendingCompletion?.cancel()
        pendingCompletion = nil
        animationID &+= 1
        let id = animationID
        hostingView.alphaValue = 1
        hostingView.isHidden = false

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            motionContainer.layer?.removeAllAnimations()
            motionContainer.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            if !wasVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
            isOpening = true
            animating = false
            updateHoverForCurrentPointer()
            return
        }

        let remaining = max(0.22, 1.0 - currentP)
        let duration = MagneticSnapGenie.openDuration * remaining
        if !wasVisible {
            panel.alphaValue = 0
        }
        startLiveTransform(from: currentP, to: 1.0, opening: true, duration: duration) { [weak self, weak panel] in
            guard let self else { return }
            self.animating = false
            panel?.alphaValue = 1
            self.updateHoverForCurrentPointer()
        }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = min(0.08, duration * 0.35)
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        _ = id
    }

    func animateClose(panel: NSWindow, completion: @escaping () -> Void) {
        let currentP = animating ? currentProgress() : 1.0
        pendingCompletion?.cancel()
        pendingCompletion = nil
        animationID &+= 1
        let id = animationID

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            motionContainer.layer?.removeAllAnimations()
            motionContainer.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            isOpening = false
            animating = true
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 0
            }
            let work = DispatchWorkItem { [weak self, weak panel] in
                guard let self, self.animationID == id else { return }
                self.pendingCompletion = nil
                self.animating = false
                completion()
                panel?.alphaValue = 1
            }
            pendingCompletion = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.125, execute: work)
            return
        }

        let startP = max(0.08, currentP)
        let remaining = max(0.22, startP)
        let duration = MagneticSnapGenie.closeDuration * remaining
        startLiveTransform(from: startP, to: 0.0, opening: false, duration: duration) { [weak self, weak panel] in
            guard let self else { return }
            self.animating = false
            completion()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.motionContainer.layer?.removeAllAnimations()
            self.motionContainer.layer?.transform = CATransform3DIdentity
            CATransaction.commit()
            panel?.alphaValue = 1
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.70, 0.0, 1.0, 1.0)
            panel.animator().alphaValue = 0
        }
    }

    func animateFadeOut(panel: NSWindow, duration: CFTimeInterval = 0.10, completion: @escaping () -> Void) {
        pendingCompletion?.cancel()
        pendingCompletion = nil
        animationID &+= 1
        let id = animationID
        isOpening = false
        animating = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        motionContainer.layer?.removeAllAnimations()
        motionContainer.layer?.transform = CATransform3DIdentity
        hostingView.alphaValue = 1
        CATransaction.commit()
        let fadeDur = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.06 : duration
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = fadeDur
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        }
        let work = DispatchWorkItem { [weak self, weak panel] in
            guard let self, self.animationID == id else { return }
            self.pendingCompletion = nil
            self.animating = false
            completion()
            panel?.alphaValue = 1
        }
        pendingCompletion = work
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeDur + 0.008, execute: work)
    }

    func resetImmediate() {
        pendingCompletion?.cancel()
        pendingCompletion = nil
        animationID &+= 1
        animating = false
        isOpening = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        motionContainer.layer?.removeAllAnimations()
        motionContainer.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
        hostingView.alphaValue = 1
        hostingView.isHidden = false
    }

    private func startLiveTransform(from: Double, to: Double, opening: Bool, duration: CFTimeInterval,
                                    completion: @escaping @MainActor () -> Void) {
        guard let layer = motionContainer.layer else {
            animating = false
            completion()
            return
        }
        let barSize = motionContainer.bounds.size
        let samples = MagneticSnapGenie.keyframeSamples
        var keyTimes: [NSNumber] = []
        var transforms: [NSValue] = []
        keyTimes.reserveCapacity(samples + 1)
        transforms.reserveCapacity(samples + 1)

        var finalTransform = CATransform3DIdentity
        for step in 0...samples {
            let frac = Double(step) / Double(samples)
            keyTimes.append(NSNumber(value: frac))
            let p: Double
            if opening {
                let eased = 1.0 - pow(1.0 - frac, 4.0)
                p = from + (to - from) * eased
            } else {
                let eased = 1.0 - pow(frac, 3.0)
                p = from * eased
            }
            let transform = MagneticSnapGenie.liveTransform(barSize: barSize, progress: p)
            transforms.append(NSValue(caTransform3D: transform))
            if step == samples { finalTransform = transform }
        }

        isOpening = opening
        animating = true
        startProgress = from
        animationDuration = duration
        animationStartTime = CACurrentMediaTime()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "magneticSnapTransform")
        layer.transform = finalTransform

        let anim = CAKeyframeAnimation(keyPath: "transform")
        anim.values = transforms
        anim.keyTimes = keyTimes
        anim.duration = duration
        anim.fillMode = .backwards
        anim.isRemovedOnCompletion = true
        anim.calculationMode = .linear
        layer.add(anim, forKey: "magneticSnapTransform")

        CATransaction.commit()
        CATransaction.flush()

        let id = animationID
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.animationID == id else { return }
            self.pendingCompletion = nil
            completion()
        }
        pendingCompletion = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.008, execute: work)
    }
}

@MainActor
final class CaptureBarController: NSWindowController, NSPopoverDelegate {
    private let activities: CaptureActivities
    var frontWindow: (() -> FrontWindowTarget?)?
    private(set) var windowTarget: FrontWindowTarget?
    private let action: (String) -> Void
    private var stageView: CaptureBarStageView!
    private var sizing: NSPopover?
    private var menuOpen = false
    private var localClickMonitor: Any?
    private var globalClickMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var presentationGeneration: UInt64 = 0
    private static let panelCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle
    ]
    private var isBarOpen = false
    var ignoredClickWindow: (() -> NSWindow?)?

    init(activities: CaptureActivities = CaptureActivities(), action: @escaping (String) -> Void) {
        self.activities = activities
        self.action = action
        let panel = CaptureToolPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init(window: panel)
        panel.title = "All-in-One Capture"
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = Self.panelCollectionBehavior
        panel.isMovableByWindowBackground = true
        panel.acceptsMouseMovedEvents = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.sharingType = .none
        if #unavailable(macOS 26.0) {
            panel.appearance = NSAppearance(named: .darkAqua)
        }
        panel.onDismissRequest = { [weak self] in
            self?.dismissAnimated(playSound: true)
        }
        panel.onHide = { [weak self] in
            self?.isBarOpen = false
            (self?.window as? CaptureToolPanel)?.resetHover()
            self?.stageView?.resetImmediate()
            self?.window?.ignoresMouseEvents = false
            self?.windowTarget = nil
            self?.stopOutsideClickMonitoring()
            self?.sizing?.close()
        }
        let view = NSHostingView(rootView: CaptureBar(activities: activities) { [weak self] id, button in
            if id == "more" { self?.showMore(from: button) } else { self?.action(id) }
        })
        let stage = CaptureBarStageView(hostingView: view, barSize: .zero)
        self.stageView = stage
        panel.contentView = stage
        let barSize = view.fittingSize
        stage.updateBarSize(barSize)
        panel.setContentSize(stage.frame.size)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
    }

    /// Re-asserts full-screen Space membership before ordering a hidden reused panel front.
    /// macOS WindowServer can drop an ordered-out panel from existing full-screen Spaces.
    func refreshSpaceAttachment() {
        guard let panel = window else { return }
        panel.collectionBehavior = []
        panel.collectionBehavior = Self.panelCollectionBehavior
        panel.level = .statusBar
    }

    func present(toggle: Bool = true) {
        guard let panel = window as? CaptureToolPanel,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main ?? NSScreen.screens.first else { return }
        if toggle && isBarOpen { dismiss(); return }
        let wasVisible = panel.isVisible
        if !wasVisible {
            windowTarget = frontWindow?()
            refreshSpaceAttachment()
        }
        isBarOpen = true
        presentationGeneration &+= 1
        let gen = presentationGeneration
        panel.ignoresMouseEvents = false
        if !wasVisible {
            let frame = screen.visibleFrame
            let barY = frame.minY + min(frame.height * 0.12, 88)
            panel.setFrameOrigin(NSPoint(x: max(frame.minX, frame.midX - panel.frame.width / 2),
                                         y: max(frame.minY, barY - MagneticSnapGenie.travelPadding)))
        }
        stageView.animateOpen(panel: panel, wasVisible: wasVisible)
        panel.makeKey()
        panel.focusFirst()
        CaptureSounds.shared.play(.barOpen)
        startOutsideClickMonitoring(generation: gen)
    }

    /// Escape, Hide, or a still capture dismisses the floating bar without touching app activation.
    func dismiss(playSound: Bool = true) {
        if playSound {
            dismissAnimated(playSound: true)
        } else {
            dismissWithCleanFade()
        }
    }

    /// A new Framebar window owns focus immediately.
    func hideForFramebarWindow() {
        dismissWithCleanFade()
    }

    private func dismissWithCleanFade() {
        guard let panel = window as? CaptureToolPanel, isBarOpen else { return }
        isBarOpen = false
        presentationGeneration &+= 1
        let gen = presentationGeneration
        stopOutsideClickMonitoring()
        sizing?.close()
        panel.ignoresMouseEvents = true
        panel.resignKey()
        stageView.animateFadeOut(panel: panel) { [weak self, weak panel] in
            guard let self, let panel, self.presentationGeneration == gen else { return }
            panel.resetHover()
            panel.ignoresMouseEvents = false
            self.windowTarget = nil
            panel.finishAnimatedOrderOut()
        }
    }

    private func dismissAnimated(playSound: Bool) {
        guard let panel = window as? CaptureToolPanel, isBarOpen else { return }
        isBarOpen = false
        presentationGeneration &+= 1
        let gen = presentationGeneration
        stopOutsideClickMonitoring()
        sizing?.close()
        panel.ignoresMouseEvents = true
        panel.resetHover()
        panel.resignKey()
        if playSound { CaptureSounds.shared.play(.barClose) }
        stageView.animateClose(panel: panel) { [weak self, weak panel] in
            guard let self, let panel, self.presentationGeneration == gen else { return }
            panel.ignoresMouseEvents = false
            self.windowTarget = nil
            panel.finishAnimatedOrderOut()
        }
    }

    func shouldDismissForLocalClick(in clickedWindow: NSWindow?) -> Bool {
        guard !menuOpen, isBarOpen, let panel = window, panel.isVisible else { return false }
        if clickedWindow === panel { return false }
        if let popoverWindow = sizing?.contentViewController?.view.window, clickedWindow === popoverWindow { return false }
        if let ignored = ignoredClickWindow?(), clickedWindow === ignored { return false }
        return true
    }

    private func startOutsideClickMonitoring(generation gen: UInt64) {
        stopOutsideClickMonitoring()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.presentationGeneration == gen else { return }
                if self.shouldDismissForLocalClick(in: event.window) {
                    self.dismissAnimated(playSound: true)
                }
            }
            return event
        }
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.presentationGeneration == gen,
                      !self.menuOpen, self.sizing == nil, self.window?.isVisible == true else { return }
                self.dismissAnimated(playSound: true)
            }
        }
        if let panel = window {
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.presentationGeneration == gen,
                          !self.menuOpen, self.sizing == nil, self.window?.isVisible == true else { return }
                    self.dismissAnimated(playSound: true)
                }
            }
        }
    }

    private func stopOutsideClickMonitoring() {
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor); self.localClickMonitor = nil }
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor); self.globalClickMonitor = nil }
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver); self.resignKeyObserver = nil }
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
        if let panel = window, panel.isVisible, !panel.isKeyWindow, sizing == nil {
            dismissAnimated(playSound: true)
        }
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
        guard let panel = window as? CaptureToolPanel, isBarOpen, panel.isVisible,
              let more = panel.buttons.last else { return }
        panel.makeKey()
        panel.makeFirstResponder(more)
    }
}

private final class CaptureToolPanel: NSPanel {
    var onHide: (() -> Void)?
    var onDismissRequest: (() -> Void)?
    var showsKeyboardFocus = false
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
        showsKeyboardFocus = false
        resetHover()
        guard let first = buttons.first else { return }
        makeFirstResponder(first)
        buttons.forEach { $0.needsDisplay = true }
        NSAccessibility.post(element: first, notification: .focusedUIElementChanged)
    }

    func resetHover() {
        buttons.forEach { $0.resetHoverState() }
    }

    func setHoveredButton(_ target: CaptureBarButton?) {
        if target != nil && showsKeyboardFocus {
            showsKeyboardFocus = false
            buttons.forEach { $0.needsDisplay = true }
        }
        for button in buttons {
            button.setHovered(button === target)
        }
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown, event.modifierFlags.intersection([.control, .command, .option]).isEmpty else {
            super.sendEvent(event); return
        }
        if event.keyCode == 53 { cancelOperation(nil); return }
        if !event.modifierFlags.contains(.shift), let text = event.charactersIgnoringModifiers,
           text.utf8.count == 1, let digit = Int(text), (1...buttons.count).contains(digit) {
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
            showsKeyboardFocus = true
            let back = event.keyCode == 123 || (event.keyCode == 48 && event.modifierFlags.contains(.shift))
            let next = controls[(index + (back ? -1 : 1) + controls.count) % controls.count]
            makeFirstResponder(next)
            buttons.forEach { $0.needsDisplay = true }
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
    func dismissToPreviousApp() {
        if let onDismissRequest { onDismissRequest() }
        else { hide(nil) }
    }
    func finishAnimatedOrderOut() {
        super.orderOut(nil)
    }
    override func orderOut(_ sender: Any?) {
        hide(sender)
    }
    private func hide(_ sender: Any?) {
        let wasVisible = isVisible
        super.orderOut(sender)
        if wasVisible { onHide?() }
    }
}

private final class CaptureBarButton: NSButton {
    var handler: ((CaptureBarButton) -> Void)?
    private var hovering = false
    private var symbolName = ""
    private var captionText = ""
    private let shortcutText: String
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    private var isDarkGlass: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted else { return }
            updateHoverPresentation(animated: true)
        }
    }

    init(index: Int) {
        self.shortcutText = String(index + 1)
        super.init(frame: CGRect(x: 0, y: 0, width: 65, height: 49))
        tag = index
        isBordered = false
        self.title = ""
        if let buttonCell = cell as? NSButtonCell {
            buttonCell.highlightsBy = []
            buttonCell.showsStateBy = []
        }
        wantsLayer = true
        clipsToBounds = false
        layer?.masksToBounds = false
        layer?.cornerRadius = 11
        target = self
        action = #selector(chosen)
    }

    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        for subview in subviews {
            subview.isHidden = true
        }
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverPresentation(animated: false)
        needsDisplay = true
    }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        var current: NSView? = superview
        for _ in 0..<4 {
            guard let view = current else { break }
            if #available(macOS 26.0, *), view is NSGlassEffectView { break }
            view.clipsToBounds = false
            view.layer?.masksToBounds = false
            current = view.superview
        }
    }
    func configure(title: String, symbol: String, help: String?, enabled: Bool) {
        captionText = title
        symbolName = symbol
        let label = title == "More" ? "More capture tools" : title
        setAccessibilityLabel(label)
        setAccessibilityRole(title == "More" ? .menuButton : .button)
        let hint = enabled ? [help, "Press \(tag + 1) for \(label)."].compactMap { $0 }.joined(separator: " ") : help
        setAccessibilityHelp(hint)
        toolTip = hint
        isEnabled = enabled
        alphaValue = enabled ? 1 : 0.55
        if !enabled && hovering { resetHoverState() }
        needsDisplay = true
    }
    @objc private func chosen() { handler?(self) }
    override func accessibilityPerformShowMenu() -> Bool {
        guard accessibilityRole() == .menuButton else { return false }
        performClick(nil)
        return true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    func setHovered(_ newValue: Bool) {
        let clamped = newValue && isEnabled
        guard clamped != hovering else { return }
        hovering = clamped
        updateHoverPresentation(animated: true)
    }
    func resetHoverState() {
        hovering = false
        updateHoverPresentation(animated: false)
    }
    private func centerScaledTransform(_ scale: CGFloat) -> CATransform3D {
        guard scale != 1.0 else { return CATransform3DIdentity }
        let cx = bounds.midX
        let cy = bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, cx, cy, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -cx, -cy, 0)
        return t
    }
    private func updateHoverPresentation(animated: Bool) {
        guard let layer else { needsDisplay = true; return }
        let active = hovering && isEnabled
        let dark = isDarkGlass
        let targetScale: CGFloat = !active ? 1.0 : (isHighlighted ? 1.15 : 1.20)
        let targetTransform = centerScaledTransform(targetScale)
        let targetGlowOpacity: Float = active ? (dark ? 0.13 : 0.10) : 0.0
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        layer.masksToBounds = false
        layer.zPosition = active ? 20 : 0
        superview?.clipsToBounds = false
        superview?.layer?.masksToBounds = false
        superview?.layer?.zPosition = active ? 20 : 0
        layer.shadowColor = (dark ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
                                  : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)).cgColor
        layer.shadowOffset = .zero
        layer.shadowRadius = 7
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 11, cornerHeight: 11, transform: nil)

        if animated && !reduceMotion {
            let fromTransform = layer.presentation()?.transform ?? layer.transform
            let fromOpacity = layer.presentation()?.shadowOpacity ?? layer.shadowOpacity

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = targetTransform
            layer.shadowOpacity = targetGlowOpacity

            let spring = CASpringAnimation(keyPath: "transform")
            spring.mass = 1.0
            spring.stiffness = 440
            spring.damping = 34
            spring.initialVelocity = 0
            spring.fromValue = NSValue(caTransform3D: fromTransform)
            spring.toValue = NSValue(caTransform3D: targetTransform)
            spring.duration = spring.settlingDuration
            spring.isRemovedOnCompletion = true
            layer.add(spring, forKey: "hoverScale")

            let glow = CABasicAnimation(keyPath: "shadowOpacity")
            glow.fromValue = fromOpacity
            glow.toValue = targetGlowOpacity
            glow.duration = active ? 0.14 : 0.18
            glow.timingFunction = CAMediaTimingFunction(name: .easeOut)
            glow.isRemovedOnCompletion = true
            layer.add(glow, forKey: "hoverGlow")
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "hoverScale")
            layer.removeAnimation(forKey: "hoverGlow")
            layer.transform = targetTransform
            layer.shadowOpacity = targetGlowOpacity
            CATransaction.commit()
        }
        needsDisplay = true
    }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return super.becomeFirstResponder() }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return super.resignFirstResponder() }
    override func draw(_ dirtyRect: NSRect) {
        let active = (hovering && isEnabled) || isHighlighted
        let dark = isDarkGlass
        if active {
            let pill = NSBezierPath(roundedRect: bounds, xRadius: 11, yRadius: 11)
            let base: CGFloat = dark ? 1 : 0
            let topAlpha: CGFloat = dark ? (isHighlighted ? 0.18 : 0.13) : (isHighlighted ? 0.13 : 0.08)
            let botAlpha: CGFloat = dark ? (isHighlighted ? 0.08 : 0.05) : (isHighlighted ? 0.08 : 0.05)
            if let gradient = NSGradient(
                starting: NSColor(srgbRed: base, green: base, blue: base, alpha: topAlpha),
                ending: NSColor(srgbRed: base, green: base, blue: base, alpha: botAlpha)
            ) {
                gradient.draw(in: pill, angle: 90)
            }
            NSColor(srgbRed: base, green: base, blue: base, alpha: dark ? (isHighlighted ? 0.22 : 0.16) : 0.12).setStroke()
            let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10.5, yRadius: 10.5)
            rim.lineWidth = 0.75
            rim.stroke()
        }
        if let panel = window as? CaptureToolPanel,
           panel.showsKeyboardFocus,
           panel.firstResponder === self,
           panel.isKeyWindow {
            NSColor.keyboardFocusIndicatorColor.setStroke()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
            path.lineWidth = 2
            path.stroke()
        }
        let fgColor = dark
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: active ? 1.0 : 0.96)
            : NSColor(srgbRed: 0.04, green: 0.05, blue: 0.07, alpha: active ? 1.0 : 0.92)
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 19, weight: .medium)
            .applying(.init(paletteColors: [fgColor]))
        if let iconImage = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig) {
            let maxW: CGFloat = 25, maxH: CGFloat = 22
            let sz = iconImage.size
            let scale = min(maxW / max(1, sz.width), maxH / max(1, sz.height), 1.0)
            let drawW = sz.width * scale
            let drawH = sz.height * scale
            let rect = CGRect(x: (bounds.width - drawW) / 2, y: 4 + (maxH - drawH) / 2, width: drawW, height: drawH)
            NSGraphicsContext.saveGraphicsState()
            if dark {
                let shadow = NSShadow()
                if active {
                    shadow.shadowColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.20)
                    shadow.shadowBlurRadius = 4
                    shadow.shadowOffset = .zero
                } else {
                    shadow.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.34)
                    shadow.shadowBlurRadius = 3
                    shadow.shadowOffset = NSSize(width: 0, height: -1)
                }
                shadow.set()
            }
            iconImage.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        }
        let captionStyle = NSMutableParagraphStyle()
        captionStyle.alignment = .center
        var captionAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: active ? .semibold : .medium),
            .foregroundColor: fgColor,
            .paragraphStyle: captionStyle
        ]
        if dark {
            let textShadow = NSShadow()
            if active {
                textShadow.shadowColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14)
                textShadow.shadowBlurRadius = 2.5
                textShadow.shadowOffset = .zero
            } else {
                textShadow.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.36)
                textShadow.shadowBlurRadius = 3
                textShadow.shadowOffset = NSSize(width: 0, height: -1)
            }
            captionAttrs[.shadow] = textShadow
        }
        (captionText as NSString).draw(in: CGRect(x: 0, y: 29, width: bounds.width, height: 17), withAttributes: captionAttrs)

        let shortcutStyle = NSMutableParagraphStyle()
        shortcutStyle.alignment = .right
        let shortcutColor = dark
            ? NSColor(srgbRed: 1, green: 1, blue: 1, alpha: active ? 0.80 : 0.60)
            : NSColor(srgbRed: 0.04, green: 0.05, blue: 0.07, alpha: active ? 0.72 : 0.54)
        let shortcutAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: shortcutColor,
            .paragraphStyle: shortcutStyle
        ]
        (shortcutText as NSString).draw(in: CGRect(x: 0, y: 3, width: bounds.width - 4, height: 13), withAttributes: shortcutAttrs)
    }
}

private final class AdaptiveDividerView: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color = dark ? NSColor.white.withAlphaComponent(0.24) : NSColor.black.withAlphaComponent(0.16)
        color.setFill()
        bounds.fill()
    }
}

private struct AdaptiveDivider: NSViewRepresentable {
    func makeNSView(context: Context) -> AdaptiveDividerView { AdaptiveDividerView() }
    func updateNSView(_ view: AdaptiveDividerView, context: Context) { view.needsDisplay = true }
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

@available(macOS 26.0, *)
private struct NativeLiquidGlassContainer<Content: View>: NSViewRepresentable {
    let cornerRadius: CGFloat
    let content: Content

    final class Coordinator {
        let host: NSHostingView<Content>
        init(content: Content) {
            host = NSHostingView(rootView: content)
            host.clipsToBounds = false
            host.wantsLayer = true
            host.layer?.masksToBounds = false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(content: content) }

    func makeNSView(context: Context) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        view.style = .clear
        view.cornerRadius = cornerRadius
        view.tintColor = nil
        view.contentView = context.coordinator.host
        return view
    }

    func updateNSView(_ view: NSGlassEffectView, context: Context) {
        context.coordinator.host.rootView = content
        view.style = .clear
        view.cornerRadius = cornerRadius
        view.tintColor = nil
        if view.contentView !== context.coordinator.host {
            view.contentView = context.coordinator.host
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSGlassEffectView, context: Context) -> CGSize? {
        context.coordinator.host.fittingSize
    }
}

private struct FallbackGlassView: NSViewRepresentable {
    let cornerRadius: CGFloat
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.layer?.cornerRadius = cornerRadius
    }
}

private struct CaptureBar: View {
    @ObservedObject var activities: CaptureActivities
    let perform: (String, CaptureBarButton) -> Void

    private var controlsRow: some View {
        let recording = activities.recording.control
        let modes = [("screen", "Fullscreen", "display"), ("window", "Window", "macwindow"),
                     ("area", "Area", "viewfinder"), (recording.action ?? "", recording.title, recording.symbol),
                     ("history", "History", "clock.arrow.circlepath"), ("more", "More", "ellipsis")]
        return HStack(spacing: 4) {
            ForEach(modes.indices, id: \.self) { index in
                let (id, title, symbol) = modes[index]
                if id == "history" {
                    AdaptiveDivider()
                        .frame(width: 1, height: 30)
                        .padding(.horizontal, 4)
                }
                BarControl(title: title, symbol: symbol, index: index, enabled: !id.isEmpty,
                           help: index == 3 ? recording.help : (id == "history" ? "Open capture history" : nil)) { perform(id, $0) }
                    .frame(width: 65, height: 49)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 60)
    }

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                NativeLiquidGlassContainer(cornerRadius: 18, content: controlsRow)
            } else {
                controlsRow
                    .background {
                        ZStack {
                            FallbackGlassView(cornerRadius: 18)
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(Color(red: 0.10, green: 0.11, blue: 0.14).opacity(0.45))
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                            .allowsHitTesting(false)
                    )
            }
        }
        .shadow(color: .black.opacity(0.22), radius: 10, y: 4)
        .padding(.horizontal, 16).padding(.vertical, 14).fixedSize()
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
