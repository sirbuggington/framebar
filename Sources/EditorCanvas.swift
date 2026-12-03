import AppKit

@MainActor
final class EditorCanvas: NSView {
    weak var owner: ImageEditorController?
    var sheet: EditorSheet? { didSet { refresh() } }
    var tool = EditorTool.arrow { didSet { cancelGesture(); window?.invalidateCursorRects(for: self) } }
    var selected: UUID? { didSet { needsDisplay = true; owner?.syncMarkOptions() } }
    private var image: CGImage?
    private var underlying: CGImage?
    private var drawing: EditorMark?
    private var originalMark: EditorMark?
    private var start: CGPoint?
    var hasActiveGesture: Bool { start != nil }
    private static let transparentPattern = NSColor(patternImage: NSImage(size: CGSize(width: 16,height: 16), flipped: false) { rect in
        NSColor(white: 0.95,alpha: 1).setFill(); rect.fill()
        NSColor(white: 0.83,alpha: 1).setFill()
        CGRect(x: 0,y: 0,width: 8,height: 8).fill()
        CGRect(x: 8,y: 8,width: 8,height: 8).fill()
        return true
    })
    private var editingCorner = false
    private var zoom: CGFloat = 1
    private var pan = CGPoint.zero
    private var panStart: CGPoint?
    private var spaceHeld = false
    private var moved = false
    private var receivingDrop = false
    private var cropGuides: EditorCropGuides?

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerForDraggedTypes([.fileURL] + ImageEditorController.pasteImageTypes)
        setAccessibilityElement(true)
        setAccessibilityLabel("Annotation canvas")
        setAccessibilityHelp("Choose a tool, then draw on the image. Select a mark to move, resize or delete it.")
    }

    private var scale: CGFloat {
        guard let size = sheet?.outputSize else { return 1 }
        return max(0.001, min(max(1, bounds.width-64)/size.width, max(1, bounds.height-64)/size.height) * zoom)
    }
    private var imageRect: CGRect {
        guard let size = sheet?.outputSize else { return .zero }
        let s = CGSize(width: size.width*scale, height: size.height*scale)
        return CGRect(x: bounds.midX - s.width/2 + pan.x, y: bounds.midY - s.height/2 + pan.y, width: s.width, height: s.height)
    }
    private var contentOrigin: CGPoint {
        let offset = sheet?.contentOrigin ?? .zero
        return CGPoint(x: imageRect.minX+offset.x*scale, y: imageRect.minY+offset.y*scale)
    }
    private func point(_ event: NSEvent, clamp: Bool = false) -> CGPoint {
        documentPoint(event.locationInWindow, clamp: clamp)
    }
    private func documentPoint(_ location: CGPoint, clamp: Bool) -> CGPoint {
        let p = convert(location, from: nil)
        var v = CGPoint(x: (p.x-contentOrigin.x)/scale, y: (p.y-contentOrigin.y)/scale)
        if clamp, let s = sheet?.size { v = CGPoint(x: min(max(0, v.x), s.width), y: min(max(0, v.y), s.height)) }
        return v
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sheet != nil, sender.draggingSourceOperationMask.contains(.copy),
              sender.draggingPasteboard.availableType(from: [.fileURL] + ImageEditorController.pasteImageTypes) != nil else { return [] }
        receivingDrop = true; needsDisplay = true
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { receivingDrop = false; needsDisplay = true }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        receivingDrop = false; needsDisplay = true
        return owner?.placeImages(from: sender.draggingPasteboard, at: documentPoint(sender.draggingLocation, clamp: true)) ?? false
    }

    private func refresh() {
        image = sheet.flatMap { EditorRenderer.render($0) }
        cancelGesture()
    }
    func cancelGesture() {
        underlying = nil; originalMark = nil; drawing = nil; start = nil; panStart = nil; editingCorner = false; moved = false; cropGuides = nil
        needsDisplay = true
    }
    func resetView() {
        zoom = 1; pan = .zero; needsDisplay = true
    }
    func zoomBy(_ factor: CGFloat) {
        zoom = min(16, max(0.4, zoom*factor))
        pan = .zero; needsDisplay = true
    }
    var flattenedCG: CGImage? { image }
    func flattened() -> NSImage? {
        guard let image else { return nil }
        return FramebarImageInput.image(from: image)
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: spaceHeld ? .openHand : tool == .select ? .arrow : tool == .text ? .iBeam : .crosshair)
    }
    override func magnify(with event: NSEvent) { zoomBy(max(0.2, 1+event.magnification)) }
    override func scrollWheel(with event: NSEvent) {
        guard zoom > 1 else { return }
        let m: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
        pan.x += event.scrollingDeltaX*m; pan.y -= event.scrollingDeltaY*m
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        (NSColor.windowBackgroundColor.blended(withFraction: 0.10, of: .black) ?? .windowBackgroundColor).setFill()
        bounds.fill()
        guard let sheet, let ctx = NSGraphicsContext.current?.cgContext, var visible = underlying ?? image else { return }
        if let drawing, drawing.tool == .spotlight {
            var live = sheet
            if let i = live.marks.firstIndex(where: { $0.id == drawing.id }) { live.marks[i] = drawing }
            else { live.marks.append(drawing) }
            if let rendered = EditorRenderer.render(live) { visible = rendered }
        }
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 10, color: NSColor.black.withAlphaComponent(0.17).cgColor)
        ctx.setFillColor(NSColor.white.cgColor)
        ctx.fill(imageRect)
        ctx.restoreGState()
        Self.transparentPattern.setFill()
        imageRect.fill()
        ctx.interpolationQuality = .high
        ctx.draw(visible, in: imageRect)
        if receivingDrop {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor); ctx.setLineWidth(3); ctx.stroke(bounds.insetBy(dx: 3, dy: 3))
        }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.translateBy(x: contentOrigin.x, y: contentOrigin.y)
        ctx.scaleBy(x: scale, y: scale)
        ctx.clip(to: sheet.bounds)
        if let drawing {
            if drawing.tool == .crop {
                ctx.addRect(sheet.bounds); ctx.addRect(drawing.box)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.44).cgColor)
                ctx.drawPath(using: .eoFill)
                outline(drawing.box, in: ctx, handle: false)
            } else {
                let preview = drawing.tool == .highlight && originalMark == nil ? owner?.guidedHighlight(drawing) ?? drawing : drawing
                if preview.tool != .spotlight { EditorRenderer.draw(preview, in: ctx, canvas: sheet.bounds, liveEffects: false) }
                if originalMark != nil { outline(drawing.bounds, in: ctx, handle: true) }
            }
        } else if tool == .select, let chosen = sheet.marks.first(where: { $0.id == selected }) {
            outline(chosen.bounds, in: ctx, handle: true)
        }
    }

    private func outline(_ rect: CGRect, in ctx: CGContext, handle: Bool) {
        guard !rect.isNull, !rect.isInfinite else { return }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineWidth(1.5/scale); ctx.setStrokeColor(NSColor.white.cgColor); ctx.stroke(rect)
        ctx.setLineDash(phase: 0, lengths: [4/scale, 3/scale])
        ctx.setStrokeColor(NSColor.systemBlue.cgColor); ctx.stroke(rect)
        if handle {
            let box = CGRect(x: rect.maxX-4/scale, y: rect.maxY-4/scale, width: 8/scale, height: 8/scale)
            ctx.setFillColor(NSColor.systemBlue.cgColor); ctx.fill(box)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let sheet, let owner else { return }
        if spaceHeld {
            let p = convert(event.locationInWindow, from: nil)
            panStart = CGPoint(x: p.x-pan.x, y: p.y-pan.y)
            return
        }
        var p = point(event)
        guard sheet.bounds.contains(p) else { return }
        if tool == .crop {
            let placed = sheet.marks.filter { $0.tool == .image }.map { $0.bounds.intersection(sheet.bounds) }.filter { !$0.isEmpty }
            let boxes = [sheet.bounds] + placed
            cropGuides = EditorCropGuides(x: boxes.flatMap { [$0.minX,$0.maxX] }, y: boxes.flatMap { [$0.minY,$0.maxY] }, tolerance: owner.cropSnapping ? 6/scale : 0)
            p = cropGuides?.snapped(p) ?? p
        }
        if tool == .highlight { owner.prepareHighlight(near: p) }
        start = p; moved = false
        switch tool {
        case .select:
            let chosen = sheet.marks.first(where: { $0.id == selected })
            let corner = chosen.map { CGPoint(x: $0.bounds.maxX, y: $0.bounds.maxY) }
            let atCorner = corner.map { hypot($0.x-p.x, $0.y-p.y) <= 9/scale } ?? false
            let mark = atCorner ? chosen : sheet.marks.last { !$0.bounds.isEmpty && $0.bounds.insetBy(dx: -4/scale, dy: -4/scale).contains(p) }
            selected = mark?.id
            guard let mark else { return }
            if mark.tool == .text && event.clickCount == 2 { owner.editText(at: p, existing: mark); return }
            originalMark = mark; editingCorner = atCorner
        case .text: owner.editText(at: p, existing: nil)
        case .number: owner.addNumber(at: p)
        default:
            drawing = owner.newMark(tool, points: [p])
            needsDisplay = true
        }
    }

    private func constrained(_ point: CGPoint, from start: CGPoint, shift: Bool) -> CGPoint {
        if tool == .crop, let guides = cropGuides, let bounds = sheet?.bounds {
            return guides.end(from: start, toward: point, ratio: shift ? 1 : owner?.cropRatio, in: bounds)
        }
        guard shift else { return point }
        let dx = point.x-start.x, dy = point.y-start.y
        if tool == .line || tool == .arrow {
            let step = CGFloat.pi/4, angle = (atan2(dy,dx)/step).rounded()*step, dist = hypot(dx,dy)
            return CGPoint(x: start.x+cos(angle)*dist, y: start.y+sin(angle)*dist)
        }
        switch tool {
        case .rectangle, .ellipse, .crop, .spotlight, .redact, .pixelate, .blur:
            let side = min(abs(dx),abs(dy))
            return CGPoint(x: start.x+(dx < 0 ? -side : side), y: start.y+(dy < 0 ? -side : side))
        default: return point
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if let panStart {
            let p = convert(event.locationInWindow, from: nil)
            pan = CGPoint(x: p.x-panStart.x, y: p.y-panStart.y)
            needsDisplay = true
            return
        }
        guard let start else { return }
        let p = constrained(point(event, clamp: true), from: start, shift: event.modifierFlags.contains(.shift))
        moved = true
        if var mark = originalMark {
            if mark.tool != .spotlight, underlying == nil, var background = sheet {
                background.marks.removeAll { $0.id == mark.id }
                underlying = EditorRenderer.render(background)
            }
            let from = mark.bounds
            if editingCorner {
                let w = max(1, from.width), h = max(1, from.height)
                var sx = max(0.05, (p.x-from.minX)/w), sy = max(0.05, (p.y-from.minY)/h)
                if event.modifierFlags.contains(.shift) || mark.tool == .image { let factor = min(sx,sy); sx = factor; sy = factor }
                mark.changeCoordinates(CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: from.minX*(1-sx), ty: from.minY*(1-sy)))
            } else {
                mark.changeCoordinates(CGAffineTransform(translationX: p.x-start.x, y: p.y-start.y))
            }
            drawing = mark
        } else if var mark = drawing {
            if tool == .pencil || tool == .highlight {
                if hypot(mark.last.x-p.x, mark.last.y-p.y)*scale >= 0.65 { mark.points.append(p) }
            } else { mark.points = [start,p] }
            drawing = mark
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { cancelGesture() }
        guard panStart == nil, let start, let owner else { return }
        if originalMark != nil {
            if moved, let mark = drawing { owner.replace(mark) }
            return
        }
        guard var mark = drawing else { return }
        let p = constrained(point(event, clamp: true), from: start, shift: event.modifierFlags.contains(.shift))
        if tool != .pencil && tool != .highlight { mark.points = [start,p] }
        if tool == .crop {
            if mark.box.width*scale > 2, mark.box.height*scale > 2 { owner.crop(mark.box) }
        } else if tool == .pencil || tool == .highlight || hypot(p.x-start.x,p.y-start.y)*scale > 2 {
            if tool == .highlight { owner.finishHighlight(mark) } else { owner.add(mark) }
        }
    }

    override func keyDown(with event: NSEvent) {
        let key = (event.charactersIgnoringModifiers ?? "").lowercased()
        if event.modifierFlags.contains(.command) {
            switch key {
            case "z": if event.modifierFlags.contains(.shift) { owner?.redoEdit() } else { owner?.undoEdit() }
            case "s": owner?.saveDocument(nil)
            case "c": owner?.copyFlattened()
            case "v": owner?.pasteImage()
            case "+", "=": zoomBy(1.25)
            case "-": zoomBy(0.8)
            case "0": resetView()
            default: super.keyDown(with: event)
            }
            return
        }
        switch event.keyCode {
        case 51, 117: owner?.deleteSelected()
        case 53: cancelGesture(); owner?.choose(.select)
        case 49: spaceHeld = true; window?.invalidateCursorRects(for: self)
        default:
            if let t = EditorTool.allCases.first(where: { !$0.key.isEmpty && $0.key == key }) { owner?.choose(t) }
            else { super.keyDown(with: event) }
        }
    }
    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { spaceHeld = false; panStart = nil; window?.invalidateCursorRects(for: self) }
        else { super.keyUp(with: event) }
    }
}


