import AppKit
import ApplicationServices
import ImageIO

private struct ForegroundStop: LocalizedError {
    let reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

private final class ForegroundFixtureWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // The full-size fixture must cover menu-bar and Dock pixels as well.
    override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect { rect }
}

private struct FixturePalette {
    let first = [Int.random(in: 22...65), Int.random(in: 165...210), Int.random(in: 65...105)]
    let second = [Int.random(in: 180...227), Int.random(in: 40...86), Int.random(in: 135...180)]
    func color(_ rgb: [Int]) -> NSColor {
        NSColor(srgbRed: CGFloat(rgb[0]) / 255, green: CGFloat(rgb[1]) / 255, blue: CGFloat(rgb[2]) / 255, alpha: 1)
    }
}

private final class ForegroundPattern: NSView {
    var palette = FixturePalette()
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        palette.color(palette.first).setFill()
        bounds.fill()
        let check = NSBezierPath()
        for row in 0..<Int(ceil(bounds.height / 8)) {
            for column in stride(from: row % 2, to: Int(ceil(bounds.width / 8)), by: 2) {
                check.appendRect(CGRect(x: column * 8, y: row * 8, width: 8, height: 8))
            }
        }
        palette.color(palette.second).setFill()
        check.fill()
    }
}

@MainActor
private final class ForegroundSession {
    let framebar: NSRunningApplication
    let installed: URL
    let appAX: AXUIElement
    let original: NSRunningApplication
    let selfPID = ProcessInfo.processInfo.processIdentifier
    let palette = FixturePalette()
    let policy: NSApplication.ActivationPolicy
    let topology: [UInt32: CGRect]
    let startInput: [UInt32]
    let initialPointer: CGPoint
    let deadline = Date().addingTimeInterval(22)
    var windows: [ForegroundFixtureWindow] = []
    var coverWindowNumbers: [UInt32: Int] = [:]
    var ownedAXWindows: [AXUIElement] = []
    var yielded = false
    var permissionStage = false
    private static let physicalEvents: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown,
        .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel, .leftMouseDragged,
        .rightMouseDragged, .otherMouseDragged]

    static func inputCounts() -> [UInt32] {
        physicalEvents.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
    }
    static func displays() -> [UInt32: CGRect] {
        var result: [UInt32: CGRect] = [:]
        for screen in NSScreen.screens {
            if let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                result[id] = CGDisplayBounds(id)
            }
        }
        return result
    }
    init() throws {
        guard CGPreflightPostEventAccess(), AXIsProcessTrusted() else {
            throw ForegroundStop("SKIP: The test runner lacks event-posting or Accessibility access. No fixture, input, or permission request was issued.")
        }
        guard let original = NSWorkspace.shared.frontmostApplication else { throw ForegroundStop("SKIP: No foreground app.") }
        self.original = original
        var paths = [URL(fileURLWithPath: "/Applications/Framebar.app"),
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Framebar.app")]
            .map { $0.resolvingSymlinksInPath().standardizedFileURL }
        if let index = CommandLine.arguments.firstIndex(of: "--installed-app"),
           CommandLine.arguments.indices.contains(index + 1) {
            let requested = URL(fileURLWithPath:CommandLine.arguments[index+1]).resolvingSymlinksInPath().standardizedFileURL
            guard paths.contains(requested) else { throw ForegroundStop("SKIP: The specified target is outside both supported Applications folders.") }
            paths = [requested]
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "local.framebar.capture")
        guard running.count == 1, let target = running.first, let url = target.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
              paths.contains(url), Bundle(url: url)?.bundleIdentifier == "local.framebar.capture",
              target.executableURL?.resolvingSymlinksInPath().standardizedFileURL == url.appendingPathComponent("Contents/MacOS/Framebar"),
              target.processIdentifier != original.processIdentifier else {
            throw ForegroundStop("SKIP: Expected exactly one installed Framebar, already running in the background, with another app in front.")
        }
        installed = url
        framebar = target
        appAX = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        policy = NSApp.activationPolicy()
        topology = Self.displays()
        startInput = Self.inputCounts()
        initialPointer = NSEvent.mouseLocation
        guard !topology.isEmpty, topology.count == NSScreen.screens.count,
              CGEventSource.flagsState(.hidSystemState).intersection([.maskShift, .maskControl, .maskCommand, .maskAlternate]).isEmpty,
              NSEvent.pressedMouseButtons == 0 else { throw ForegroundStop("SKIP: Display or physical input was already in use.") }
    }

    var targetPID: pid_t { framebar.processIdentifier }
    var frontPID: pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var manualInput: Bool { startInput != Self.inputCounts() || NSEvent.mouseLocation != initialPointer }

    func check(_ allowed: Set<pid_t>, covers: Bool = true) throws {
        if manualInput || topology != Self.displays() {
            yielded = true
            throw ForegroundStop("YIELDED: Physical input or a display change was detected. No more input was sent.")
        }
        guard !framebar.isTerminated, framebar.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == installed else {
            yielded = true; throw ForegroundStop("YIELDED: The tested Framebar process changed.")
        }
        guard let front = NSWorkspace.shared.frontmostApplication, allowed.contains(front.processIdentifier) else {
            yielded = true
            let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            if permissionStage && ["com.apple.SecurityAgent","com.apple.UserNotificationCenter","com.apple.systempreferences",
                                   "com.apple.CoreServicesUIAgent","com.apple.notificationcenterui"].contains(id) {
                throw ForegroundStop("USER ACTION: A macOS security or settings interface came forward after Framebar requested Area. Review Framebar’s screen-recording request yourself. The helper did not inspect, grant, or dismiss that interface.")
            }
            throw ForegroundStop("YIELDED: Foreground focus left the fixture and tested app. No more input was sent.")
        }
        if let issue = covers ? coverageIssue() : nil {
            if permissionStage {
                yielded = true
                throw ForegroundStop("PARTIAL: Framebar was checking screen access. " + issue + " Review any Framebar-specific macOS request yourself. No further input was sent.")
            }
            yielded = true; throw ForegroundStop("YIELDED: " + issue + " No more input was sent.")
        }
        if Date() >= deadline { throw ForegroundStop("PARTIAL: Foreground acceptance reached its time limit.") }
    }

    func showFixture(shortcutOnly: Bool) throws {
        try check([original.processIdentifier], covers: false)
        guard NSApp.setActivationPolicy(.regular) else { throw ForegroundStop("SKIP: macOS rejected the test fixture’s foreground activation policy.") }
        let shortcutScreen = NSScreen.screens.first { $0.frame.contains(initialPointer) } ?? NSScreen.screens.first
        let screens = shortcutOnly ? shortcutScreen.map { [$0] } ?? [] : NSScreen.screens
        for screen in screens {
            let available = screen.visibleFrame
            let frame = shortcutOnly ? CGRect(x: available.midX - 140, y: available.midY - 80, width: 280, height: 160) : screen.frame
            let panel = ForegroundFixtureWindow(contentRect: frame, styleMask: shortcutOnly ? [.titled] : [.borderless], backing: .buffered, defer: false)
            panel.title = "Framebar shortcut test"
            panel.isReleasedWhenClosed = false
            panel.isOpaque = true
            panel.sharingType = .readOnly
            panel.hasShadow = false
            panel.backgroundColor = palette.color(palette.first)
            panel.level = shortcutOnly ? .normal : NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) - 2)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let pattern = ForegroundPattern(frame: CGRect(origin: .zero, size: frame.size))
            pattern.palette = palette
            panel.contentView = pattern
            if !shortcutOnly { panel.setFrame(frame, display: false) }
            windows.append(panel)
            panel.orderFrontRegardless()
            panel.display()
            if !shortcutOnly, let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value {
                coverWindowNumbers[id] = panel.windowNumber
            }
        }
        activateFixture()
    }
    func activateFixture() {
        NSApp.activate(ignoringOtherApps: true)
        let key = windows.first { $0.frame.contains(initialPointer) } ?? windows.first
        key?.makeKeyAndOrderFront(nil)
    }
    func waitForFixtureFocus() async throws {
        let limit = Date().addingTimeInterval(3)
        repeat {
            try check([original.processIdentifier,selfPID],covers:false)
            if frontPID == selfPID && NSApp.isActive && windows.contains(where: { $0.isKeyWindow }) { return }
            try await Task.sleep(for:.milliseconds(50))
        } while Date() < limit
        let key = windows.contains(where: { $0.isKeyWindow })
        throw ForegroundStop("PARTIAL: Fixture keyboard focus was not established. WindowServer front process matched fixture: \(frontPID == selfPID). AppKit active: \(NSApp.isActive). Fixture key window: \(key). No shortcut was sent.")
    }
    func finish() async {
        // Dismiss only our freshly verified app controls. Permission dialogs
        // and any unrecognized modal or window are always left to the user.
        if !yielded, !manualInput, coverageIssue() == nil, frontPID == targetPID, let w = focused(),
           ownedAXWindows.contains(where: { CFEqual($0,w) }),
           find(w,{ named($0,"Capture area") && text($0,kAXRoleAttribute) == kAXGroupRole }) != nil {
            try? key(53,to:targetPID)
            try? await Task.sleep(for:.milliseconds(150))
        }
        if !yielded, !manualInput, frontPID == targetPID, let w = focused(), title(w) == "All-in-One Capture",
           ownedAXWindows.contains(where: { CFEqual($0,w) }) {
            try? key(53,to:targetPID,requiresCovers:false)
            try? await Task.sleep(for:.milliseconds(60))
        }
        let targetWindow = frontPID == targetPID ? focused() : nil
        let knownFront = frontPID == selfPID || (frontPID == targetPID && !permissionStage && !ownedAXWindows.isEmpty &&
            (targetWindow.map { current in ownedAXWindows.contains(where: { CFEqual($0,current) }) } ?? true))
        let stillOurs = !yielded && !manualInput && knownFront
        windows.forEach { $0.orderOut(nil); $0.close() }
        windows.removeAll()
        if stillOurs && !original.isTerminated {
            if NSApp.isActive { NSApp.yieldActivation(to: original) }
            _ = original.activate(options: [])
        }
        if NSApp.activationPolicy() != policy { _ = NSApp.setActivationPolicy(policy) }
    }

    // Only ID, owner PID, opacity and geometry are inspected. No foreign
    // window title, accessibility tree, or image is inspected.
    func coverageIssue() -> String? {
        guard coverWindowNumbers.count == topology.count, !topology.isEmpty else {
            return "Full-display fixtures were not registered for every display."
        }
        guard let rows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return "WindowServer did not provide its window geometry."
        }
        func rect(_ row: [String: Any]) -> CGRect? {
            guard let dict = row[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation:dict as CFDictionary)
        }
        let owned = Set(coverWindowNumbers.values)
        for (displayID, display) in topology.sorted(by: { $0.key < $1.key }) {
            guard let number = coverWindowNumbers[displayID],
                  let index = rows.firstIndex(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.intValue == number &&
                        ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == selfPID }) else {
                return "Display \(displayID): its exact fixture window is absent from WindowServer’s on-screen list."
            }
            let cover = rows[index]
            guard let frame = rect(cover), frame.contains(display) else {
                return "Display \(displayID): fixture bounds \(String(describing:rect(cover))) do not cover \(display)."
            }
            guard (cover[kCGWindowAlpha as String] as? NSNumber)?.doubleValue == 1 else {
                return "Display \(displayID): WindowServer did not confirm an opaque fixture."
            }
            guard ((cover[kCGWindowSharingState as String] as? NSNumber)?.intValue ?? 0) > 0 else {
                return "Display \(displayID): WindowServer did not confirm that the fixture is shareable."
            }
            for row in rows[..<index] {
                guard let bounds = rect(row) else { return "Display \(displayID): a higher window has unknown geometry." }
                if bounds.intersection(display).isEmpty { continue }
                if (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue == 0 { continue }
                let pid = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
                let id = (row[kCGWindowNumber as String] as? NSNumber)?.intValue
                if pid == targetPID || (pid == selfPID && id.map(owned.contains) == true) { continue }
                // WindowServer publishes the system pointer as a tiny, unshareable
                // surface on Tahoe. It follows the physical cursor over the chart.
                if row[kCGWindowOwnerName as String] as? String == "Window Server",
                   (row[kCGWindowLayer as String] as? NSNumber)?.int32Value == CGWindowLevelForKey(.cursorWindow),
                   (row[kCGWindowSharingState as String] as? NSNumber)?.intValue == 0,
                   bounds.width <= 128, bounds.height <= 128, let pointer = CGEvent(source: nil)?.location,
                   bounds.insetBy(dx: -2, dy: -2).contains(pointer) { continue }
                let layer = (row[kCGWindowLayer as String] as? NSNumber)?.stringValue ?? "unknown"
                return "Display \(displayID): a foreign surface at window level \(layer) overlaps the fixture. Its content was not inspected."
            }
        }
        return nil
    }

    func wait<T>(_ description: String, seconds: Double = 2.2, allowed: Set<pid_t>, covers: Bool = true, _ probe: () throws -> T?) async throws -> T {
        let limit = Date().addingTimeInterval(seconds)
        repeat {
            try check(allowed,covers:covers)
            if let result = try probe() { return result }
            try await Task.sleep(for: .milliseconds(65))
        } while Date() < limit
        throw ForegroundStop("PARTIAL: Timed out waiting for " + description + ".")
    }

    func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == targetPID else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }
    func element(_ parent: AXUIElement, _ key: String) -> AXUIElement? {
        guard let value = attr(parent,key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    func text(_ node: AXUIElement, _ key: String) -> String { attr(node,key) as? String ?? "" }
    func focused() -> AXUIElement? { element(appAX, kAXFocusedWindowAttribute) }
    func title(_ node: AXUIElement) -> String { text(node,kAXTitleAttribute) }
    func named(_ node: AXUIElement, _ name: String) -> Bool {
        title(node) == name || text(node,kAXDescriptionAttribute) == name
    }
    func find(_ root: AXUIElement, _ matches: (AXUIElement) -> Bool) -> AXUIElement? {
        var queue = [root], i = 0
        while i < queue.count && i < 128 && Date() < deadline {
            let node = queue[i]; i += 1
            if matches(node) { return node }
            if let children = attr(node,kAXChildrenAttribute) as? [AXUIElement] { queue += children.prefix(64) }
        }
        return nil
    }
    func press(_ node: AXUIElement, in window: AXUIElement) throws {
        try check([targetPID])
        guard let current = focused(), CFEqual(current,window), attr(node,kAXEnabledAttribute) as? Bool != false else {
            yielded = true; throw ForegroundStop("YIELDED: The expected Framebar control or focused window changed.")
        }
        let status = AXUIElementPerformAction(node,kAXPressAction as CFString)
        guard status == .success || status == .cannotComplete else { throw ForegroundStop("PARTIAL: Framebar did not accept the scoped accessibility action.") }
    }
    func key(_ code: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t?, requiresCovers: Bool = true) throws {
        try check([pid ?? selfPID],covers:requiresCovers)
        let source = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { throw ForegroundStop("Could not construct the test key.") }
        down.flags = flags; up.flags = flags
        if let pid { down.postToPid(pid); up.postToPid(pid) }
        else { down.post(tap: .cgSessionEventTap); up.post(tap: .cgSessionEventTap) }
    }

    func openBar(requiresCovers: Bool = true) async throws -> AXUIElement {
        guard NSApp.isActive, windows.contains(where: { $0.isKeyWindow }) else { throw ForegroundStop("SKIP: The fixture did not own keyboard focus.") }
        try key(19, flags: [.maskControl,.maskShift], to: nil,requiresCovers:requiresCovers)
        let bar: AXUIElement = try await wait("the installed Framebar’s focused capture bar after Control-Shift-2", allowed: [selfPID,targetPID],covers:requiresCovers) {
            guard frontPID == targetPID, let window = focused(), title(window) == "All-in-One Capture" else { return nil }
            return window
        }
        for name in ["Area","Window","Fullscreen","Record","More capture tools"] {
            guard find(bar, { named($0,name) }) != nil else { throw ForegroundStop("PARTIAL: Framebar’s bar did not expose its " + name + " control.") }
        }
        ownedAXWindows.append(bar)
        return bar
    }

    func verifyEscapeReturnsFocus(from bar: AXUIElement, to fixture: NSWindow) async throws {
        try check([targetPID],covers:false)
        guard let current = focused(), CFEqual(current,bar), ownedAXWindows.contains(where: { CFEqual($0,bar) }) else {
            yielded = true
            throw ForegroundStop("YIELDED: The verified capture bar lost focus before the Escape check.")
        }
        try key(53,to:targetPID,requiresCovers:false)
        // Observe both processes. Do not activate the helper or order its
        // window during this check: the transition must be Framebar's doing.
        let _: Bool = try await wait("Escape to hide the bar and return keyboard focus to the original synthetic window without intervention",
                                     seconds:3, allowed:[targetPID,selfPID], covers:false) {
            guard frontPID == selfPID, NSApp.isActive, fixture.isKeyWindow,
                  let shown = attr(appAX,kAXWindowsAttribute) as? [AXUIElement],
                  !shown.contains(where: { CFEqual($0,bar) || title($0) == "All-in-One Capture" }) else { return nil }
            return true
        }
    }

    // Check the live preference through Framebar. Never read, write, clear,
    // restore or otherwise touch the user's pasteboard.
    func settings(from bar: AXUIElement) async throws -> (clipboardSafe: Bool, noDelay: Bool) {
        try check([targetPID])
        guard let w = focused(), CFEqual(w,bar) else { throw ForegroundStop("YIELDED: Capture bar lost focus.") }
        // Use Framebar's own Settings keyboard equivalent, targeted to its PID.
        try key(43, flags: .maskCommand, to: targetPID)
        let settings: AXUIElement = try await wait("Framebar Settings", allowed: [targetPID,selfPID]) {
            guard let w = focused(), title(w) == "Framebar Settings" else { return nil }; return w
        }
        ownedAXWindows.append(settings)
        if let captureTab = find(settings, { named($0,"Capture") && text($0,kAXRoleAttribute) == kAXRadioButtonRole }),
           (attr(captureTab,kAXValueAttribute) as? NSNumber)?.intValue == 0 {
            try press(captureTab,in:settings)
            let _: Bool = try await wait("the capture preferences to open", allowed: [targetPID]) {
                (self.attr(captureTab,kAXValueAttribute) as? NSNumber)?.intValue == 1 ? true : nil
            }
        }
        let toggle = find(settings) { named($0,"Automatically copy screenshots") && text($0,kAXRoleAttribute) == kAXCheckBoxRole }
        let safe = toggle.flatMap { attr($0,kAXValueAttribute) as? NSNumber }?.intValue == 0
        let noDelay = find(settings) { node in
            guard text(node,kAXRoleAttribute) == kAXPopUpButtonRole && text(node,kAXValueAttribute) == "None" else { return false }
            return named(node,"Capture delay") || element(node,kAXTitleUIElementAttribute).map { label in
                named(label,"Capture delay") || text(label,kAXValueAttribute) == "Capture delay"
            } == true
        } != nil
        guard let close = element(settings,kAXCloseButtonAttribute) else { throw ForegroundStop("PARTIAL: Settings had no scoped close button.") }
        try press(close,in:settings)
        let _: Bool = try await wait("the test-opened Settings window to close", allowed: [targetPID,selfPID]) {
            if let w = focused(), title(w) == "Framebar Settings" { return nil }; return true
        }
        try check([targetPID,selfPID])
        if frontPID == targetPID, let w = focused(), title(w) != "All-in-One Capture" {
            yielded = true; throw ForegroundStop("YIELDED: An unexpected Framebar window appeared after Settings closed.")
        }
        activateFixture()
        let _: Bool = try await wait("the synthetic fixture to regain focus", allowed: [targetPID,selfPID]) {
            frontPID == selfPID && NSApp.isActive ? true : nil
        }
        return (safe,noDelay)
    }
}

@MainActor
enum ForegroundAcceptance {
    private static func picker(_ s: ForegroundSession, bar: AXUIElement) async throws -> (AXUIElement, AXUIElement) {
        guard let area = s.find(bar, { s.named($0,"Area") && s.text($0,kAXRoleAttribute) == kAXButtonRole }) else {
            throw ForegroundStop("PARTIAL: The installed bar’s Area button was unavailable.")
        }
        s.permissionStage = true
        try s.press(area,in:bar)
        let pair: (AXUIElement, AXUIElement) = try await s.wait("a verified Framebar area picker or a Framebar-specific permission message", seconds: 4, allowed: [s.targetPID,s.selfPID]) {
            guard s.frontPID == s.targetPID, let w = s.focused() else { return nil }
            if let canvas = s.find(w, { s.named($0,"Capture area") && s.text($0,kAXRoleAttribute) == kAXGroupRole }) { return (w,canvas) }
            if s.title(w) != "All-in-One Capture" {
                let privacy = s.find(w) { node in
                    guard s.text(node,kAXRoleAttribute) == kAXStaticTextRole else { return false }
                    let value = (s.text(node,kAXValueAttribute) + " " + s.title(node)).lowercased()
                    return (s.title(w) == "Framebar Settings" && value.contains("screen & system audio recording")) ||
                           value.contains("screen recording access is ready") || value.contains("allow framebar to capture your screen") ||
                           value.contains("turn on framebar under screen & system audio recording")
                }
                if privacy != nil {
                    s.yielded = true
                    throw ForegroundStop("USER ACTION: Installed Framebar displayed its screen-recording permission guidance. Review the permission yourself and rerun after Framebar is ready. Nothing was granted or dismissed.")
                }
            }
            return nil
        }
        s.permissionStage = false
        s.ownedAXWindows.append(pair.0)
        return pair
    }
    private static func pickerKey(_ key: CGKeyCode, flags: CGEventFlags = [], session s: ForegroundSession,
                                  window: AXUIElement, canvas: AXUIElement) throws {
        try s.check([s.targetPID])
        guard let focused = s.focused(), CFEqual(focused,window), s.named(canvas,"Capture area"),
              let ownerWindow = s.element(canvas,kAXWindowAttribute), CFEqual(ownerWindow,window) else {
            s.yielded = true
            throw ForegroundStop("YIELDED: The verified Framebar area picker changed or lost focus.")
        }
        try s.key(key, flags: flags, to: s.targetPID)
    }

    static func run(shortcutOnly: Bool = false) async throws {
        let s = try ForegroundSession()
        guard let previous = s.attr(s.appAX,kAXWindowsAttribute) as? [AXUIElement], previous.isEmpty else {
            throw ForegroundStop("SKIP: Framebar must already be running with its windows closed, so the helper can identify only the windows it opened.")
        }
        do { try await exercise(s,shortcutOnly:shortcutOnly) }
        catch { await s.finish(); throw error }
        await s.finish()
    }

    private static func exercise(_ s: ForegroundSession, shortcutOnly: Bool) async throws {
        try s.showFixture(shortcutOnly:shortcutOnly)
        try await s.waitForFixtureFocus()
        guard let fixture = s.windows.first(where: { $0.isKeyWindow }) else { throw ForegroundStop("YIELDED: The fixture lost keyboard focus.") }
        let first = try await s.openBar(requiresCovers:false)
        print("PASS installed Framebar accepted Control-Shift-2 with a different app in front and exposed its focused bar and five controls.")
        try await s.verifyEscapeReturnsFocus(from:first,to:fixture)
        print("PASS Escape dismissed Framebar and returned keyboard focus to the original synthetic window without intervention.")
        if shortcutOnly { return }
        // The shortcut/AX check above cannot click a capture mode. Before
        // proceeding to any capture steps, prove every physical display.
        if let issue = s.coverageIssue() { throw ForegroundStop("PARTIAL: Shortcut passed. " + issue + " No capture was started.") }
        let reopened = try await s.openBar()
        let prefs = try await s.settings(from:reopened)
        guard prefs.noDelay else {
            throw ForegroundStop("PARTIAL: The shortcut and capture bar passed. Framebar’s live Capture delay could not be verified as None. No capture or permission request was started.")
        }
        let second = try await s.openBar()
        let (window, canvas) = try await picker(s,bar:second)
        print("PASS installed Framebar entered its own keyboard area picker with every display covered by the synthetic fixture.")
        guard prefs.clipboardSafe else {
            try pickerKey(53,session:s,window:window,canvas:canvas)
            throw ForegroundStop("PARTIAL: The shortcut and area picker passed. Saving was skipped because Framebar’s live Automatically copy screenshots setting was enabled or could not be verified as off.")
        }
        let help = s.text(canvas,kAXHelpAttribute).lowercased()
        let value = s.text(canvas,kAXValueAttribute)
        let numbers = value.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard help.contains("first corner"), !help.contains("aspect ratio"), numbers.count == 2 else {
            try pickerKey(53,session:s,window:window,canvas:canvas)
            throw ForegroundStop("PARTIAL: Free area mode and an initial coordinate pair were required for the known-size output. Existing capture settings were preserved.")
        }
        let horizontal: CGKeyCode = numbers[0] >= 50 ? 123 : 124
        let vertical: CGKeyCode = numbers[1] >= 50 ? 126 : 125
        try pickerKey(36,session:s,window:window,canvas:canvas)
        for code in Array(repeating: horizontal,count: 4) + Array(repeating: vertical,count: 4) {
            try pickerKey(code,flags:.maskShift,session:s,window:window,canvas:canvas)
        }
        let _: Bool = try await s.wait("the picker to confirm a 40-by-40-pixel area", seconds: 1.1, allowed: [s.targetPID]) {
            s.text(canvas,kAXValueAttribute).contains("Width 40, height 40 pixels.") ? true : nil
        }
        let submitted = Date()
        try pickerKey(36,session:s,window:window,canvas:canvas)
        let _: Bool = try await s.wait("the submitted Framebar picker to close", allowed: [s.targetPID,s.selfPID]) {
            guard let focused = s.focused() else { return true }; return CFEqual(focused,window) ? nil : true
        }
        // The bytes being tested must come from a single newly published
        // Framebar PNG. Never open existing captures or search other folders.
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/local.framebar.capture/Data/Library/Application Support/Framebar/Captures", isDirectory: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier:"en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url: URL = try await s.wait("the newly created synthetic PNG in Framebar’s capture folder", seconds: 2.5, allowed: [s.targetPID,s.selfPID]) {
            let age = min(4, max(0, Int(Date().timeIntervalSince(submitted)) + 1))
            let stems = Set((0...age).map { "Screenshot " + formatter.string(from:submitted.addingTimeInterval(Double($0))) })
            guard folder.resolvingSymlinksInPath().standardizedFileURL == folder.standardizedFileURL else {
                throw ForegroundStop("PARTIAL: Synthetic capture submitted. Its output location is redirected and was not read.")
            }
            let dirs: [URL]
            do { dirs = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil,options:.skipsHiddenFiles) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
            catch { throw ForegroundStop("PARTIAL: Synthetic capture submitted. The test could not read Framebar’s capture folder to verify its output.") }
            let matches = try dirs.compactMap { dir -> URL? in
                let parts = dir.lastPathComponent.components(separatedBy:" · ")
                guard parts.count == 2, stems.contains(parts[0]), UUID(uuidString:parts[1]) != nil else { return nil }
                let png = dir.appendingPathComponent(parts[0]+".png")
                let metadata = try png.resourceValues(forKeys:[.creationDateKey,.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                guard png.resolvingSymlinksInPath().standardizedFileURL == png.standardizedFileURL,
                      metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                      let date = metadata.creationDate, date >= submitted, let bytes = metadata.fileSize, bytes > 0, bytes < 131072 else { return nil }
                return png
            }
            guard matches.count <= 1 else { throw ForegroundStop("PARTIAL: More than one new capture matched the test time. No capture was opened.") }
            return matches.first
        }
        try s.check([s.targetPID,s.selfPID])
        try verifyPNG(url, palette:s.palette)
        print("PASS the installed app saved a 40-by-40 PNG containing the generated two-color marker. The verified synthetic capture remains in Framebar history.")
    }

    private static func verifyPNG(_ url: URL, palette: FixturePalette) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == 40, info[kCGImagePropertyPixelHeight] as? Int == 40,
              let image = CGImageSourceCreateImageAtIndex(source,0,nil), let space = CGColorSpace(name:CGColorSpace.sRGB),
              let ctx = CGContext(data:nil,width:40,height:40,bitsPerComponent:8,bytesPerRow:160,space:space,
                                  bitmapInfo:CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data?.assumingMemoryBound(to:UInt8.self) else {
            throw ForegroundStop("FAIL: Framebar’s new PNG did not have the expected 40-by-40 pixel dimensions.")
        }
        ctx.draw(image,in:CGRect(x:0,y:0,width:40,height:40))
        var first = 0, second = 0
        for i in 0..<1600 {
            func matches(_ rgb: [Int]) -> Bool { (0..<3).allSatisfy { abs(Int(data[i*4+$0])-rgb[$0]) <= 12 } }
            if matches(palette.first) { first += 1 } else if matches(palette.second) { second += 1 }
        }
        guard first > 100, second > 100, first + second >= 1350 else { throw ForegroundStop("FAIL: The new PNG did not match the unique synthetic checkerboard.") }
    }
}
