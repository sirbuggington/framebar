import AppKit

enum WindowBackdropSelfTest {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ issue: String) { errorDescription = "Window background: " + issue }
    }

    @MainActor
    static func run() async throws {
        let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure("test color space") }
        func context(_ w: Int, _ h: Int) throws -> CGContext {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                                      space: space, bitmapInfo: layout) else { throw Failure("test surface") }
            return ctx
        }
        func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
            let ctx = try context(image.width, image.height)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let bytes = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure("pixel sample") }
            let offset = (image.height - 1 - y) * ctx.bytesPerRow + 4 * x
            return Array(UnsafeBufferPointer(start: bytes.advanced(by: offset), count: 4))
        }
        let window = try context(6, 4)
        window.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.5))
        window.fill(CGRect(x: 1, y: 1, width: 4, height: 2))
        window.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        window.fill(CGRect(x: 2, y: 1, width: 2, height: 1))
        guard let subject = window.makeImage() else { throw Failure("window fixture") }

        let suite = "FramebarBackdropTest." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw Failure("test preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let frame = CGRect(x: -60, y: 21, width: 3, height: 2)
        let original = try await WindowBackdrop.apply(to: subject, scale: 2, windowFrame: frame, defaults: defaults)
        guard original.size == CGSize(width: 3, height: 2),
              let plain = original.cgImage(forProposedRect: nil, context: nil, hints: nil),
              plain.width == 6, plain.height == 4,
              try pixel(plain, 0, 0)[3] == 0, try (127...128).contains(pixel(plain, 1, 1)[3]) else {
            throw Failure("default transparency, shadow or logical dimensions")
        }

        let clear = try WindowBackdrop.compose(window: subject, padding: 2, background: .transparent)
        guard clear.width == 10, clear.height == 8, try pixel(clear, 0, 0)[3] == 0,
              try (127...128).contains(pixel(clear, 3, 3)[3]), try pixel(clear, 4, 3) == [255, 0, 0, 255] else {
            throw Failure("transparent padding or foreground moved")
        }
        defaults.set("solid", forKey: "windowBackdropMode")
        defaults.set("#FFFFFF", forKey: "windowBackdropColor")
        defaults.set(2, forKey: "windowBackdropPadding")
        let solid = try await WindowBackdrop.apply(to: subject, scale: 2, windowFrame: frame, defaults: defaults)
        guard solid.size == CGSize(width: 7, height: 6),
              let cg = solid.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cg.width == 14, cg.height == 12, try pixel(cg, 0, 0) == [255, 255, 255, 255],
              try (126...129).contains(pixel(cg, 5, 5)[0]), try pixel(cg, 6, 5) == [255, 0, 0, 255] else {
            throw Failure("Retina padding or source-over shadow")
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: url) }
        let photo = try context(28, 12)
        photo.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        photo.fill(CGRect(x: 0, y: 0, width: 28, height: 12))
        photo.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        photo.fill(CGRect(x: 7, y: 0, width: 14, height: 12))
        guard let picture = photo.makeImage() else { throw Failure("generated wallpaper") }
        try EditorRenderer.png(picture).write(to: url)
        defaults.set("desktop", forKey: "windowBackdropMode")
        var requestedFrame: CGRect?
        let wallpaper = try await WindowBackdrop.apply(to: subject, scale: 2, windowFrame: frame, defaults: defaults) { selection in
            requestedFrame = selection
            return url
        }
        guard requestedFrame == frame, let styled = wallpaper.cgImage(forProposedRect: nil, context: nil, hints: nil),
              try pixel(styled, 0, 0) == [0, 0, 255, 255],
              try pixel(styled, 13, 11) == [0, 0, 255, 255],
              try pixel(styled, 6, 5) == [255, 0, 0, 255] else { throw Failure("wallpaper aspect fill or centering") }
        do {
            _ = try await WindowBackdrop.apply(to: subject, scale: 2, windowFrame: frame, defaults: defaults) { _ in nil }
            throw Failure("unavailable wallpaper accepted")
        } catch WindowBackdrop.Failure.desktop {}
        defaults.set("custom", forKey: "windowBackdropMode")
        do {
            _ = try await WindowBackdrop.apply(to: subject, scale: 2, windowFrame: frame, defaults: defaults)
            throw Failure("missing custom bookmark accepted")
        } catch WindowBackdrop.Failure.custom {}
    }
}
