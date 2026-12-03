import AppKit
import ImageIO
import UniformTypeIdentifiers

@MainActor
enum EditorSelfTest {
    struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
    }
    static func run() throws {
        var stage = "initial fixtures"
        do { try checks(stage: &stage) }
        catch { throw Failure(description: "Editor \(stage): \(error.localizedDescription)") }
    }

    private static func checks(stage: inout String) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("editor-proof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let size = CGSize(width: 20, height: 14)
        // Deliberately fractional and asymmetric. The covered pixels include the edge
        // fringe and the uncovered transparent area must stay transparent.
        let region = CGRect(x: 3.2, y: 2.2, width: 7.4, height: 4.4)
        let covered = region.integral
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        func source(_ hidden: CGColor) throws -> CGImage {
            guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: cs, bitmapInfo: format) else { throw Failure(description: "Missing source context") }
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 15, y: 11, width: 3, height: 2))
            ctx.setFillColor(hidden); ctx.fill(covered)
            guard let img = ctx.makeImage() else { throw Failure(description: "Missing source image") }
            return img
        }
        func document(_ hidden: CGColor) throws -> EditorSheet {
            var sheet = EditorSheet(base: EditorRaster(try source(hidden)))
            sheet.marks.append(EditorMark(tool: .redact, points: [region.origin, CGPoint(x: region.maxX, y: region.maxY)],
                                          ink: .init(r: 1, g: 0, b: 0), weight: 1))
            return sheet
        }
        func decoded(_ data: Data) throws -> CGImage {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) == 1,
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { throw Failure(description: "Flattened PNG decode failed") }
            return image
        }
        func bytes(at p: CGPoint, in image: CGImage) throws -> [UInt8] {
            let topLeft = CGRect(x: p.x, y: CGFloat(image.height)-p.y-1, width: 1, height: 1)
            guard let crop = image.cropping(to: topLeft),
                  let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: format),
                  let raw = ctx.data?.assumingMemoryBound(to: UInt8.self) else { throw Failure(description: "Pixel read failed") }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return Array(UnsafeBufferPointer(start: raw, count: 4))
        }
        func exported(_ s: EditorSheet) throws -> Data {
            guard let frame = EditorRenderer.render(s) else { throw Failure(description: "Editor render failed") }
            return try EditorRenderer.png(frame)
        }
        let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let blue = CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 0.42)
        let first = try document(red), second = try document(blue)
        func expect(_ reason: EditorFailure, _ check: () throws -> Void) throws {
            do { try check() } catch let failure as EditorFailure where failure == reason { return }
            throw Failure(description: "Expected input limit was not applied: \(reason)")
        }
        func encodeImages(_ images: [CGImage], type: UTType, properties: [CFString: Any]) throws -> Data {
            let bytes = NSMutableData()
            guard let writer = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, images.count, nil) else {
                throw Failure(description: "Couldn't create an ordinary image fixture")
            }
            for image in images { CGImageDestinationAddImage(writer, image, properties as CFDictionary) }
            guard CGImageDestinationFinalize(writer) else { throw Failure(description: "Couldn't finish image fixture") }
            return bytes as Data
        }

        // Exercise real, small files, using smaller test budgets to cover the refusal paths.
        let tiffURL = dir.appendingPathComponent("rotated.tiff")
        let tiff = try encodeImages([first.base.cg], type: .tiff, properties: [kCGImagePropertyOrientation: 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFOrientation: 6]])
        try tiff.write(to: tiffURL)
        stage = "rotated TIFF decoding"
        let oriented = try FramebarImageInput.raster(at: tiffURL).cg
        guard oriented.width == 14, oriented.height == 20,
              try bytes(at: CGPoint(x: 4, y: 14), in: oriented) == [255,0,0,255] else { throw Failure(description: "Camera image orientation was lost") }
        stage = "encoded input limits"
        try expect(.fileTooLarge) { _ = try FramebarImageInput.fileData(at: tiffURL, limit: tiff.count-1, tooLarge: .fileTooLarge) }
        try expect(.projectWorkload) { _ = try FramebarImageInput.raster(at: tiffURL, maxPixels: 279) }

        stage = "animated GIF encoding"
        let gifURL = dir.appendingPathComponent("two-frames.gif")
        let gif = try encodeImages([first.base.cg, second.base.cg], type: .gif,
                                   properties: [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]])
        try gif.write(to: gifURL)
        stage = "animated GIF preview"
        guard try FramebarImageInput.animatedGIF(at: gifURL).isValid,
              CGImageSourceGetCount(try FramebarImageInput.inspect(gif, gifRequired: true).source) == 2 else {
            throw Failure(description: "A normal animated GIF did not open")
        }
        try expect(.animationTooLarge) { _ = try FramebarImageInput.inspect(gif, gifRequired: true, frameLimit: 1) }
        try expect(.animationTooLarge) { _ = try FramebarImageInput.inspect(gif, gifRequired: true, animationPixels: 559) }

        stage = "long capture encoding"
        if let tall = CGContext(data: nil, width: 8, height: 32_000, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: format)?.makeImage() {
            let tallURL = dir.appendingPathComponent("long-capture.png")
            try EditorRenderer.png(tall).write(to: tallURL)
            stage = "long capture ImageIO opening"
            let reopened = try FramebarImageInput.still(at: tallURL)
            stage = "long capture AppKit raster extraction"
            guard let rep = reopened.representations.first as? NSBitmapImageRep, rep.pixelsWide == 8, rep.pixelsHigh == 32_000,
                  try EditorRaster(nsImage: reopened).cg.height == 32_000 else { throw Failure(description: "Long capture pixel grid changed") }
        } else { throw Failure(description: "Couldn't create long capture fixture") }
        stage = "flattened redaction"
        let png = try exported(first)
        guard try png == exported(second) else { throw Failure(description: "Redacted source changes affected exported bytes") }
        // Use the same offscreen canvas image handed to the export callback.
        let editorCanvas = EditorCanvas(frame: CGRect(origin: .zero, size: size))
        editorCanvas.sheet = first
        guard let callbackImage = editorCanvas.flattened(),
              let callbackPixels = callbackImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw Failure(description: "Export callback image missing") }
        let callbackFlat = try decoded(EditorRenderer.png(callbackPixels))
        let flat = try decoded(png)
        guard flat.width == 20 && flat.height == 14 else { throw Failure(description: "Export changed dimensions") }
        for y in 0..<14 {
            for x in 0..<20 {
                let p = CGPoint(x: x, y: y)
                let rgba = try bytes(at: p, in: flat)
                guard try rgba == bytes(at: p, in: callbackFlat) else { throw Failure(description: "Export callback image differs from flattened PNG") }
                if covered.contains(CGPoint(x: p.x+0.5, y: p.y+0.5)) {
                    guard rgba == [0,0,0,255] else { throw Failure(description: "Redaction leaked a source or alpha pixel at \(x),\(y)") }
                } else {
                    guard try rgba == bytes(at: p, in: first.base.cg) else { throw Failure(description: "Redaction modified neighboring pixel") }
                }
            }
        }
        func resized(_ input: EditorSheet, sizes: [CGSize]) -> EditorSheet {
            var output = input
            for target in sizes {
                output.transform(by: CGAffineTransform(scaleX: target.width/output.size.width, y: target.height/output.size.height), to: target)
            }
            return output
        }
        let up = CGSize(width: 200, height: 140), down = CGSize(width: 8, height: 7)
        for sizes in [[up], [down], [down, up], [up, down], [CGSize(width: 31, height: 19)]] {
            let a = resized(first, sizes: sizes), b = resized(second, sizes: sizes)
            guard try exported(a) == exported(b) else { throw Failure(description: "Scaling leaked protected original pixels") }
        }
        let enlarged = try decoded(exported(resized(first, sizes: [up])))
        for p in [CGPoint(x: 30,y: 20), CGPoint(x: 109,y: 69)] {
            guard try bytes(at: p, in: enlarged) == [0,0,0,255] else { throw Failure(description: "Scaling reduced original opaque coverage") }
        }
        func imageLayer(_ image: CGImage) -> EditorSheet {
            var sheet = first
            var layer = EditorMark(tool: .image, points: [.zero, CGPoint(x: 20, y: 14)], ink: .init(r: 0,g: 0,b: 0), weight: 1)
            layer.bitmap = EditorRaster(image)
            sheet.marks.insert(layer, at: 0)
            return resized(sheet, sizes: [up])
        }
        guard try exported(imageLayer(first.base.cg)) == exported(imageLayer(second.base.cg)) else { throw Failure(description: "Placed image leaked hidden pixels during scaling") }

        stage = "editable project write and preflight"
        let url = dir.appendingPathComponent("synthetic.snapedit")
        try ImageEditorController.writeProject(first, to: url)
        var combined = first
        var placed = EditorMark(tool: .image, points: [.zero, CGPoint(x: 20,y: 14)], ink: .init(r: 0,g: 0,b: 0), weight: 1)
        placed.bitmap = second.base
        combined.marks.append(placed)
        let combinedURL = dir.appendingPathComponent("composite.snapedit")
        try ImageEditorController.writeProject(combined, to: combinedURL)
        let combinedFile = try Data(contentsOf: combinedURL)
        try EditorProjectBudget.preflight(combinedFile, pixels: 560, points: 4)
        try expect(.projectWorkload) { try EditorProjectBudget.preflight(combinedFile, pixels: 559, points: 4) }
        try expect(.projectWorkload) { try EditorProjectBudget.preflight(combinedFile, pixels: 560, points: 3) }
        stage = "editable project reopen and file dragging"
        let dragEditor = try ImageEditorController(projectURL: url, onExport: { _ in false })
        guard let promised = dragEditor.flattenedDrag(), let payload = promised.provider.pasteboardPropertyList(forType: .png) as? Data,
              payload == png else { throw Failure(description: "The outgoing drag did not contain just the flattened PNG") }
        let promisedURL = dir.appendingPathComponent("dragged.png")
        var writeError: Error?
        guard let writer = promised.provider.delegate else { throw Failure(description: "The promised PNG has no file writer") }
        writer.filePromiseProvider(promised.provider, writePromiseTo: promisedURL) { writeError = $0 }
        guard writeError == nil, try Data(contentsOf: promisedURL) == png else { throw Failure(description: "The promised file differs from the flattened export") }

        guard let tileContext = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: format) else {
            throw Failure(description: "Couldn't prepare image drop fixture")
        }
        tileContext.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 1)); tileContext.fill(CGRect(x: 0,y: 0,width: 4,height: 4))
        guard let tile = tileContext.makeImage() else { throw Failure(description: "Missing drop image") }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(try EditorRenderer.png(tile), forType: .png)
        guard dragEditor.placeImages(from: board, at: CGPoint(x: 17, y: 10)),
              let afterDrop = dragEditor.flattenedDrag()?.provider.pasteboardPropertyList(forType: .png) as? Data else {
            throw Failure(description: "Image drop was not accepted")
        }
        let dropped = try decoded(afterDrop)
        guard try bytes(at: CGPoint(x: 17,y: 10), in: dropped) == [0,255,0,255],
              try bytes(at: CGPoint(x: 5,y: 4), in: dropped) == [0,0,0,255] else {
            throw Failure(description: "Dropped image landed incorrectly or disturbed a redaction")
        }
        dragEditor.undoEdit()
        guard dragEditor.flattenedDrag()?.provider.pasteboardPropertyList(forType: .png) as? Data == png else {
            throw Failure(description: "Undo did not restore the canvas after a drop")
        }

        stage = "inspector state and named-project save"
        var custom = first
        var arrowMark = EditorMark(tool: .arrow, points: [.init(x: 1,y: 1),.init(x: 12,y: 8)], ink: EditorInk.palette[5].1, weight: 7.25)
        arrowMark.arrowHead = .solid
        custom.marks = [arrowMark]; custom.backdrop = .paper; custom.padding = 19
        let customURL = dir.appendingPathComponent("custom.snapedit")
        try ImageEditorController.writeProject(custom, to: customURL)
        let customEditor = try ImageEditorController(projectURL: customURL, onExport: { _ in false })
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        guard let content = customEditor.window?.contentView else { throw Failure(description: "Missing project window") }
        let controls = descendants(content)
        guard let customCanvas = controls.compactMap({ $0 as? EditorCanvas }).first,
              let weight = controls.compactMap({ $0 as? NSSegmentedControl }).first,
              let white = controls.compactMap({ $0 as? NSButton }).first(where: { $0.toolTip == "White" }),
              let padding = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Frame padding" }),
              let ratio = controls.compactMap({ $0 as? NSPopUpButton }).first(where: { $0.accessibilityLabel() == "Canvas aspect ratio" }) else {
            throw Failure(description: "Missing editor inspector controls")
        }
        customEditor.choose(.select); customCanvas.selected = arrowMark.id
        guard weight.selectedSegment == -1, white.accessibilityValue() as? String == "Selected",
              padding.selectedItem?.tag == 19 else { throw Failure(description: "Selected annotation did not restore its actual ink, weight or padding") }
        ratio.selectItem(withTitle: EditorAspect.square.rawValue)
        guard ratio.sendAction(ratio.action,to: ratio.target) else { throw Failure(description: "Ratio control did not act") }
        customEditor.saveDocument(nil)
        let updated = try ImageEditorController.readProject(customURL)
        guard updated.padding == 19, updated.frameAspect == .square, customEditor.window?.isDocumentEdited == false else {
            throw Failure(description: "Save did not update the existing project with its custom padding")
        }

        stage = "late Vision highlighter correction and undo"
        customEditor.choose(.highlight)
        var quickStroke = customEditor.newMark(.highlight, points: [.init(x: 1,y: 5),.init(x: 16,y: 6)])
        quickStroke.weight = 1
        let detectedLine = CGRect(x: 0,y: 3,width: 20,height: 6)
        guard let quickRequest = customEditor.prepareHighlight(near: quickStroke.first) else { throw Failure(description: "Highlighter did not request line geometry") }
        customEditor.finishHighlight(quickStroke)
        customEditor.receiveHighlightLines([detectedLine], for: quickRequest)
        customEditor.saveDocument(nil)
        guard let corrected = try ImageEditorController.readProject(customURL).marks.last,
              corrected.id == quickStroke.id, corrected.first.y == detectedLine.midY, corrected.weight != quickStroke.weight else {
            throw Failure(description: "A fast completed stroke missed its matching late text line")
        }
        customEditor.undoEdit(); customEditor.saveDocument(nil)
        guard try ImageEditorController.readProject(customURL).marks.count == 1 else { throw Failure(description: "Highlighter refinement added an extra undo step") }
        let nextStroke = customEditor.newMark(.highlight, points: quickStroke.points)
        guard let staleRequest = customEditor.prepareHighlight(near: nextStroke.first) else { throw Failure(description: "Missing second highlight request") }
        customEditor.finishHighlight(nextStroke)
        customEditor.addNumber(at: .init(x: 10,y: 7))
        customEditor.receiveHighlightLines([detectedLine], for: staleRequest)
        customEditor.saveDocument(nil)
        guard let preserved = try ImageEditorController.readProject(customURL).marks.first(where: { $0.id == nextStroke.id }),
              preserved.points == nextStroke.points, preserved.weight == nextStroke.weight else { throw Failure(description: "Late text detection modified an older revision") }

        stage = "project layer round-trip"
        var reopened = try ImageEditorController.readProject(url)
        guard reopened.marks.count == 1, try exported(reopened) == png else { throw Failure(description: "Editable project failed round-trip") }
        reopened.marks.removeAll()
        let original = try decoded(exported(reopened))
        guard try bytes(at: CGPoint(x: 5, y: 4), in: original) == [255,0,0,255] else { throw Failure(description: "Original did not survive editable save") }

        var cropped = first
        let cropBox = CGRect(x: 3, y: 2, width: 8, height: 5)
        cropped.clipTo(cropBox)
        cropped.transform(by: CGAffineTransform(translationX: -3, y: -2), to: cropBox.size)
        cropped.transform(by: CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 8), to: CGSize(width: 5, height: 8))
        let croppedFlat = try decoded(exported(cropped))
        guard croppedFlat.width == 5, croppedFlat.height == 8,
              try bytes(at: .zero, in: croppedFlat) == [0,0,0,255],
              try bytes(at: CGPoint(x: 4, y: 7), in: croppedFlat) == [0,0,0,255] else { throw Failure(description: "Crop or rotation exposed covered pixels") }

        // Both effects must alter the checkerboard while preserving its white border.
        let effectSize = CGSize(width: 32, height: 24)
        guard let context = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: format) else {
            throw Failure(description: "Missing effect fixture")
        }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(origin: .zero, size: effectSize))
        for y in 0..<8 {
            for x in 0..<8 where (x+y).isMultiple(of: 2) {
                context.setFillColor(CGColor(gray: 0, alpha: 1))
                context.fill(CGRect(x: 7+x*2, y: 3+y*2, width: 2, height: 2))
            }
        }
        guard let pattern = context.makeImage() else { throw Failure(description: "Missing pattern") }
        for tool in [EditorTool.blur, .pixelate] {
            var sample = EditorSheet(base: EditorRaster(pattern))
            sample.marks.append(EditorMark(tool: tool, points: [.init(x: 7, y: 3), .init(x: 23, y: 19)], ink: .init(r: 1,g: 0,b: 0), weight: 3))
            let modified = try decoded(exported(sample))
            guard try bytes(at: .zero, in: modified) == [255,255,255,255] else { throw Failure(description: "Effect escaped the selected area") }
            var changed = false, luminous = false
            for y in 4..<18 {
                for x in 8..<22 {
                    let pt = CGPoint(x: x, y: y)
                    let p = try bytes(at: pt, in: modified)
                    let initial = try bytes(at: pt, in: pattern)
                    if p != initial { changed = true }
                    if p[0] > 30 { luminous = true }
                }
            }
            guard changed && luminous else { throw Failure(description: "\(tool.label) did not apply its effect") }
        }

        stage = "randomized mosaic"
        var mosaic = EditorSheet(base: EditorRaster(pattern))
        var mosaicMark = EditorMark(tool: .pixelate, points: [.init(x: 5,y: 2),.init(x: 25,y: 22)], ink: .init(r: 0,g: 0,b: 0), weight: 2)
        mosaicMark.randomizedMosaic = true
        mosaicMark.mosaicSeed = 42
        mosaic.marks = [mosaicMark]
        let seeded = try exported(mosaic)
        let mosaicFile = dir.appendingPathComponent("seeded.snapedit")
        try ImageEditorController.writeProject(mosaic,to: mosaicFile)
        guard try exported(ImageEditorController.readProject(mosaicFile)) == seeded,
              try bytes(at: .zero,in: decoded(seeded)) == [255,255,255,255] else { throw Failure(description: "Mosaic changed on reopen or escaped its region") }
        mosaic.marks[0].mosaicSeed = 12345
        guard try exported(mosaic) != seeded else { throw Failure(description: "Different mosaic seeds produced the same pattern") }

        stage = "local text-line highlighting"
        guard let textSurface = CGContext(data: nil, width: 600, height: 160, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: format) else {
            throw Failure(description: "Missing line detection fixture")
        }
        textSurface.setFillColor(CGColor(gray: 1,alpha: 1)); textSurface.fill(CGRect(x: 0,y: 0,width: 600,height: 160))
        guard let whitePage = textSurface.makeImage() else { throw Failure(description: "Missing text page") }
        var textPage = EditorSheet(base: EditorRaster(whitePage))
        var bigText = EditorMark(tool: .text, points: [.init(x: 20,y: 40)], ink: .init(r: 0,g: 0,b: 0), weight: 10)
        bigText.text = "Framebar notes"
        textPage.marks = [bigText]
        guard let textRaster = EditorRenderer.render(textPage),
              let line = EditorHighlightGuide.lines(in: textRaster, documentRect: textPage.bounds).first(where: { $0.width > 30 && $0.height > 8 }) else {
            throw Failure(description: "Local Vision did not find the synthetic text line")
        }
        var highlight = EditorMark(tool: .highlight, points: [.init(x: line.minX+2,y: line.midY+1), .init(x: line.maxX-1,y: line.midY+2)], ink: .init(r: 1,g: 1,b: 0), weight: 2)
        let fitted = EditorHighlightGuide.fitted(highlight, to: [line])
        guard fitted.first.y == line.midY, fitted.last.y == line.midY, abs(fitted.weight*4-line.height*1.12) < 0.001 else {
            throw Failure(description: "Highlighter did not adopt Vision's text-line height")
        }
        highlight.points[1].y += line.height*3
        guard EditorHighlightGuide.fitted(highlight,to: [line]).points == highlight.points,
              EditorHighlightGuide.fitted(highlight,to: []).weight == highlight.weight else { throw Failure(description: "Freehand highlighter fallback failed") }

        stage = "frame presets"
        reopened.backdrop = .mist
        reopened.padding = 16
        let framed = try decoded(exported(reopened))
        guard framed.width == 52 && framed.height == 46 else { throw Failure(description: "Background padding failed") }
        reopened.frameAspect = .wide
        reopened.frameAlignment = .right
        reopened.backdrop = .photo
        reopened.backgroundImage = EditorRaster(pattern)
        let photoFrame = try exported(reopened)
        guard reopened.outputSize == CGSize(width: 82, height: 46), reopened.contentOrigin == CGPoint(x: 46, y: 16) else {
            throw Failure(description: "Aspect ratio or right alignment failed")
        }
        let presetURL = dir.appendingPathComponent("Demo.framepreset")
        try EditorFramePreset(sheet: reopened).save(to: presetURL)
        var restored = first
        restored.marks.removeAll()
        try EditorFramePreset.load(from: presetURL).apply(to: &restored)
        let restoredPNG = try exported(restored)
        guard restoredPNG == photoFrame else {
            let left = try decoded(photoFrame), right = try decoded(restoredPNG)
            for y in 0..<left.height {
                for x in 0..<left.width {
                    let p = CGPoint(x: x, y: y)
                    let expected = try bytes(at: p, in: left), actual = try bytes(at: p, in: right)
                    guard expected == actual else { throw Failure(description: "Saved photo preset changed pixel \(x),\(y) from \(expected) to \(actual)") }
                }
            }
            throw Failure(description: "Photo frame PNG encoding changed while its pixels remained identical")
        }
        let savedPaths = EditorFramePreset.files(in: dir).map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        guard savedPaths.contains(presetURL.resolvingSymlinksInPath().standardizedFileURL.path) else {
            throw Failure(description: "The saved preset file was missing from the preset menu")
        }

        stage = "crop and annotation styles"
        let guides = EditorCropGuides(x: [0,60,100], y: [0,50,100], tolerance: 4)
        guard guides.end(from: .zero, toward: CGPoint(x: 58,y: 48), ratio: nil, in: CGRect(x: 0,y: 0,width: 100,height: 100)) == CGPoint(x: 60,y: 50),
              guides.end(from: CGPoint(x: 10,y: 10), toward: CGPoint(x: 89,y: 46), ratio: 2, in: CGRect(x: 0,y: 0,width: 100,height: 100)) == CGPoint(x: 90,y: 50) else {
            throw Failure(description: "Crop guides did not preserve the selected ratio or snap to image edges")
        }
        guard EditorInk.from(hex: "#CB3970")?.hex == "#CB3970" else { throw Failure(description: "Favorite color did not round-trip") }

        var styles = first
        styles.size = CGSize(width: 270, height: 170)
        var label = EditorMark(tool: .text, points: [CGPoint(x: 30,y: 55)], ink: .init(r: 0.6,g: 0.2,b: 0.8), weight: 3)
        label.text = "Review"
        var renderedStyles = Set<Data>()
        for style in EditorTextStyle.allCases {
            label.textStyle = style; styles.marks = [label]
            renderedStyles.insert(try exported(styles))
        }
        guard renderedStyles.count == 7 else { throw Failure(description: "A text preset did not produce its distinct rendering") }
        var stroke = EditorMark(tool: .pencil, points: [.init(x: 5,y: 30),.init(x: 70,y: 100),.init(x: 145,y: 15)], ink: .init(r: 0,g: 0,b: 0), weight: 5)
        styles.marks = [stroke]; let rawStroke = try exported(styles)
        stroke.smoothPencil = true; styles.marks = [stroke]
        guard try exported(styles) != rawStroke else { throw Failure(description: "Smoothing did not change the pencil geometry") }
        stroke.tool = .arrow; stroke.points = [.init(x: 5,y: 35),.init(x: 200,y: 100)]; styles.marks = [stroke]
        let straight = try exported(styles)
        stroke.arrowBend = .left; styles.marks = [stroke]
        let curved = try exported(styles)
        let stylesURL = dir.appendingPathComponent("editable-styles.snapedit")
        try ImageEditorController.writeProject(styles,to: stylesURL)
        guard straight != curved, try exported(ImageEditorController.readProject(stylesURL)) == curved else { throw Failure(description: "Curved arrow did not persist") }

        var shape = first
        var rectangle = EditorMark(tool: .rectangle, points: [.init(x: 1, y: 1), .init(x: 14, y: 10)], ink: .init(r: 0,g: 1,b: 0), weight: 1)
        rectangle.filled = true
        shape.marks = [rectangle]
        let filled = try decoded(exported(shape))
        guard try bytes(at: CGPoint(x: 4, y: 3), in: filled) == [0,255,0,255] else { throw Failure(description: "Filled shape exported as outline") }
        var arrow = EditorMark(tool: .arrow, points: [.init(x: 2, y: 2), .init(x: 16, y: 11)], ink: .init(r: 0,g: 1,b: 0), weight: 2)
        shape.marks = [arrow]
        let openArrow = try exported(shape)
        arrow.arrowHead = .doubleSolid
        shape.marks = [arrow]
        guard try openArrow != exported(shape) else { throw Failure(description: "Arrowhead style failed to change the rendered image") }
    }
}
