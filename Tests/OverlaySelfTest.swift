import AppKit
import Foundation
import CoreGraphics
import SwiftUI

@MainActor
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
        try previewKeyboardShortcuts()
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

    private static func previewKeyboardShortcuts() throws {
        guard OverlayPreviewKey.action(characters: "c", keyCode: 8, modifiers: [], offersStillActions: true) == "copy",
              OverlayPreviewKey.action(characters: "c", keyCode: 8, modifiers: .command, offersStillActions: false) == "copy",
              OverlayPreviewKey.action(characters: "c", keyCode: 8, modifiers: .control, offersStillActions: true) == nil,
              OverlayPreviewKey.action(characters: "\u{1b}", keyCode: 53, modifiers: [], offersStillActions: true) == "dismiss",
              OverlayPreviewKey.action(characters: "w", keyCode: 13, modifiers: .command, offersStillActions: true) == "dismiss",
              OverlayPreviewKey.action(characters: "\r", keyCode: 36, modifiers: [], offersStillActions: true) == "open",
              OverlayPreviewKey.action(characters: " ", keyCode: 49, modifiers: [], offersStillActions: true) == "open",
              OverlayPreviewKey.action(characters: "e", keyCode: 14, modifiers: [], offersStillActions: true) == "open",
              OverlayPreviewKey.action(characters: "s", keyCode: 1, modifiers: [], offersStillActions: true) == "save",
              OverlayPreviewKey.action(characters: "s", keyCode: 1, modifiers: .command, offersStillActions: true) == "save",
              OverlayPreviewKey.action(characters: "u", keyCode: 32, modifiers: [], offersStillActions: true) == "share",
              OverlayPreviewKey.action(characters: "p", keyCode: 35, modifiers: [], offersStillActions: true) == "pin",
              OverlayPreviewKey.action(characters: "p", keyCode: 35, modifiers: [], offersStillActions: false) == nil,
              OverlayPreviewKey.action(characters: "t", keyCode: 17, modifiers: [], offersStillActions: true) == "ocr",
              OverlayPreviewKey.action(characters: "t", keyCode: 17, modifiers: [], offersStillActions: false) == nil else {
            throw Failure(errorDescription: "Preview shortcut mapping missed an expected key or allowed an unavailable action.")
        }

        let panel = OverlayPreviewPanel(contentRect: CGRect(x: 0, y: 0, width: 220, height: 180),
                                        styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        var received: [String] = []
        panel.onKeyAction = { received.append($0); return true }

        func send(_ text: String, code: UInt16, flags: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                               windowNumber: panel.windowNumber, context: nil, characters: text,
                                               charactersIgnoringModifiers: text, isARepeat: repeated, keyCode: code) else {
                throw Failure(errorDescription: "Could not create a preview key event.")
            }
            panel.sendEvent(event)
        }

        // Hidden preview ignores key events; visible preview handles c, ⌘C, and Esc once each.
        try send("c", code: 8)
        guard received.isEmpty else { throw Failure(errorDescription: "A hidden preview accepted a keyboard shortcut.") }

        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try send("c", code: 8)
        try send("c", code: 8, repeated: true)
        try send("c", code: 8, flags: .command)
        try send("\u{1b}", code: 53)
        guard received == ["copy", "copy", "dismiss"] else {
            throw Failure(errorDescription: "Preview panel dispatched unexpected keyboard actions: \(received).")
        }

        // Clicking Copy and pressing C on the preview card must emit the same copy action.
        let suite = "Framebar-OverlayCopy-" + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure(errorDescription: "Could not create isolated defaults suite.")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        var dispatched: [String] = []
        let controller = OverlayController(defaults: defaults) { action, _ in
            dispatched.append(action)
        }
        controller.hide()
        let sample = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-copy-\(UUID().uuidString).png")
        guard let card = controller.showShareCard(for: sample),
              let cardPanel = NSApp.windows.compactMap({ $0 as? OverlayPreviewPanel })
                .first(where: { ($0.contentView as? NSHostingView<OverlayCard>)?.rootView.model === card }) else {
            throw Failure(errorDescription: "Could not inspect the preview card panel for copy action verification.")
        }
        defer { card.action("dismiss") }
        card.action("copy")
        guard card.copied, cardPanel.onKeyAction?("copy") == true,
              dispatched == ["copy", "copy"] else {
            throw Failure(errorDescription: "Preview Copy button and C shortcut diverged: \(dispatched).")
        }
    }
}
