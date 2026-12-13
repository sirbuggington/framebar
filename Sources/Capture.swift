import AppKit
import ColorSync
import ScreenCaptureKit

enum StillMode {
    case area, window(FrontWindowTarget?), display(CGDirectDisplayID?), lastArea

    @MainActor static var screen: Self {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        return .display(screen.flatMap(CaptureEngine.screenID))
    }
}

struct FrontWindowTarget {
    let app: NSRunningApplication
    let windowID: CGWindowID

    static func snapshot(for app: NSRunningApplication?) -> Self? {
        guard let app, !app.isTerminated,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]],
              let id = firstWindowID(for: app.processIdentifier, in: rows) else { return nil }
        return Self(app: app, windowID: id)
    }

    /// Narrower windows are strips the app draws around its real windows, such as the
    /// Split View divider, a full-screen toolbar or a tooltip.
    static let minimumWindowSide: CGFloat = 64

    static func firstWindowID(for pid: pid_t, in rows: [[String: Any]]) -> CGWindowID? {
        // Core Graphics supplies front-to-back order, including floating documents and dialogs.
        var strip: CGWindowID?
        for row in rows {
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let layer = row[kCGWindowLayer as String] as? Int, isCaptureLayer(layer),
                  let alpha = row[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let bounds = row[kCGWindowBounds as String] as? [String: CGFloat],
                  let width = bounds["Width"], let height = bounds["Height"], width >= 2, height >= 2,
                  let id = row[kCGWindowNumber as String] as? CGWindowID else { continue }
            if min(width, height) >= minimumWindowSide { return id }
            if strip == nil { strip = id }
        }
        return strip
    }

    private static func isCaptureLayer(_ layer: Int) -> Bool {
        (0..<Int(CGWindowLevelForKey(.mainMenuWindow))).contains(layer)
    }

    func resolve(in content: any CaptureSources) -> SCWindow? {
        // ScreenCaptureKit can still list a window just after it was hidden.
        guard !app.isTerminated,
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]],
              let row = rows.first, row[kCGWindowIsOnscreen as String] as? Bool == true,
              Self.firstWindowID(for: app.processIdentifier, in: [row]) == windowID else { return nil }
        return content.windows.first {
            $0.windowID == windowID && $0.owningApplication?.processID == app.processIdentifier &&
            $0.isOnScreen && Self.isCaptureLayer($0.windowLayer)
        }
    }
}

enum CaptureAreaPreset {
    case free
    case fixed(width: Int, height: Int)
    case aspect(width: Int, height: Int)
}

enum CaptureFailure: LocalizedError {
    case microphonePermission, missingDisplay, noPreviousArea, invalidArea, alreadySelecting, noWindows, missingFrontWindow

    var errorDescription: String? {
        switch self {
        case .microphonePermission: return "Allow Microphone in Settings → Permissions or turn it off in Recording Options."
        case .missingDisplay: return "The selected display is unavailable. Choose another screen or area."
        case .noPreviousArea: return "Capture an area first to use Last Area."
        case .invalidArea: return "This area no longer fits on the display. Choose a new area."
        case .alreadySelecting: return "Finish or cancel the current selection first."
        case .noWindows: return "There are no visible windows to capture."
        case .missingFrontWindow: return "The last app’s front window is unavailable. Bring the window you want to the front and try Window again."
        }
    }
}

@MainActor
struct CaptureDisplayImage {
    let display: SCDisplay
    let screen: NSScreen
    let image: CGImage

    var displayBounds: CGRect { CGRect(origin: .zero, size: display.frame.size) }

    // The picker and ScreenCaptureKit both use top-left coordinates. AppKit
    // and ScreenCaptureKit can describe a display with different global origins.
    func displayRect(fromView rect: CGRect) -> CGRect {
        rect.applying(CGAffineTransform(scaleX: displayBounds.width / screen.frame.width,
                                       y: displayBounds.height / screen.frame.height))
    }

    func cropped(_ area: CGRect) throws -> NSImage {
        let cropped = try CapturePixelCrop.image(image, displaySize: displayBounds.size, area: area)
        return FramebarImageInput.image(from: cropped, logicalSize: area.size)
    }
}

enum CapturePixelCrop {
    static func image(_ image: CGImage, displaySize: CGSize, area: CGRect) throws -> CGImage {
        guard displaySize.width.isFinite, displaySize.height.isFinite, displaySize.width > 0, displaySize.height > 0,
              area.origin.x.isFinite, area.origin.y.isFinite, area.size.width.isFinite, area.size.height.isFinite,
              area.size.width > 0, area.size.height > 0,
              CGRect(origin: .zero, size: displaySize).contains(area) else { throw CaptureFailure.invalidArea }
        let sx = CGFloat(image.width) / displaySize.width
        let sy = CGFloat(image.height) / displaySize.height
        let x = (area.minX * sx).rounded()
        let y = (area.minY * sy).rounded()
        let pixels = CGRect(x: x, y: y, width: (area.maxX * sx).rounded() - x,
                            height: (area.maxY * sy).rounded() - y)
        guard pixels.width >= 1, pixels.height >= 1, let cropped = image.cropping(to: pixels) else {
            throw CaptureFailure.invalidArea
        }
        return cropped
    }
}