@MainActor
final class EditorDragHandle: NSImageView, NSDraggingSource {
    weak var owner: ImageEditorController?
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        image = NSImage(systemSymbolName: "hand.draw", accessibilityDescription: "Drag flattened PNG")
        imageScaling = .scaleProportionallyDown
        toolTip = "Drag a flattened PNG to Finder or another app"
        setAccessibilityLabel("Drag flattened PNG")
    }
    required init?(coder: NSCoder) { nil }
    override func resetCursorRects() { super.resetCursorRects(); addCursorRect(bounds, cursor: .openHand) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {
        guard let output = owner?.flattenedDrag() else { return }
        let point = convert(event.locationInWindow, from: nil)
        let size = output.preview.size
        let scale = min(1,100/max(1,max(size.width,size.height)))
        let rect = CGRect(x: point.x-8, y: point.y-8, width: size.width*scale, height: size.height*scale)
        let item = NSDraggingItem(pasteboardWriter: output.provider)
        item.setDraggingFrame(rect, contents: output.preview)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

final class EditorPromiseWriter: NSObject, NSFilePromiseProviderDelegate {
    let data: Data
    private let didWrite: @MainActor () -> Void
    private static let writes: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "Framebar promised image writes"
        return queue
    }()
    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.writes }
    init(data: Data, didWrite: @escaping @MainActor () -> Void) { self.data = data; self.didWrite = didWrite }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "Edited capture.png" }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        do {
            try data.write(to: url, options: .withoutOverwriting)
            completionHandler(nil)
            Task { @MainActor in didWrite() }
        } catch { completionHandler(error) }
    }
}

final class EditorPNGPromise: NSFilePromiseProvider {
    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        super.writableTypes(for: pasteboard) + [.png]
    }
    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type == .png { return (userInfo as? EditorPromiseWriter)?.data }
        return super.pasteboardPropertyList(forType: type)
    }
}
