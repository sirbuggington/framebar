import AppKit
import AVFoundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct OverlayMedia {
    let image: NSImage?
    let pixels: CGSize
    let detail: String
    let movie: Bool

    static func read(_ url: URL, limit: Int) async -> OverlayMedia {
        let type = UTType(filenameExtension: url.pathExtension)
        let isMovie = type?.conforms(to: .movie) == true
        guard url.isFileURL else {
            return OverlayMedia(image: nil, pixels: .zero, detail: "", movie: isMovie)
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        if isMovie {
            guard let asset = try? LocalMovieAsset.open(url) else {
                return OverlayMedia(image: nil, pixels: .zero, detail: bytes, movie: true)
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: limit, height: limit)
            let frame = try? await generator.image(at: .zero).image
            let duration = (try? await asset.load(.duration))?.seconds
            let time = duration.flatMap { seconds -> String? in
                guard seconds >= 0, let whole = Int(exactly: seconds.rounded(.down)) else { return nil }
                return "\(whole / 60):" + String(format: "%02d", whole % 60)
            }
            let pixels = frame.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
            return OverlayMedia(image: frame.map { NSImage(cgImage: $0, size: .zero) }, pixels: pixels,
                                detail: [time, bytes].compactMap { $0 }.joined(separator: "  ·  "), movie: true)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return OverlayMedia(image: nil, pixels: .zero, detail: bytes, movie: false)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        var width = (properties?[kCGImagePropertyPixelWidth] as? Int) ?? frame?.width ?? 0
        var height = (properties?[kCGImagePropertyPixelHeight] as? Int) ?? frame?.height ?? 0
        if let orientation = properties?[kCGImagePropertyOrientation] as? Int, (5...8).contains(orientation) {
            swap(&width, &height)
        }
        let detail = width > 0 && height > 0 ? "\(width) × \(height)  ·  \(bytes)" : bytes
        return OverlayMedia(image: frame.map { NSImage(cgImage: $0, size: .zero) },
                            pixels: CGSize(width: width, height: height), detail: detail, movie: false)
    }
}

private struct OverlayPreferences: Equatable {
    let enabled: Bool
    let duration: Double
    let corner: String
    let size: CGSize

    init(_ defaults: UserDefaults) {
        enabled = defaults.object(forKey: "overlayEnabled") == nil || defaults.bool(forKey: "overlayEnabled")
        duration = defaults.object(forKey: "overlayDuration") == nil ? 8 : defaults.double(forKey: "overlayDuration")
        corner = defaults.string(forKey: "overlayCorner") ?? "bottomRight"
        switch defaults.string(forKey: "overlaySize") {
        case "compact": size = CGSize(width: 224, height: 185)
        case "large": size = CGSize(width: 344, height: 265)
        default: size = CGSize(width: 282, height: 219)
        }
    }
}

@MainActor
final class OverlayController: NSObject {
    private let onAction: (String, URL) -> Void
    private let defaults: UserDefaults
    private let appFocus = CaptureAppFocus()
    var previousApp: (() -> NSRunningApplication?)?
    private var card: OverlayCardModel?
    private var queuedPreview: (url: URL, explicitlyRequested: Bool, focus: Bool)?
    private var lastURL: URL?
    private var preview: OverlayPreviewPanel?
    private var previewScreen: NSScreen?
    private var loadPreview: Task<Void, Never>?
    private var dismissTimer: Timer?
    private var deactivateObserver: NSObjectProtocol?
    private var wantsPreview = false
    private var hovering = false
    private var showingRequestedPreview = false
    private var settings: OverlayPreferences
    private var hiddenBySettings = false
    private var captureDepth = 0
    private var pins: [OverlayPinPanel] = []
    private(set) var isPreviewTemporarilyHidden = false
    var isPreviewVisible: Bool { preview?.isVisible == true }
    private var canShowCard: Bool { captureDepth == 0 && !isPreviewTemporarilyHidden && !hiddenBySettings }
    var canTogglePreviewVisibility: Bool {
        captureDepth == 0 && (isPreviewVisible || isPreviewTemporarilyHidden)
    }

    init(defaults: UserDefaults = .standard, onAction: @escaping (String, URL) -> Void) {
        self.defaults = defaults
        self.settings = OverlayPreferences(defaults)
        self.onAction = onAction
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    deinit {
        if let deactivateObserver { NotificationCenter.default.removeObserver(deactivateObserver) }
    }

    func present(_ url: URL, explicitlyRequested: Bool = false, focus: Bool = false) {
        guard url.isFileURL else { return }
        settings = OverlayPreferences(defaults)
        if explicitlyRequested { isPreviewTemporarilyHidden = false }
        if let card, !isPreviewTemporarilyHidden,
           card.linkState.inProgress || (showingRequestedPreview && !explicitlyRequested && !hiddenBySettings) {
            if explicitlyRequested || (settings.enabled && queuedPreview?.explicitlyRequested != true) {
                queuedPreview = (url, explicitlyRequested, focus)
            }
        } else if explicitlyRequested || settings.enabled {
            displayPreview(url, explicitlyRequested: explicitlyRequested, focus: focus)
        } else {
            dismissPreview()
        }
        lastURL = url
        defaults.set(url.path, forKey: "overlayLastPreviewPath")
    }

    @discardableResult
    func restore(fallback: URL? = nil) -> Bool {
        let previous = defaults.string(forKey: "overlayLastPreviewPath").map { URL(fileURLWithPath: $0) }
        for case let url? in [lastURL, previous, fallback] {
            if restore(url) { return true }
        }
        return false
    }

    @discardableResult
    func restore(_ url: URL) -> Bool {
        guard url.isFileURL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        settings = OverlayPreferences(defaults)
        lastURL = url
        defaults.set(url.path, forKey: "overlayLastPreviewPath")
        isPreviewTemporarilyHidden = false
        displayPreview(url, focus: true)
        return wantsPreview
    }

    @discardableResult
    func togglePreviewVisibility(fallback: URL? = nil) -> Bool {
        guard canTogglePreviewVisibility else { return false }
        if isPreviewTemporarilyHidden {
            isPreviewTemporarilyHidden = false
            if wantsPreview, let preview, let lastURL,
               (try? lastURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                hiddenBySettings = false
                hovering = false
                preview.orderFrontRegardless()
                scheduleDismiss()
                return true
            }
            dismissPreview()
            return restore(fallback: fallback)
        } else {
            isPreviewTemporarilyHidden = true
            dismissTimer?.invalidate()
            preview?.orderOut(nil)
        }
        return true
    }

    func preferencesChanged() {
        let old = settings
        settings = OverlayPreferences(defaults)
        guard old != settings, let preview else { return }
        if old.size != settings.size { preview.setContentSize(settings.size) }
        if let screen = previewScreen, old.size != settings.size || old.corner != settings.corner {
            positionPreview(on: screen)
        }
        if old.enabled != settings.enabled {
            hiddenBySettings = !settings.enabled
            hovering = false
            if canShowCard { preview.orderFrontRegardless() } else { preview.orderOut(nil) }
        }
        if old.duration != settings.duration || old.enabled != settings.enabled { scheduleDismiss() }
    }

    func hide() {
        captureDepth += 1
        guard captureDepth == 1 else { return }
        dismissTimer?.invalidate()
        preview?.orderOut(nil)
        pins.forEach { $0.orderOut(nil) }
    }

    func endCapture() {
        guard captureDepth > 0 else { return }
        captureDepth -= 1
        guard captureDepth == 0 else { return }
        pins.forEach { $0.orderFrontRegardless() }
        if wantsPreview, canShowCard {
            preview?.orderFrontRegardless()
            hovering = false
            scheduleDismiss()
        }
    }

    func pin(_ url: URL) {
        let screen = targetScreen
        Task { [weak self] in
            let media = await OverlayMedia.read(url, limit: 4096)
            guard let self, let image = media.image, media.pixels.width > 0, media.pixels.height > 0,
                  let target = screen ?? self.targetScreen else { return }
            let panel = OverlayPinPanel(image: image, pixels: media.pixels, title: url.lastPathComponent,
                                        screen: target, index: self.pins.count)
            panel.onClose = { [weak self, weak panel] in self?.pins.removeAll { $0 === panel } }
            self.pins.append(panel)
            if self.captureDepth == 0 { panel.orderFrontRegardless() }
        }
    }

    func unlockPins() {
        for panel in pins { panel.setLocked(false) }
    }

    private var targetScreen: NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    func showShareCard(for url: URL) -> OverlayCardModel? {
        if let card, wantsPreview, !hiddenBySettings, !isPreviewTemporarilyHidden,
           card.url == url || card.linkState.inProgress { return card }
        // History can request a link even when automatic corner previews are disabled.
        isPreviewTemporarilyHidden = false
        lastURL = url
        settings = OverlayPreferences(defaults)
        displayPreview(url)
        return card
    }

    func updateLink(_ state: CornerLinkState, for original: OverlayCardModel) {
        guard let card, card === original else { return }
        card.linkState = state
        if !state.inProgress, queuedPreview?.explicitlyRequested == true {
            dismissAndShowQueuedPreview()
        } else { scheduleDismiss() }
    }

    private func displayPreview(_ url: URL, explicitlyRequested: Bool = false, focus: Bool = false) {
        dismissPreview()
        guard let screen = targetScreen else { return }
        showingRequestedPreview = explicitlyRequested
        wantsPreview = true
        hiddenBySettings = false
        previewScreen = screen
        let size = settings.size
        let panel = OverlayPreviewPanel(contentRect: CGRect(origin: .zero, size: size),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
        panel.title = "Framebar capture preview"
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.configureForOverlay()
        preview = panel
        panel.onSwipeDismiss = { [weak self, weak panel] in
            guard let self, self.preview === panel else { return }
            self.dismissAndShowQueuedPreview(restoreFocus: true)
        }
        let model = OverlayCardModel(url: url,
            action: { [weak self] action in
                self?.performCardAction(action, url: url, fromKeyboard: false)
            }, hover: { [weak self, weak panel] inside in
                guard let self, self.preview === panel else { return }
                self.hovering = inside
                self.scheduleDismiss()
            })
        card = model
        panel.offersStillActions = model.offersStillActions
        panel.onFocusChange = { [weak model] focused in
            model?.isFocused = focused
        }
        panel.onKeyAction = { [weak self, weak panel] action in
            guard let self, self.preview === panel else { return false }
            self.performCardAction(action, url: url, fromKeyboard: true)
            return true
        }
        let host = NSHostingView(rootView: OverlayCard(model: model))
        host.sizingOptions = []
        panel.contentView = host
        panel.setContentSize(size)
        positionPreview(on: screen)
        if canShowCard {
            if focus && NSApp.activationPolicy() != .prohibited {
                appFocus.take(fallback: previousApp?())
                panel.makeKeyAndOrderFront(nil)
                startDeactivateMonitoring()
            } else {
                panel.orderFrontRegardless()
            }
        }
        scheduleDismiss()
        refreshMedia(model)
    }

    private func performCardAction(_ action: String, url: URL, fromKeyboard: Bool) {
        if action == "dismiss" {
            dismissAndShowQueuedPreview(restoreFocus: true)
            return
        }
        if action == "copy" {
            onAction("copy", url)
            card?.markCopied()
            if fromKeyboard || preview?.isKeyWindow == true {
                stopDeactivateMonitoring()
                appFocus.restore()
                if settings.duration > 0 {
                    scheduleDismiss(after: min(1.0, settings.duration))
                }
            }
            return
        }
        if action == "open" {
            appFocus.forget()
            dismissAndShowQueuedPreview(restoreFocus: false)
            onAction("open", url)
            return
        }
        if action == "save" || action == "share" {
            appFocus.forget()
        } else if fromKeyboard {
            stopDeactivateMonitoring()
            appFocus.restore()
        }
        onAction(action, url)
    }

    private func startDeactivateMonitoring() {
        stopDeactivateMonitoring()
        deactivateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: NSApp, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !NSApp.isActive else { return }
                self.appFocus.forget()
                self.card?.isFocused = false
                self.stopDeactivateMonitoring()
            }
        }
    }

    private func stopDeactivateMonitoring() {
        if let deactivateObserver {
            NotificationCenter.default.removeObserver(deactivateObserver)
            self.deactivateObserver = nil
        }
    }

    func refreshMedia(_ model: OverlayCardModel) {
        guard card === model else { return }
        loadPreview?.cancel()
        let url = model.url
        let version = SharingFileVersion.read(url)
        model.version = version
        model.media = nil
        loadPreview = Task { [weak model] in
            let media = await OverlayMedia.read(url, limit: 960)
            guard !Task.isCancelled else { return }
            if version == SharingFileVersion.read(url) { model?.media = media }
        }
    }

    private func dismissAndShowQueuedPreview(restoreFocus: Bool = false) {
        let next = queuedPreview
        let shouldRestore = restoreFocus && next == nil
        dismissPreview(restoreFocus: shouldRestore)
        if let next, next.explicitlyRequested || settings.enabled {
            present(next.url, explicitlyRequested: next.explicitlyRequested, focus: next.focus)
        }
    }

    private func dismissPreview(restoreFocus: Bool = false) {
        queuedPreview = nil
        showingRequestedPreview = false
        wantsPreview = false
        hovering = false
        stopDeactivateMonitoring()
        dismissTimer?.invalidate()
        dismissTimer = nil
        loadPreview?.cancel()
        loadPreview = nil
        preview?.orderOut(nil)
        preview = nil
        card = nil
        if restoreFocus { appFocus.restore() } else { appFocus.forget() }
    }

    private func scheduleDismiss(after overrideDuration: Double? = nil) {
        dismissTimer?.invalidate()
        guard wantsPreview, !hovering, canShowCard, card?.linkState.inProgress != true else { return }
        let duration = overrideDuration ?? settings.duration
        guard duration.isFinite, duration > 0 else { return }
        dismissTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissAndShowQueuedPreview(restoreFocus: true) }
        }
    }

    private func positionPreview(on screen: NSScreen) {
        guard let panel = preview else { return }
        let rect = screen.visibleFrame
        let corner = settings.corner
        let left = corner == "bottomLeft" || corner == "topLeft"
        let top = corner == "topLeft" || corner == "topRight"
        panel.setFrameOrigin(CGPoint(x: left ? rect.minX + 16 : rect.maxX - panel.frame.width - 16,
                                     y: top ? rect.maxY - panel.frame.height - 16 : rect.minY + 16))
    }

    @objc private func screensChanged() {
        let screens = NSScreen.screens
        guard let fallback = targetScreen else { return }
        let active = screens.first { $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber ==
            previewScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber } ?? fallback
        previewScreen = active
        positionPreview(on: active)
        for pin in pins where !screens.contains(where: { $0.visibleFrame.intersects(pin.frame) }) {
            pin.setFrameOrigin(CGPoint(x: fallback.visibleFrame.midX - pin.frame.width / 2,
                                       y: fallback.visibleFrame.midY - pin.frame.height / 2))
        }
    }
}

extension NSPanel {
    func configureForOverlay() {
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .none
        animationBehavior = .utilityWindow
    }
}