@MainActor
enum CaptureEngine {
    static var areaPreset = CaptureAreaPreset.free
    private static var isSelecting = false
    private static var cancellationGeneration: UInt = 0
    private static var activePicker: CapturePicker?
    private static let lastAreaKey = "capture.lastArea.v1"

    static func capture(_ mode: StillMode, cursor: Bool, shadow: Bool,
                        permissions: CapturePermissions? = nil) async throws -> NSImage {
        let content = try await shareableContent(using: permissions)
        switch mode {
        case let .display(id):
            guard let id, let screen = NSScreen.screens.first(where: { screenID($0) == id }),
                  let display = content.displays.first(where: { $0.displayID == id }) else { throw CaptureFailure.missingDisplay }
            let frame = try await freeze(display, screen: screen, content: content, cursor: cursor)
            return FramebarImageInput.image(from: frame.image, logicalSize: frame.displayBounds.size)
        case .area:
            let defaults = UserDefaults.standard
            let previewEnabled = defaults.object(forKey: "overlayEnabled") == nil || defaults.bool(forKey: "overlayEnabled")
            let selection = try await choose(.area(areaPreset), content: content, cursor: cursor,
                                             restoreFocusOnAccept: !previewEnabled || defaults.bool(forKey: "autoCopy"))
            guard case let .area(frame, area) = selection else { throw CancellationError() }
            let image = try frame.cropped(area)
            UserDefaults.standard.set(["display": stableID(frame.display), "rect": NSStringFromRect(area)],
                                      forKey: lastAreaKey)
            return image
        case .lastArea:
            guard let saved = UserDefaults.standard.dictionary(forKey: lastAreaKey),
                  let id = saved["display"] as? String, let string = saved["rect"] as? String else {
                throw CaptureFailure.noPreviousArea
            }
            guard let display = content.displays.first(where: { stableID($0) == id }),
                  let screen = NSScreen.screens.first(where: { screenID($0) == display.displayID }) else {
                throw CaptureFailure.missingDisplay
            }
            let frame = try await freeze(display, screen: screen, content: content, cursor: cursor)
            return try frame.cropped(NSRectFromString(string))
        case let .window(target):
            guard let window = target?.resolve(in: content) else { throw CaptureFailure.missingFrontWindow }
            return try await captureWindow(window, cursor: cursor, shadow: shadow)
        }
    }

    /// A single display and a rectangle in that display's top-left logical points.
    static func selectRegion(preset: CaptureAreaPreset = .free) async throws -> (SCDisplay, CGRect) {
        let content = try await shareableContent()
        let choice = try await choose(.area(preset), content: content, cursor: false)
        guard case let .area(frame, area) = choice else { throw CancellationError() }
        return (frame.display, area)
    }

    static func captureTextRegion() async throws -> NSImage {
        let content = try await shareableContent()
        let choice = try await choose(.area(.free), content: content, cursor: false)
        guard case let .area(frame, area) = choice else { throw CancellationError() }
        return try frame.cropped(area)
    }

    static func selectWindow() async throws -> SCWindow {
        let content = try await shareableContent()
        return try await selectWindow(in: content)
    }

    private static func selectWindow(in content: any CaptureSources) async throws -> SCWindow {
        let windows = orderedWindows(in: content)
        guard !windows.isEmpty else { throw CaptureFailure.noWindows }
        let choice = try await choose(.window(windows), content: content, cursor: false)
        guard case let .window(window) = choice else { throw CancellationError() }
        return window
    }

    static func cancelSelection() {
        cancellationGeneration &+= 1
        activePicker?.cancel()
    }

    static func shareableContent(using permissions: CapturePermissions? = nil) async throws -> any CaptureSources {
        // This method is reached only from an explicit capture or region action.
        let generation = cancellationGeneration
        try Task.checkCancellation()
        let content = try await (permissions ?? .shared).shareableContent()
        try Task.checkCancellation()
        guard generation == cancellationGeneration else { throw CancellationError() }
        return content
    }

