import Foundation
import CoreGraphics

enum OverlaySelfTest {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static func run() throws {
        var swipe = OverlayDismissSwipe()
        func scroll(_ x: CGFloat, _ y: CGFloat, _ time: Double, begins: Bool = false, precise: Bool = true) -> Bool {
            swipe.consume(x: x, y: y, at: time, begins: begins, precise: precise)
        }
        guard !scroll(31, 1, 0, begins: true), scroll(30, 2, 0.1),
              scroll(-66, 1, 0.2, begins: true), !scroll(65, 60, 0.3, begins: true),
              !scroll(40, 0, 0.4, begins: true), !scroll(25, 0, 1),
              !scroll(3, 0, 2, begins: true, precise: false), scroll(2, 0, 2.1, precise: false) else {
            throw Failure(errorDescription: "Horizontal, diagonal, separated or tilt-wheel preview gestures were misclassified.")
        }
        let screen = CGRect(x: -1440, y: 38, width: 1440, height: 900)
        let retina = OverlayPinGeometry.initialFrame(pixels: CGSize(width: 400, height: 200), visible: screen, backingScale: 2, index: 2)
        let standard = OverlayPinGeometry.initialFrame(pixels: CGSize(width: 400, height: 200), visible: screen, backingScale: 1, index: 2)
        guard retina.size == CGSize(width: 200, height: 100), standard.size == CGSize(width: 400, height: 200),
              screen.contains(retina), screen.contains(standard) else {
            throw Failure(errorDescription: "Opening a pin lost its native pixel scale or display position.")
        }
        let narrow = OverlayPinGeometry.initialFrame(pixels: CGSize(width: 3, height: 12000), visible: screen, backingScale: 2, index: 5)
        let wide = OverlayPinGeometry.initialFrame(pixels: CGSize(width: 12000, height: 3), visible: screen, backingScale: 2, index: 5)
        guard narrow.width >= 86, wide.height >= 35, screen.contains(narrow), screen.contains(wide) else {
            throw Failure(errorDescription: "An extreme-aspect pin clipped its controls or exceeded its display.")
        }
        let partial = CGRect(x: screen.minX - 48, y: screen.minY + 90, width: 300, height: 150)
        let enlarged = OverlayPinGeometry.resizedFrame(from: partial, factor: 1.2, aspect: 2, maximum: screen.size)
        guard enlarged.minX == partial.minX, enlarged.maxY == partial.maxY, enlarged.size == CGSize(width: 360, height: 180) else {
            throw Failure(errorDescription: "Resizing a partly offscreen pin shifted its stationary corner.")
        }
    }
}
