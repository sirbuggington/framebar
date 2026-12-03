import AppKit

@MainActor
enum FrameEffectsSelfTest {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = "Frame effects: " + message }
    }

    static func run() throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let size = CGSize(width: 96, height: 72)
        func raster(_ draw: (CGContext) -> Void) throws -> EditorRaster {
            guard let ctx = CGContext(data: nil, width: 96, height: 72, bitsPerComponent: 8, bytesPerRow: 384,
                                      space: space, bitmapInfo: layout) else { throw Failure("fixture context") }
            draw(ctx)
            guard let image = ctx.makeImage() else { throw Failure("fixture image") }
            return EditorRaster(image)
        }
        func render(_ sheet: EditorSheet) throws -> CGImage {
            guard let image = EditorRenderer.render(sheet) else { throw Failure("render failed") }
            return image
        }
        // Test points use the editor's bottom-left coordinates.
        func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [UInt8] {
            let point = CGRect(x: x, y: image.height - y - 1, width: 1, height: 1)
            guard let sample = image.cropping(to: point),
                  let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: space, bitmapInfo: layout), let data = ctx.data else { throw Failure("pixel read") }
            ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return withExtendedLifetime(ctx) { Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 4)) }
        }

        var framed = EditorSheet(base: try raster { ctx in
            ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: 42, y: 30, width: 12, height: 12))
        })
        framed.padding = 16
        framed.backdrop = .photo
        framed.backgroundImage = try raster { ctx in
            ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.7, blue: 0.2, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        let photo = try render(framed)
        let green = try pixel(photo, 2, 2)
        guard green[1] > 170, try pixel(photo, 32, 40) == green,
              try pixel(photo, 64, 52) == [255, 0, 0, 255] else { throw Failure("photo hidden behind transparent screenshot pixels") }

        framed.backdrop = .midnight
        let gradient = try render(framed)
        let center = try pixel(gradient, 32, 40)
        guard center[0] < 60, center[2] > center[0], center[3] == 255 else { throw Failure("gradient hidden behind transparent pixels") }

        framed.backdrop = .clear
        let transparent = try render(framed)
        let shadow = try pixel(transparent, 63, 45)
        guard try pixel(transparent, 32, 40) == [0, 0, 0, 0], (1..<160).contains(shadow[3]),
              shadow.prefix(3).allSatisfy({ $0 < 4 }) else { throw Failure("transparent export lost its silhouette shadow") }

        var sheet = EditorSheet(base: try raster { ctx in
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(origin: .zero, size: size))
        })
        var opaqueCard = sheet
        opaqueCard.backdrop = .clear
        opaqueCard.padding = 16
        let outside = try pixel(render(opaqueCard), 64, 15)
        guard (1..<160).contains(outside[3]), outside.prefix(3).allSatisfy({ $0 < 4 }) else {
            throw Failure("the rounded card clipped its exterior shadow")
        }
        func spot(_ x: Int, _ y: Int) -> EditorMark {
            EditorMark(tool: .spotlight, points: [CGPoint(x: x, y: y), CGPoint(x: x + 20, y: y + 20)],
                       ink: .init(r: 0, g: 0, b: 0), weight: 1)
        }
        sheet.marks = [spot(8, 8)]
        let one = try render(sheet)
        let dim = try pixel(one, 2, 2)
        guard (80...114).contains(dim[0]) else { throw Failure("single spotlight dim level") }
        let white: [UInt8] = [255, 255, 255, 255]
        for (x, y) in [(47, 34), (21, 16)] {
            sheet.marks = [spot(8, 8), spot(x, y)]
            let both = try render(sheet)
            guard try pixel(both, 11, 13) == white, try pixel(both, x + 18, y + 18) == white,
                  try pixel(both, 2, 2) == dim else { throw Failure("spotlight holes or shared dim level") }
            if x == 21, try pixel(both, 24, 20) != white { throw Failure("overlapping spotlights darkened their intersection") }
        }
        let previous = sheet.marks
        var clipped = spot(10, 10)
        clipped.clip = CGRect(x: 4, y: 4, width: 18, height: 22)
        sheet.marks = [clipped]
        let partial = try render(sheet)
        guard try pixel(partial, 1, 1) == white, try pixel(partial, 6, 7) == dim,
              try pixel(partial, 15, 15) == white else { throw Failure("spotlight escaped an earlier crop") }
        sheet.marks = previous
        // Protected pixels remain opaque black inside a spotlight.
        sheet.marks.insert(EditorMark(tool: .redact, points: [CGPoint(x: 10, y: 10), CGPoint(x: 15, y: 15)],
                                      ink: .init(r: 1, g: 0, b: 0), weight: 1), at: 1)
        guard try pixel(render(sheet), 12, 12) == [0, 0, 0, 255] else { throw Failure("spotlight exposed redacted pixels") }
    }
}
