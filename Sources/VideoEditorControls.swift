import AppKit

@MainActor
final class VideoEditTimeline: NSView {
    enum Part { case playhead, start, end }
    var onChange: ((Part, Double) -> Void)?
    var duration = 0.0 { didSet { needsDisplay = true } }
    var playhead = 0.0 { didSet { needsDisplay = true } }
    var start = 0.0 { didSet { needsDisplay = true } }
    var end = 0.0 { didSet { needsDisplay = true } }
    var zoomRange: ClosedRange<Double>? { didSet { needsDisplay = true } }
    var thumbnails: [NSImage?] = [] { didSet { needsDisplay = true } }
    private var dragging = Part.playhead
    private let accent = NSColor(srgbRed: 0.72, green: 0.86, blue: 0.97, alpha: 1)
    private var strip: NSRect { bounds.insetBy(dx: 9, dy: 8) }
    override var acceptsFirstResponder: Bool { true }

    private func x(_ second: Double) -> CGFloat {
        strip.minX + strip.width * CGFloat(duration > 0 ? min(1, max(0, second / duration)) : 0)
    }
    override func draw(_ dirtyRect: NSRect) {
        let rect = strip
        guard rect.width > 0, rect.height > 0 else { return }
        NSGraphicsContext.saveGraphicsState()
        let outline = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)
        outline.addClip()
        NSColor(white: 0.17, alpha: 1).setFill()
        outline.fill()
        for (index, image) in thumbnails.enumerated() {
            guard let image, image.size.width > 0, image.size.height > 0 else { continue }
            let w = rect.width / CGFloat(thumbnails.count)
            let cell = NSRect(x: rect.minX + CGFloat(index) * w, y: rect.minY, width: w + 0.5, height: rect.height)
            let fit = max(cell.width / image.size.width, cell.height / image.size.height)
            let size = NSSize(width: cell.width / fit, height: cell.height / fit)
            let source = NSRect(x: (image.size.width - size.width) / 2, y: (image.size.height - size.height) / 2,
                                width: size.width, height: size.height)
            image.draw(in: cell, from: source, operation: .sourceOver, fraction: 0.84)
        }
        let left = x(start), right = x(end)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(rect: NSRect(x: rect.minX, y: rect.minY, width: left - rect.minX, height: rect.height)).fill()
        NSBezierPath(rect: NSRect(x: right, y: rect.minY, width: rect.maxX - right, height: rect.height)).fill()
        if let zoomRange {
            NSColor.systemPurple.setFill()
            NSBezierPath(rect: NSRect(x: x(zoomRange.lowerBound), y: rect.minY + 3,
                                      width: max(1, x(zoomRange.upperBound) - x(zoomRange.lowerBound)), height: 4)).fill()
        }
        accent.setStroke()
        let selection = NSBezierPath(rect: NSRect(x: left, y: rect.minY + 1, width: max(1, right - left), height: rect.height - 2))
        selection.lineWidth = 2
        selection.stroke()
        NSGraphicsContext.restoreGraphicsState()
        for center in [left, right] {
            accent.setFill()
            NSBezierPath(roundedRect: NSRect(x: center - 4.5, y: rect.minY - 1, width: 9, height: rect.height + 2),
                         xRadius: 3, yRadius: 3).fill()
            NSColor(white: 0.2, alpha: 1).setFill()
            NSBezierPath(roundedRect: NSRect(x: center - 1, y: rect.midY - 6, width: 2, height: 12), xRadius: 1, yRadius: 1).fill()
        }
        let cursor = x(playhead)
        NSColor.black.withAlphaComponent(0.5).setFill()
        NSBezierPath(rect: NSRect(x: cursor - 2, y: rect.minY - 4, width: 4, height: rect.height + 8)).fill()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: NSRect(x: cursor - 1, y: rect.minY - 4, width: 2, height: rect.height + 8), xRadius: 1, yRadius: 1).fill()
    }

    override func mouseDown(with event: NSEvent) {
        guard duration > 0 else { return }
        window?.makeFirstResponder(self)
        let location = convert(event.locationInWindow, from: nil).x
        let leftDistance = abs(location - x(start)), rightDistance = abs(location - x(end))
        if min(leftDistance, rightDistance) <= 7 {
            dragging = leftDistance <= rightDistance ? .start : .end
        } else { dragging = .playhead }
        update(event)
    }
    override func mouseDragged(with event: NSEvent) { update(event) }
    private func update(_ event: NSEvent) {
        let px = convert(event.locationInWindow, from: nil).x
        let fraction = max(0, min(1, (px - strip.minX) / max(1, strip.width)))
        onChange?(dragging, Double(fraction) * duration)
    }
    override func keyDown(with event: NSEvent) {
        let step = event.modifierFlags.contains(.shift) ? 1.0 : 0.1
        switch event.keyCode {
        case 123: onChange?(.playhead, max(start, playhead - step))
        case 124: onChange?(.playhead, min(end, playhead + step))
        case 115: onChange?(.playhead, start)
        case 119: onChange?(.playhead, end)
        default: super.keyDown(with: event)
        }
    }
    override func accessibilityPerformIncrement() -> Bool { onChange?(.playhead, min(end, playhead + 1)); return true }
    override func accessibilityPerformDecrement() -> Bool { onChange?(.playhead, max(start, playhead - 1)); return true }
}

@MainActor
final class VideoFocusPicker: NSView {
    var focus = CGPoint(x: 0.5, y: 0.5) { didSet { needsDisplay = true } }
    var thumbnail: NSImage? { didSet { needsDisplay = true } }
    var onPick: ((CGPoint) -> Void)?
    override var acceptsFirstResponder: Bool { true }
    private var picture: CGRect {
        let frame = bounds.insetBy(dx: 2, dy: 2)
        guard let size = thumbnail?.size, size.width > 0, size.height > 0 else { return frame }
        let scale = min(frame.width / size.width, frame.height / size.height)
        return CGRect(x: frame.midX - size.width * scale / 2, y: frame.midY - size.height * scale / 2,
                      width: size.width * scale, height: size.height * scale)
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.10, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        thumbnail?.draw(in: picture)
        let p = NSPoint(x: picture.minX + focus.x * picture.width, y: picture.maxY - focus.y * picture.height)
        let ring = NSBezierPath(ovalIn: NSRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12))
        NSColor.black.withAlphaComponent(0.7).setStroke()
        ring.lineWidth = 4
        ring.stroke()
        NSColor.white.setStroke()
        ring.lineWidth = 2
        ring.stroke()
        NSColor.systemPurple.setFill()
        NSBezierPath(ovalIn: NSRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)).fill()
    }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        pick(event)
    }
    override func mouseDragged(with event: NSEvent) { pick(event) }
    private func pick(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        setPoint(CGPoint(x: (p.x - picture.minX) / max(1, picture.width), y: (picture.maxY - p.y) / max(1, picture.height)))
    }
    private func setPoint(_ p: CGPoint) {
        focus = CGPoint(x: min(1, max(0, p.x)), y: min(1, max(0, p.y)))
        onPick?(focus)
    }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: setPoint(CGPoint(x: focus.x - 0.05, y: focus.y))
        case 124: setPoint(CGPoint(x: focus.x + 0.05, y: focus.y))
        case 125: setPoint(CGPoint(x: focus.x, y: focus.y + 0.05))
        case 126: setPoint(CGPoint(x: focus.x, y: focus.y - 0.05))
        default: super.keyDown(with: event)
        }
    }
}