    fileprivate static func screenID(_ screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private static func stableID(_ display: SCDisplay) -> String {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display.displayID)?.takeRetainedValue() else {
            return String(display.displayID)
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private static func display(for screen: NSScreen, content: any CaptureSources) -> SCDisplay? {
        content.displays.first { $0.displayID == screenID(screen) }
    }

    static func desktopIcons(in content: any CaptureSources, hidden: Bool) -> [SCWindow] {
        guard hidden else { return [] }
        let iconLayer = Int(CGWindowLevelForKey(.desktopIconWindow))
        return content.windows.filter {
            $0.windowLayer == iconLayer && $0.owningApplication?.bundleIdentifier == "com.apple.finder"
        }
    }

    private static func freeze(_ display: SCDisplay, screen: NSScreen, content: any CaptureSources,
                               cursor: Bool) async throws -> CaptureDisplayImage {
        let pid = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter { $0.processID == pid }
        let icons = desktopIcons(in: content, hidden: UserDefaults.standard.bool(forKey: "hideCaptureDesktopIcons"))
        let filter: SCContentFilter
        if ownApps.isEmpty {
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == pid }
            filter = SCContentFilter(display: display, excludingWindows: ownWindows + icons)
        } else {
            filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: icons)
        }
        let scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.captureResolution = .best
        config.width = max(1, Int((filter.contentRect.width * scale).rounded()))
        config.height = max(1, Int((filter.contentRect.height * scale).rounded()))
        config.showsCursor = cursor
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return CaptureDisplayImage(display: display, screen: screen, image: image)
    }

    private static func choose(_ mode: CapturePickerMode, content: any CaptureSources,
                               cursor: Bool, restoreFocusOnAccept: Bool = true) async throws -> CaptureChoice {
        guard !isSelecting else { throw CaptureFailure.alreadySelecting }
        isSelecting = true
        let generation = cancellationGeneration
        defer { activePicker = nil; isSelecting = false }
        var frames: [CaptureDisplayImage] = []
        for screen in NSScreen.screens {
            guard let display = display(for: screen, content: content) else { continue }
            try Task.checkCancellation()
            guard generation == cancellationGeneration else { throw CancellationError() }
            frames.append(try await freeze(display, screen: screen, content: content, cursor: cursor))
        }
        guard !frames.isEmpty else { throw CaptureFailure.missingDisplay }
        guard generation == cancellationGeneration else { throw CancellationError() }
        try Task.checkCancellation()
        let picker = CapturePicker()
        activePicker = picker
        return try await withTaskCancellationHandler {
            try await picker.choose(mode, frames: frames, restoreFocusOnAccept: restoreFocusOnAccept)
        } onCancel: {
            Task { @MainActor in picker.cancel() }
        }
    }

    private static func orderedWindows(in content: any CaptureSources) -> [SCWindow] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let eligible = content.windows.filter {
            $0.isOnScreen && $0.owningApplication != nil && $0.owningApplication?.processID != ownPID &&
            $0.windowLayer >= 0 && $0.windowLayer < Int(CGWindowLevelForKey(.mainMenuWindow)) &&
            $0.frame.width >= 2 && $0.frame.height >= 2
        }
        // Core Graphics explicitly returns these IDs in front-to-back order.
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return eligible }
        let byID = Dictionary(uniqueKeysWithValues: eligible.map { ($0.windowID, $0) })
        return info.compactMap { row in
            guard let id = row[kCGWindowNumber as String] as? NSNumber else { return nil }
            return byID[id.uint32Value]
        }
    }

    static func captureWindow(_ window: SCWindow, cursor: Bool, shadow: Bool) async throws -> NSImage {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let image: CGImage
        if #available(macOS 26, *) {
            let config = SCScreenshotConfiguration()
            config.showsCursor = cursor
            config.ignoreShadows = !shadow
            config.ignoreClipping = true
            // The screenshot API chooses the window's native extent, including its shadow.
            let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
            guard let captured = output.sdrImage else { throw CaptureFailure.invalidArea }
            image = captured
        } else {
            let config = SCStreamConfiguration()
            config.captureResolution = .best
            let margin: CGFloat = shadow ? 128 : 0
            config.width = max(1, Int(ceil((filter.contentRect.width + margin) * scale)))
            config.height = max(1, Int(ceil((filter.contentRect.height + margin) * scale)))
            config.scalesToFit = false
            config.showsCursor = cursor
            config.ignoreShadowsSingleWindow = !shadow
            config.ignoreGlobalClipSingleWindow = true
            config.backgroundColor = NSColor.clear.cgColor
            let captured = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            image = shadow ? trimmingTransparentMargin(captured) : captured
        }
        return try await WindowBackdrop.apply(to: image, scale: scale, windowFrame: window.frame)
    }

    private static func trimmingTransparentMargin(_ image: CGImage) -> CGImage {
        let width = image.width, height = image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                                  CGBitmapInfo.byteOrder32Big.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            let row = bytes.advanced(by: context.bytesPerRow * y)
            var left = 0
            while left < width && row[left * 4 + 3] == 0 { left += 1 }
            guard left < width else { continue }
            var right = width - 1
            while right > left && row[right * 4 + 3] == 0 { right -= 1 }
            minX = min(minX, left); maxX = max(maxX, right)
            minY = min(minY, y); maxY = y
        }
        guard maxX >= minX else { return image }
        return image.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1,
                                         height: maxY - minY + 1)) ?? image
    }
}
