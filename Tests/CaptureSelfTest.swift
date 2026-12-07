import Foundation
import CoreGraphics

enum CaptureSelfTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func run() throws {
        func window(_ id: UInt32, owner: pid_t, layer: Int = 0, alpha: Double = 1, width: CGFloat = 200,
                    height: CGFloat = 200) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: owner,
             kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: ["Width": width, "Height": height]]
        }
        let rows = [window(1, owner: 200), window(2, owner: 100, layer: Int(CGWindowLevelForKey(.popUpMenuWindow))), window(3, owner: 100, alpha: 0),
                    window(4, owner: 100, width: 1), window(5, owner: 100), window(6, owner: 100)]
        guard FrontWindowTarget.firstWindowID(for: 100, in: rows) == 5,
              FrontWindowTarget.firstWindowID(for: 300, in: rows) == nil,
              FrontWindowTarget.firstWindowID(for: 100, in: [window(7, owner: 100, layer: 3)] + rows) == 7 else {
            throw Failure(message: "Window capture must use the last app’s front visible document window.")
        }
        // A Split View divider (13 × 982 pt) or tooltip in front of the app’s window must not win,
        // but a lone strip is still capturable.
        let divider = window(8, owner: 100, width: 13, height: 982), tooltip = window(9, owner: 100, layer: 19, width: 142, height: 18)
        guard FrontWindowTarget.firstWindowID(for: 100, in: [divider, tooltip] + rows) == 5,
              FrontWindowTarget.firstWindowID(for: 100, in: [divider]) == 8 else {
            throw Failure(message: "Window capture must skip Split View dividers and other thin strips.")
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        func pixel(_ x: Int, _ y: Int) -> [UInt8] {
            [UInt8(5 + x * 25), UInt8(3 + y * 35), (x + y).isMultiple(of: 2) ? 0 : 255, 255]
        }
        // The checkerboard distinguishes adjacent pixels. The other channels
        // encode their column and row so a vertical flip cannot pass.
        let bytes = (0..<6).flatMap { y in (0..<8).flatMap { x in pixel(x, y) } }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let source = CGImage(width: 8, height: 6, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32,
                                   space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: format), provider: provider,
                                   decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure(message: "Could not construct the capture checkerboard.")
        }

        let retina = CGSize(width: 4, height: 3)
        func checkCrop(_ area: CGRect, display: CGSize, x: Int, y: Int, w: Int, h: Int) throws {
            let image = try CapturePixelCrop.image(source, displaySize: display, area: area)
            guard image.width == w, image.height == h,
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: colorSpace, bitmapInfo: format),
                  let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else {
                throw Failure(message: "Unexpected cropped dimensions for \(area).")
            }
            ctx.interpolationQuality = .none
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            for row in 0..<h {
                for column in 0..<w {
                    let i = row * ctx.bytesPerRow + column * 4
                    let actual = Array(UnsafeBufferPointer(start: data.advanced(by: i), count: 4))
                    guard actual == pixel(x + column, y + row) else {
                        throw Failure(message: "Capture picked the wrong pixel at column \(column), row \(row) of \(area).")
                    }
                }
            }
        }
        try checkCrop(CGRect(x: 0.5, y: 1, width: 2, height: 1.5), display: retina, x: 1, y: 2, w: 4, h: 3)
        try checkCrop(CGRect(x: 0.26, y: 0.74, width: 1.5, height: 1.52), display: retina, x: 1, y: 1, w: 3, h: 4)
        try checkCrop(CGRect(x: 3.5, y: 2.5, width: 0.5, height: 0.5), display: retina, x: 7, y: 5, w: 1, h: 1)
        try checkCrop(CGRect(x: 1, y: 0, width: 3, height: 1), display: CGSize(width: 8, height: 6), x: 1, y: 0, w: 3, h: 1)
        try checkCrop(CGRect(x: 1, y: 1, width: 2, height: 1), display: CGSize(width: 4, height: 2), x: 2, y: 3, w: 4, h: 3)

        let invalid = [CGRect(x: -0.1, y: 0, width: 1, height: 1), CGRect(x: 0, y: -1, width: 1, height: 1),
                       CGRect(x: 3.5, y: 0, width: 1, height: 1), CGRect(x: 0, y: 2.5, width: 1, height: 1),
                       CGRect.zero, CGRect(x: 0, y: 0, width: 0.1, height: 0.1),
                       CGRect(x: 2, y: 1, width: -1, height: 1), CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1)]
        for area in invalid {
            do {
                _ = try CapturePixelCrop.image(source, displaySize: retina, area: area)
                throw Failure(message: "Capture accepted an invalid crop: \(area).")
            } catch CaptureFailure.invalidArea {}
        }

        let display = CGSize(width: 200, height: 150), backing = CGSize(width: 400, height: 300)
        func move(_ key: UInt16, from point: CGPoint, coarse: Bool = false, fixed: CGRect? = nil) -> CGPoint? {
            CaptureArrow(rawValue: key)?.move(point, coarse: coarse, viewSize: display, pixelSize: backing, fixedArea: fixed)
        }
        let center = CGPoint(x: 50, y: 20)
        guard move(123, from: center) == CGPoint(x: 49.5, y: 20),
              move(124, from: center, coarse: true) == CGPoint(x: 55, y: 20),
              move(125, from: center) == CGPoint(x: 50, y: 20.5),
              move(126, from: center, coarse: true) == CGPoint(x: 50, y: 15),
              move(123, from: .zero, coarse: true) == .zero,
              move(125, from: CGPoint(x: 0, y: 149), coarse: true) == CGPoint(x: 0, y: 150),
              move(124, from: .zero, fixed: CGRect(x: 0, y: 0, width: 3.5, height: 2.5)) == CGPoint(x: 2, y: 1),
              move(48, from: center) == nil else {
            throw Failure(message: "Keyboard selection did not move by the expected screen pixels.")
        }
    }
}
