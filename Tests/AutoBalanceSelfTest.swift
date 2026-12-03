import CoreGraphics
import Foundation

enum AutoBalanceSelfTest {
    static func run() throws {
        let clear = CGColor(gray: 0, alpha: 0)
        let white = CGColor(gray: 1, alpha: 1)
        let ink = CGColor(gray: 0, alpha: 1)
        let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        func fixture(_ fill: CGColor, _ marks: [(CGRect, CGColor)]) throws -> CGImage {
            guard let ctx = CGContext(data: nil, width: 64, height: 96, bitsPerComponent: 8, bytesPerRow: 256,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: layout) else { throw Failure("fixture context") }
            ctx.setFillColor(fill)
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 96))
            for (rect, color) in marks {
                ctx.setFillColor(color)
                ctx.fill(rect)
            }
            guard let image = ctx.makeImage() else { throw Failure("fixture image") }
            return image
        }

        let subject = CGRect(x: 7, y: 66, width: 12, height: 18)
        // Original margins: 7 left, 45 right, 66 below, 12 above.
        let expected = CGRect(x: 0, y: 54, width: 26, height: 42)
        for background in [white, clear] {
            let source = try fixture(background, [(subject, ink)])
            guard EditorAutoBalance.balancedCrop(in: source) == expected else { throw Failure("uneven margins or inverted coordinates") }
            // Removal of excess margins is idempotent and the caller's source is intact.
            let topLeft = CGRect(x: expected.minX, y: 96 - expected.maxY, width: expected.width, height: expected.height)
            guard let cropped = source.cropping(to: topLeft), EditorAutoBalance.balancedCrop(in: cropped) == nil,
                  source.width == 64, source.height == 96 else { throw Failure("repeat balance") }
        }

        let faint = CGColor(srgbRed: 0.96, green: 0.96, blue: 0.96, alpha: 1)
        let withMark = try fixture(white, [(subject, ink), (CGRect(x: 60, y: 1, width: 1, height: 1), faint)])
        guard let balanced = EditorAutoBalance.balancedCrop(in: withMark),
              balanced.contains(CGPoint(x: 60.5, y: 1.5)), balanced.contains(subject) else { throw Failure("faint annotation was removed") }

        let blank = try fixture(white, [])
        let touchingCorners = try fixture(white, [(CGRect(x: 0, y: 0, width: 64, height: 10), ink)])
        guard EditorAutoBalance.balancedCrop(in: blank) == nil,
              EditorAutoBalance.balancedCrop(in: touchingCorners) == nil else { throw Failure("ambiguous border") }

        // Cropping in the editor removes an edge object. Detect only the pixels
        // inside that crop, even when the backing image has a different border.
        let existing = try fixture(white, [(subject, ink), (CGRect(x: 55, y: 0, width: 9, height: 96), ink)])
        guard let visible = existing.cropping(to: CGRect(x: 0, y: 0, width: 44, height: 96)),
              EditorAutoBalance.balancedCrop(in: visible) == expected else { throw Failure("outside pixels influenced result") }
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = "Auto Balance: " + message }
    }
}
