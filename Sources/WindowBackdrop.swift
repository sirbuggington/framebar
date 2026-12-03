import AppKit

enum WindowBackdrop {
    enum Mode: String, CaseIterable {
        case transparent, desktop, custom, solid

        var label: String {
            switch self {
            case .transparent: return "Transparent"
            case .desktop: return "Desktop wallpaper"
            case .custom: return "Custom image"
            case .solid: return "Solid color"
            }
        }

        func padding(_ stored: Int?) -> Int {
            guard let stored, stored >= 0 else { return self == .transparent ? 0 : 32 }
            return min(stored, 160)
        }
    }

    enum Failure: String, LocalizedError {
        case desktop = "The wallpaper for this display is unavailable as an image. Choose a custom image or another window background in Settings."
        case custom = "The custom window background is unavailable. Select a readable image again in Settings."
        case permission = "Framebar couldn’t save access to this image. Choose the file again in Settings."
        case size = "This window and its padding exceed the supported image size. Reduce the window size or padding."
        case render = "The window background couldn’t be rendered."
        var errorDescription: String? { rawValue }
    }

    static let defaultColor = "#D7E4EB"
    static let bookmarkKey = "windowBackdropBookmark"

    // Make a read-only app-scoped bookmark while the file picker's grant is active.
    static func selectCustomImage(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let bytes = try FramebarImageInput.fileData(at: url, limit: FramebarImageInput.maxFileBytes, tooLarge: .fileTooLarge)
            _ = try FramebarImageInput.inspect(bytes)
        } catch { throw Failure.custom }
        return try bookmark(for: url)
    }

    private static func bookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                        includingResourceValuesForKeys: [.nameKey], relativeTo: nil)
        } catch { throw Failure.permission }
    }

    static func customName(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        return URL.resourceValues(forKeys: [.nameKey], fromBookmarkData: data)?.name
    }

    @MainActor
    private static func wallpaper(for frame: CGRect) -> URL? {
        // SCWindow and CGDisplayBounds share a top-left global coordinate system.
        let matches = NSScreen.screens.compactMap { screen -> (NSScreen, CGFloat)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let overlap = frame.intersection(CGDisplayBounds(number.uint32Value))
            guard !overlap.isEmpty else { return nil }
            return (screen, overlap.width * overlap.height)
        }
        guard let screen = matches.max(by: { $0.1 < $1.1 })?.0 else { return nil }
        return NSWorkspace.shared.desktopImageURL(for: screen)
    }

    @MainActor
    static func apply(to window: CGImage, scale: CGFloat, windowFrame: CGRect,
                      defaults: UserDefaults = .standard,
                      desktopURL: (@MainActor (CGRect) -> URL?)? = nil) async throws -> NSImage {
        let mode = Mode(rawValue: defaults.string(forKey: "windowBackdropMode") ?? "") ?? .transparent
        let points = mode.padding((defaults.object(forKey: "windowBackdropPadding") as? NSNumber)?.intValue)
        guard scale.isFinite, scale > 0, scale <= 16 else { throw Failure.size }
        let padding = Int((CGFloat(points) * scale).rounded())
        func sized(_ cg: CGImage) -> NSImage {
            FramebarImageInput.image(from: cg, logicalSize: CGSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
        }
        if mode == .transparent && padding == 0 { return sized(window) }

        let savedBookmark = mode == .custom ? defaults.data(forKey: bookmarkKey) : nil
        let color = EditorInk.from(hex: defaults.string(forKey: "windowBackdropColor") ?? defaultColor)
        let ink = color?.nsColor.cgColor ?? NSColor.white.cgColor
        var wallpaperURL: URL?
        if mode == .desktop {
            guard let url = (desktopURL ?? wallpaper(for:))(windowFrame), url.isFileURL else { throw Failure.desktop }
            wallpaperURL = url
        }
        let url = wallpaperURL
        let work = Task.detached(priority: .userInitiated) { () throws -> (CGImage, Data?) in
            try Task.checkCancellation()
            var renewed: Data?
            let background: Background
            switch mode {
            case .transparent: background = .transparent
            case .solid: background = .color(ink)
            case .desktop:
                guard let url else { throw Failure.desktop }
                do { background = .photo(try FramebarImageInput.raster(at: url).cg) }
                catch { throw Failure.desktop }
            case .custom:
                guard let savedBookmark else { throw Failure.custom }
                do {
                    var stale = false
                    let file = try URL(resolvingBookmarkData: savedBookmark,
                                       options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                       relativeTo: nil, bookmarkDataIsStale: &stale)
                    let scoped = file.startAccessingSecurityScopedResource()
                    defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                    background = .photo(try FramebarImageInput.raster(at: file).cg)
                    if stale { renewed = try bookmark(for: file) }
                } catch { throw Failure.custom }
            }
            try Task.checkCancellation()
            return (try compose(window: window, padding: padding, background: background), renewed)
        }
        let (result, renewed) = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                       onCancel: { work.cancel() })
        try Task.checkCancellation()
        if let renewed, defaults.data(forKey: bookmarkKey) == savedBookmark { defaults.set(renewed, forKey: bookmarkKey) }
        return sized(result)
    }

    enum Background { case transparent, color(CGColor), photo(CGImage) }

    static func compose(window: CGImage, padding: Int, background: Background) throws -> CGImage {
        guard (0...2560).contains(padding) else { throw Failure.size }
        let width = window.width + 2 * padding, height = window.height + 2 * padding
        guard EditorSheet.validSize(CGSize(width: width, height: height)) else { throw Failure.size }
        let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space, bitmapInfo: layout) else { throw Failure.render }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.clear(bounds)
        switch background {
        case .transparent: break
        case .color(let color):
            ctx.setFillColor(color)
            ctx.fill(bounds)
        case .photo(let image):
            let factor = max(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
            let w = CGFloat(image.width) * factor, h = CGFloat(image.height) * factor
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h))
        }
        ctx.interpolationQuality = .none
        ctx.draw(window, in: CGRect(x: padding, y: padding, width: window.width, height: window.height))
        guard let image = ctx.makeImage() else { throw Failure.render }
        return image
    }
}
