import AppKit
import CoreImage
import Darwin
import ImageIO
import Vision
import UniformTypeIdentifiers

enum EditorTool: String, CaseIterable, Codable {
    case select, arrow, line, rectangle, ellipse, pencil, text, highlight, number, spotlight, redact, pixelate, blur, crop, image

    var label: String {
        switch self {
        case .select: return "Select"
        case .arrow: return "Arrow"
        case .line: return "Line"
        case .rectangle: return "Rectangle"
        case .ellipse: return "Ellipse"
        case .pencil: return "Pencil"
        case .text: return "Text"
        case .highlight: return "Highlighter"
        case .number: return "Counter"
        case .spotlight: return "Spotlight"
        case .redact: return "Solid redaction"
        case .pixelate: return "Pixelate"
        case .blur: return "Blur"
        case .crop: return "Crop"
        case .image: return "Image"
        }
    }

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .pencil: return "pencil.tip"
        case .text: return "textformat"
        case .highlight: return "highlighter"
        case .number: return "1.circle"
        case .spotlight: return "flashlight.on.fill"
        case .redact: return "rectangle.fill"
        case .pixelate: return "squareshape.split.3x3"
        case .blur: return "drop.halffull"
        case .crop: return "crop"
        case .image: return "photo"
        }
    }

    var key: String {
        switch self {
        case .select: return "v"
        case .arrow: return "a"
        case .line: return "l"
        case .rectangle: return "r"
        case .ellipse: return "o"
        case .pencil: return "p"
        case .text: return "t"
        case .highlight: return "h"
        case .number: return "n"
        case .spotlight: return "s"
        case .redact: return "d"
        case .pixelate: return "x"
        case .blur: return "b"
        case .crop: return "c"
        case .image: return ""
        }
    }

    var hint: String {
        switch self {
        case .select: return "Drag a mark to move it. Drag its corner to resize. Double-click text to edit."
        case .pencil: return "Drag to draw a stroke."
        case .highlight: return "Drag along a text line to match its height, or draw freely."
        case .text: return "Click where you want the text to start."
        case .number: return "Click to add the next numbered marker."
        case .crop: return "Drag across the part of the image you want to keep."
        case .redact: return "Drag to cover pixels with solid black. Export Image flattens the redaction."
        case .spotlight: return "Drag to keep one area bright and dim the rest."
        case .blur, .pixelate: return "Drag across an area to apply the effect. Use Solid redaction to remove sensitive pixels from an export."
        case .image: return "Drag the image to position it."
        default: return "Drag to draw. Hold Shift to constrain the shape or angle."
        }
    }
}

struct EditorInk: Codable {
    var r: CGFloat
    var g: CGFloat
    var b: CGFloat
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    var hex: String { String(format: "#%02X%02X%02X", Int((r*255).rounded()), Int((g*255).rounded()), Int((b*255).rounded())) }
    static func from(hex: String) -> Self? {
        guard hex.count == 7, hex.first == "#", let rgb = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return .init(r: CGFloat((rgb >> 16) & 255)/255, g: CGFloat((rgb >> 8) & 255)/255, b: CGFloat(rgb & 255)/255)
    }
    var contrastingColor: NSColor { r*0.299 + g*0.587 + b*0.114 > 0.58 ? .black : .white }
    static let palette: [(String, EditorInk)] = [
        ("Coral", .init(r: 0.98, g: 0.24, b: 0.25)), ("Amber", .init(r: 1, g: 0.72, b: 0.05)),
        ("Mint", .init(r: 0.08, g: 0.78, b: 0.52)), ("Blue", .init(r: 0.13, g: 0.51, b: 1)),
        ("Violet", .init(r: 0.64, g: 0.35, b: 0.98)), ("White", .init(r: 1, g: 1, b: 1)),
        ("Black", .init(r: 0.08, g: 0.09, b: 0.12))
    ]
}

enum EditorBackdrop: String, CaseIterable, Codable {
    case original = "Original", clear = "Transparent"
    case paper = "Paper", porcelain = "Porcelain", sandstone = "Sandstone", graphite = "Graphite", midnight = "Midnight"
    case mist = "Sea glass", forest = "Forest", moss = "Moss", lagoon = "Lagoon", glacier = "Glacier"
    case sky = "Sky", ocean = "Ocean", indigo = "Indigo", violet = "Lavender", lilac = "Lilac"
    case sunset = "Apricot", peach = "Peach", ember = "Ember", rose = "Rose", plum = "Plum", honey = "Honey"
    case photo = "Photo…"

    var gradient: [NSColor] {
        let colors: (Int, Int)
        switch self {
        case .original, .clear, .photo: return [.clear, .clear]
        case .paper: colors = (0xFAFAF8, 0xE7E6E1)
        case .porcelain: colors = (0xFFFFFF, 0xE1E8F0)
        case .sandstone: colors = (0xF0DABE, 0xC5A181)
        case .graphite: colors = (0x5A6068, 0x252930)
        case .midnight: colors = (0x273451, 0x101422)
        case .mist: colors = (0xCFECD9, 0x69AAC2)
        case .forest: colors = (0x699584, 0x203D3B)
        case .moss: colors = (0xDFE6BA, 0x84A783)
        case .lagoon: colors = (0xA7E2D5, 0x398898)
        case .glacier: colors = (0xDFEFF7, 0xA1BBDB)
        case .sky: colors = (0xBBE4FB, 0x799DD5)
        case .ocean: colors = (0x69BED4, 0x334A86)
        case .indigo: colors = (0x8390DE, 0x373C76)
        case .violet: colors = (0xF2DCFF, 0x9A9DDD)
        case .lilac: colors = (0xFBDEF3, 0xBAA4D3)
        case .sunset: colors = (0xFFE4A8, 0xE78484)
        case .peach: colors = (0xFFE3D2, 0xE9B0AD)
        case .ember: colors = (0xECB08B, 0xA64F52)
        case .rose: colors = (0xF5C6C6, 0xBB7997)
        case .plum: colors = (0xA381A8, 0x533457)
        case .honey: colors = (0xF6E7B6, 0xD6AA62)
        }
        return [color(colors.0), color(colors.1)]
    }
    private func color(_ hex: Int) -> NSColor {
        .init(srgbRed: CGFloat((hex >> 16) & 255)/255, green: CGFloat((hex >> 8) & 255)/255, blue: CGFloat(hex & 255)/255, alpha: 1)
    }
}

enum EditorAspect: String, CaseIterable, Codable {
    case fit = "Fit to image", square = "Square · 1:1", wide = "Widescreen · 16:9", tall = "Vertical · 9:16"
    case landscape = "Landscape · 4:3", portrait = "Portrait · 3:4", social = "Portrait · 4:5", cinematic = "Ultrawide · 21:9"
    var ratio: CGFloat? {
        switch self {
        case .fit: return nil
        case .square: return 1
        case .wide: return 16.0/9
        case .tall: return 9.0/16
        case .landscape: return 4.0/3
        case .portrait: return 3.0/4
        case .social: return 4.0/5
        case .cinematic: return 21.0/9
        }
    }
}

enum EditorAlignment: String, CaseIterable, Codable {
    case center = "Center", topLeft = "Top left", top = "Top", topRight = "Top right", left = "Left", right = "Right"
    case bottomLeft = "Bottom left", bottom = "Bottom", bottomRight = "Bottom right"
    var x: CGFloat {
        switch self { case .topLeft, .left, .bottomLeft: return 0; case .topRight, .right, .bottomRight: return 1; default: return 0.5 }
    }
    var y: CGFloat {
        switch self { case .topLeft, .top, .topRight: return 1; case .bottomLeft, .bottom, .bottomRight: return 0; default: return 0.5 }
    }
}

enum EditorArrowHead: String, CaseIterable, Codable {
    case open = "Open", solid = "Solid", doubleOpen = "Open at both ends", doubleSolid = "Solid at both ends"
    var isSolid: Bool { self == .solid || self == .doubleSolid }
    var hasTwoEnds: Bool { self == .doubleOpen || self == .doubleSolid }
}

enum EditorArrowBend: String, CaseIterable, Codable {
    case straight = "Straight", left = "Curve left", right = "Curve right"
}

enum EditorTextStyle: String, CaseIterable, Codable {
    case plain = "Plain", title = "Headline", caption = "Caption", code = "Code", label = "Label", callout = "Callout", outline = "Outline"
}

struct EditorCropGuides {
    var x: [CGFloat]
    var y: [CGFloat]
    var tolerance: CGFloat
    func snapped(_ p: CGPoint) -> CGPoint {
        func nearest(_ value: CGFloat, in guides: [CGFloat]) -> CGFloat {
            guard let best = guides.min(by: { abs($0-value) < abs($1-value) }), abs(best-value) <= tolerance else { return value }
            return best
        }
        return CGPoint(x: nearest(p.x, in: x), y: nearest(p.y, in: y))
    }
    func end(from start: CGPoint, toward p: CGPoint, ratio: CGFloat?, in bounds: CGRect) -> CGPoint {
        guard let ratio, ratio > 0 else { return snapped(p) }
        let signX: CGFloat = p.x >= start.x ? 1 : -1
        let signY: CGFloat = p.y >= start.y ? 1 : -1
        let availableX = signX > 0 ? bounds.maxX-start.x : start.x-bounds.minX
        let availableY = signY > 0 ? bounds.maxY-start.y : start.y-bounds.minY
        let limit = max(0, min(availableX, availableY*ratio))
        var width = min(limit, max(abs(p.x-start.x), abs(p.y-start.y)*ratio))
        func point(_ w: CGFloat) -> CGPoint { CGPoint(x: start.x+w*signX, y: start.y+(w/ratio)*signY) }
        let raw = point(width), near = snapped(raw)
        var candidates = [CGFloat]()
        if near.x != raw.x { candidates.append((near.x-start.x)*signX) }
        if near.y != raw.y { candidates.append((near.y-start.y)*signY*ratio) }
        if let nearest = candidates.filter({ $0 >= 0 && $0 <= limit }).min(by: { abs($0-width) < abs($1-width) }) { width = nearest }
        return point(width)
    }
}

enum EditorHighlightGuide {
    // Work on a small strip near the pointer. Vision returns only geometry.
    static func lines(in patch: CGImage, documentRect: CGRect) -> [CGRect] {
        let request = VNDetectTextRectanglesRequest()
        request.reportCharacterBoxes = false
        do { try VNImageRequestHandler(cgImage: patch, options: [:]).perform([request]) }
        catch { return [] }
        return (request.results ?? []).map { result in
            let normalized = result.boundingBox
            return CGRect(x: documentRect.minX+normalized.minX*documentRect.width, y: documentRect.minY+normalized.minY*documentRect.height,
                          width: normalized.width*documentRect.width, height: normalized.height*documentRect.height)
        }
    }
    static func fitted(_ mark: EditorMark, to lines: [CGRect]) -> EditorMark {
        guard mark.tool == .highlight, mark.points.count >= 2 else { return mark }
        let dx = abs(mark.last.x-mark.first.x)
        guard dx >= max(6,mark.weight*2) else { return mark }
        let strokeMinY = mark.points.map(\.y).min() ?? mark.first.y
        let strokeMaxY = mark.points.map(\.y).max() ?? mark.first.y
        let center = (mark.first.y+mark.last.y)/2
        let candidates = lines.filter { line in
            line.height >= 3 && strokeMaxY-strokeMinY <= max(3,line.height*0.9) &&
            abs(center-line.midY) <= line.height*0.7 && mark.first.x >= line.minX-line.height && mark.first.x <= line.maxX+line.height
        }
        guard let line = candidates.min(by: { abs($0.midY-center) < abs($1.midY-center) }) else { return mark }
        var fitted = mark
        fitted.points = [CGPoint(x: mark.first.x,y: line.midY), CGPoint(x: mark.last.x,y: line.midY)]
        fitted.weight = min(512, max(0.25,line.height*1.12/4))
        return fitted
    }
}

enum EditorFailure: String, LocalizedError {
    case badImage = "This image couldn’t be read. Choose an image up to 64 megapixels and 32,768 pixels per side."
    case badProject = "This file isn’t a supported editor project."
    case tooLarge = "The image, including its frame, must fit within 64 megapixels and 32,768 pixels per side."
    case projectTooLarge = "Editable projects must be smaller than 512 MB."
    case fileTooLarge = "This image file is too large to open."
    case animationTooLarge = "This animation exceeds the preview limits of 1,200 frames, 256 megapixels across all frames, or a 128 MB file."
    case projectWorkload = "The project exceeds its combined limit of 128 megapixels of source images or one million drawing points."
    case encode = "The image couldn’t be saved."
    var errorDescription: String? { rawValue }
}

enum FramebarImageInput {
    static let maxFileBytes = 320 * 1024 * 1024
    static let maxGIFBytes = 128 * 1024 * 1024
    static let maxGIFFrames = 1_200
    static let maxGIFPixels = 256 * 1024 * 1024
    private static let cacheOff = [kCGImageSourceShouldCache: false] as CFDictionary

    // Read the same regular file that was measured, with a hard byte ceiling even
    // if the file grows while being read. Decode the resulting snapshot only.
    static func fileData(at url: URL, limit: Int, tooLarge: EditorFailure) throws -> Data {
        guard url.isFileURL else { throw EditorFailure.badImage }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK) } ?? -1
        }
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size > 0 else { throw EditorFailure.badImage }
        guard info.st_size <= limit else { throw tooLarge }
        var data = Data()
        data.reserveCapacity(min(Int(info.st_size), 4 * 1024 * 1024))
        while true {
            let next = min(1024 * 1024, limit-data.count+1)
            guard let chunk = try handle.read(upToCount: next), !chunk.isEmpty else { break }
            guard chunk.count <= limit-data.count else { throw tooLarge }
            data.append(chunk)
        }
        guard !data.isEmpty else { throw EditorFailure.badImage }
        return data
    }

    struct Checked {
        let source: CGImageSource
        let size: CGSize
        let orientation: Int
        var pixelCount: Int { Int(size.width) * Int(size.height) }
    }

    private static func metadata(_ source: CGImageSource, index: Int) throws -> (CGSize, Int) {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, cacheOff) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              EditorSheet.validSize(CGSize(width: w, height: h)) else { throw EditorFailure.badImage }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        guard (1...8).contains(orientation) else { throw EditorFailure.badImage }
        return (CGSize(width: w, height: h), orientation)
    }
    static func inspect(_ data: Data, gifRequired: Bool = false, pngRequired: Bool = false,
                        frameLimit: Int = maxGIFFrames, animationPixels: Int = maxGIFPixels) throws -> Checked {
        guard !data.isEmpty, data.count <= maxFileBytes else { throw EditorFailure.fileTooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, cacheOff),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .image), type != .svg else { throw EditorFailure.badImage }
        let count = CGImageSourceGetCount(source)
        guard count > 0, !gifRequired || type == .gif, !pngRequired || (type == .png && count == 1) else { throw EditorFailure.badImage }
        if type == .gif {
            guard data.count <= maxGIFBytes, count <= frameLimit, data.count >= 10 else { throw EditorFailure.animationTooLarge }
        }
        let (firstSize, orientation) = try metadata(source, index: 0)
        if type == .gif {
            // A frame can be a small patch on a larger logical screen. Animation
            // compositing needs a full canvas for each displayed frame.
            let header = Array(data.prefix(10))
            let w = Int(header[6]) | (Int(header[7]) << 8)
            let h = Int(header[8]) | (Int(header[9]) << 8)
            guard EditorSheet.validSize(CGSize(width: w, height: h)) else { throw EditorFailure.animationTooLarge }
            var remaining = animationPixels
            for index in 0..<count {
                let frame = index == 0 ? firstSize : try metadata(source, index: index).0
                let pixels = max(w*h, Int(frame.width)*Int(frame.height))
                guard pixels <= remaining else { throw EditorFailure.animationTooLarge }
                remaining -= pixels
            }
        }
        return Checked(source: source, size: firstSize, orientation: orientation)
    }
    static func decode(_ checked: Checked, maxPixels: Int = EditorProjectBudget.maxPixels) throws -> CGImage {
        guard checked.pixelCount <= maxPixels else { throw EditorFailure.projectWorkload }
        let image: CGImage?
        if checked.orientation == 1 {
            image = CGImageSourceCreateImageAtIndex(checked.source, 0, cacheOff)
        } else {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCache: false,
                kCGImageSourceThumbnailMaxPixelSize: Int(max(checked.size.width, checked.size.height))]
            image = CGImageSourceCreateThumbnailAtIndex(checked.source, 0, options as CFDictionary)
        }
        let rotated = (5...8).contains(checked.orientation)
        let expected = rotated ? CGSize(width: checked.size.height, height: checked.size.width) : checked.size
        guard let image, image.width == Int(expected.width), image.height == Int(expected.height) else { throw EditorFailure.badImage }
        return image
    }
    static func raster(at url: URL, maxPixels: Int = EditorProjectBudget.maxPixels) throws -> EditorRaster {
        let data = try fileData(at: url, limit: maxFileBytes, tooLarge: .fileTooLarge)
        return EditorRaster(try decode(inspect(data), maxPixels: maxPixels))
    }
    static func still(at url: URL) throws -> NSImage {
        image(from: try raster(at: url).cg)
    }
    static func image(from cg: CGImage, logicalSize: CGSize? = nil) -> NSImage {
        // NSImage(cgImage:size:) may advertise a synthetic 2x representation.
        // A concrete bitmap retains the validated pixel grid independently of the display.
        let size = logicalSize ?? CGSize(width: cg.width, height: cg.height)
        let bitmap = NSBitmapImageRep(cgImage: cg)
        bitmap.size = size
        let result = NSImage(size: size)
        result.addRepresentation(bitmap)
        return result
    }
    static func animatedGIF(at url: URL) throws -> NSImage {
        let data = try fileData(at: url, limit: maxGIFBytes, tooLarge: .animationTooLarge)
        _ = try inspect(data, gifRequired: true)
        guard let image = NSImage(data: data) else { throw EditorFailure.badImage }
        return image
    }
}

final class EditorProjectBudget {
    static let maxPixels = 128 * 1024 * 1024
    static let maxPoints = 1_000_000
    static let maxMarks = 20_000
    private(set) var remainingPixels: Int
    private var remainingPoints: Int
    init(pixels: Int = maxPixels, points: Int = maxPoints) {
        remainingPixels = pixels
        remainingPoints = points
    }
    func addPixels(_ count: Int) throws {
        guard count > 0, count <= remainingPixels else { throw EditorFailure.projectWorkload }
        remainingPixels -= count
    }
    func addPoints(_ count: Int) throws {
        guard count > 0, count <= remainingPoints else { throw EditorFailure.projectWorkload }
        remainingPoints -= count
    }

    private static let budgetKey = CodingUserInfoKey(rawValue: "FramebarProjectBudget")!
    static func preflight(_ data: Data, pixels: Int = maxPixels, points: Int = maxPoints) throws {
        let reader = PropertyListDecoder()
        reader.userInfo[budgetKey] = EditorProjectBudget(pixels: pixels, points: points)
        _ = try reader.decode(Envelope.self, from: data)
    }
    private struct Envelope: Decodable {
        enum Keys: String, CodingKey { case version, base, backgroundImage, marks, bitmap, points }
        init(from decoder: Decoder) throws {
            guard let budget = decoder.userInfo[EditorProjectBudget.budgetKey] as? EditorProjectBudget else { throw EditorFailure.badProject }
            let file = try decoder.container(keyedBy: Keys.self)
            guard try file.decode(Int.self, forKey: .version) == 1 else { throw EditorFailure.badProject }
            func countImage(_ bytes: Data) throws { try budget.addPixels(FramebarImageInput.inspect(bytes, pngRequired: true).pixelCount) }
            try countImage(file.decode(Data.self, forKey: .base))
            if let photo = try file.decodeIfPresent(Data.self, forKey: .backgroundImage) { try countImage(photo) }
            var marks = try file.nestedUnkeyedContainer(forKey: .marks)
            guard let count = marks.count, count <= EditorProjectBudget.maxMarks else { throw EditorFailure.badProject }
            while !marks.isAtEnd {
                let mark = try marks.nestedContainer(keyedBy: Keys.self)
                let points = try mark.nestedUnkeyedContainer(forKey: .points)
                guard let count = points.count else { throw EditorFailure.badProject }
                try budget.addPoints(count)
                if let bitmap = try mark.decodeIfPresent(Data.self, forKey: .bitmap) { try countImage(bitmap) }
            }
        }
    }
}

final class EditorRaster: Codable {
    let cg: CGImage
    init(_ cg: CGImage) { self.cg = cg }

    convenience init(nsImage: NSImage) throws {
        let native = nsImage.representations.filter { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }
        guard native.allSatisfy({ EditorSheet.validSize(CGSize(width: $0.pixelsWide, height: $0.pixelsHigh)) }) else { throw EditorFailure.badImage }
        if native.count == 1, let bitmap = native[0] as? NSBitmapImageRep, let cg = bitmap.cgImage {
            guard EditorSheet.validSize(CGSize(width: cg.width, height: cg.height)) else { throw EditorFailure.badImage }
            self.init(cg)
            return
        }
        if native.isEmpty {
            // AppKit may rasterize a vector or drawing handler at Retina scale.
            let retinaSize = CGSize(width: ceil(nsImage.size.width*2), height: ceil(nsImage.size.height*2))
            guard EditorSheet.validSize(retinaSize) else { throw EditorFailure.badImage }
        }
        guard let cg = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil),
              EditorSheet.validSize(CGSize(width: cg.width, height: cg.height)) else { throw EditorFailure.badImage }
        self.init(cg)
    }

    convenience init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(Data.self)
        self.init(try FramebarImageInput.decode(FramebarImageInput.inspect(value, pngRequired: true)))
    }

    func encode(to encoder: Encoder) throws {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw EditorFailure.encode }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { throw EditorFailure.encode }
        var container = encoder.singleValueContainer()
        try container.encode(data as Data)
    }
}

struct EditorMark: Codable {
    var id = UUID()
    var tool: EditorTool
    var points: [CGPoint]
    var ink: EditorInk
    var weight: CGFloat
    var text = ""
    var filled: Bool?
    var arrowHead: EditorArrowHead?
    var arrowBend: EditorArrowBend?
    var textStyle: EditorTextStyle?
    var smoothPencil: Bool?
    var randomizedMosaic: Bool?
    var mosaicSeed: UInt32?
    var bitmap: EditorRaster?
    var transform = CGAffineTransform.identity
    var clip: CGRect?

    var first: CGPoint { points.first ?? .zero }
    var last: CGPoint { points.last ?? first }
    var font: NSFont {
        let size = max(11, weight * 4 + 9)
        switch tool == .text ? textStyle ?? .plain : .plain {
        case .title: return .systemFont(ofSize: size*1.45, weight: .heavy)
        case .caption: return .systemFont(ofSize: size*0.82, weight: .regular)
        case .code: return .monospacedSystemFont(ofSize: size, weight: .medium)
        case .outline: return .systemFont(ofSize: size*1.15, weight: .black)
        default: return .systemFont(ofSize: size, weight: .semibold)
        }
    }
    var textPadding: CGFloat { (textStyle == .label || textStyle == .callout) ? max(3, weight*1.1) : 0 }
    var arrowControl: CGPoint? {
        guard tool == .arrow, let bend = arrowBend, bend != .straight else { return nil }
        let factor: CGFloat = bend == .left ? 0.38 : -0.38
        return CGPoint(x: (first.x+last.x)/2-(last.y-first.y)*factor, y: (first.y+last.y)/2+(last.x-first.x)*factor)
    }
    var counterRadius: CGFloat { max(10, weight * 2.75 + 5, (text as NSString).size(withAttributes: [.font: font]).width / 2 + 5) }
    var box: CGRect {
        CGRect(x: min(first.x, last.x), y: min(first.y, last.y), width: abs(first.x-last.x), height: abs(first.y-last.y))
    }
    var localBounds: CGRect {
        switch tool {
        case .text:
            let size = (text as NSString).size(withAttributes: [.font: font])
            return CGRect(origin: first, size: size).insetBy(dx: -textPadding, dy: -textPadding)
        case .number:
            let r = counterRadius
            return CGRect(x: first.x-r, y: first.y-r, width: r*2, height: r*2)
        case .pencil, .highlight:
            let extents = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
            let fat = (tool == .highlight ? weight * 4 : weight) / 2
            return extents.insetBy(dx: -fat, dy: -fat)
        case .arrow:
            let curveBounds = arrowControl.map { box.union(CGRect(origin: $0, size: .zero)) } ?? box
            return curveBounds.insetBy(dx: -max(5,weight*2.2), dy: -max(5,weight*2.2))
        case .line, .rectangle, .ellipse:
            return box.insetBy(dx: -weight/2, dy: -weight/2)
        default: return box
        }
    }
    var bounds: CGRect {
        let b = localBounds.applying(transform)
        return clip.map { b.intersection($0) } ?? b
    }
    func secureRegion(in canvas: CGRect) -> CGRect {
        let coverage = box.integral.applying(transform)
        let allowed = clip.map { canvas.intersection($0) } ?? canvas
        return coverage.intersection(allowed).integral.intersection(canvas)
    }
    mutating func changeCoordinates(_ change: CGAffineTransform) {
        transform = transform.concatenating(change)
        clip = clip.map { $0.applying(change) }
    }
}

struct EditorSheet: Codable {
    var version = 1
    var base: EditorRaster
    var size: CGSize
    var baseTransform = CGAffineTransform.identity
    var baseClip: CGRect?
    var marks: [EditorMark] = []
    var backdrop = EditorBackdrop.original
    var padding: Int = 48
    var frameAspect: EditorAspect?
    var frameAlignment: EditorAlignment?
    var backgroundImage: EditorRaster?

    init(base: EditorRaster) {
        self.base = base
        self.size = CGSize(width: base.cg.width, height: base.cg.height)
    }

    var inset: CGFloat { backdrop == .original ? 0 : CGFloat(padding) }
    var outputSize: CGSize {
        let w = size.width+2*inset, h = size.height+2*inset
        guard backdrop != .original, let ratio = frameAspect?.ratio else { return CGSize(width: w, height: h) }
        return CGSize(width: ceil(max(w, h*ratio)), height: ceil(max(h, w/ratio)))
    }
    var contentOrigin: CGPoint {
        let anchor = frameAlignment ?? .center
        let extraW = max(0,outputSize.width-size.width-2*inset), extraH = max(0,outputSize.height-size.height-2*inset)
        return CGPoint(x: inset+(extraW*anchor.x).rounded(), y: inset+(extraH*anchor.y).rounded())
    }
    var bounds: CGRect { CGRect(origin: .zero, size: size) }
    static func validSize(_ size: CGSize) -> Bool {
        size.width >= 1 && size.height >= 1 && size.width <= 32_768 && size.height <= 32_768 &&
        size.width.rounded() == size.width && size.height.rounded() == size.height && size.width*size.height <= 64 * 1024 * 1024
    }

    func workload(excludingBackground: Bool = false) throws -> EditorProjectBudget {
        let budget = EditorProjectBudget()
        guard marks.count <= EditorProjectBudget.maxMarks else { throw EditorFailure.badProject }
        func add(_ raster: EditorRaster) throws {
            try budget.addPixels(raster.cg.width * raster.cg.height)
        }
        try add(base)
        if !excludingBackground, let backgroundImage { try add(backgroundImage) }
        for mark in marks {
            try budget.addPoints(mark.points.count)
            if let image = mark.bitmap { try add(image) }
        }
        return budget
    }

    func validate() throws {
        _ = try workload()
        guard version == 1, (0...512).contains(padding), Self.validSize(size), Self.validSize(outputSize),
              baseTransform.editorIsValid, baseClip?.editorIsValid != false, backdrop != .photo || backgroundImage != nil else { throw EditorFailure.badProject }
        for mark in marks {
            guard !mark.points.isEmpty, mark.points.count <= 1_000_000, mark.points.allSatisfy({ $0.editorIsValid }),
                  (0.25...512).contains(mark.weight), mark.text.count < 100_000, mark.transform.editorIsValid,
                  mark.clip?.editorIsValid != false, [mark.ink.r, mark.ink.g, mark.ink.b].allSatisfy({ (0...1).contains($0) }),
                  mark.tool != .image || mark.bitmap != nil else { throw EditorFailure.badProject }
        }
    }

    mutating func transform(by change: CGAffineTransform, to newSize: CGSize) {
        baseTransform = baseTransform.concatenating(change)
        baseClip = baseClip.map { $0.applying(change) }
        for i in marks.indices { marks[i].changeCoordinates(change) }
        size = newSize
    }

    mutating func clipTo(_ box: CGRect) {
        // Empty clips are real exclusions. Keep them finite so projects round-trip cleanly.
        func clipped(_ previous: CGRect?) -> CGRect {
            let intersection = (previous ?? box).intersection(box)
            return intersection.isNull ? .zero : intersection
        }
        baseClip = clipped(baseClip)
        for i in marks.indices { marks[i].clip = clipped(marks[i].clip) }
    }
}

private extension CGPoint {
    var editorIsValid: Bool { x.isFinite && y.isFinite && abs(x) < 1e12 && abs(y) < 1e12 }
}
private extension CGRect {
    var editorIsValid: Bool { origin.editorIsValid && width.isFinite && height.isFinite && width >= 0 && height >= 0 }
}
private extension CGAffineTransform {
    var editorIsValid: Bool { [a,b,c,d,tx,ty].allSatisfy { $0.isFinite && abs($0) < 1e12 } && abs(a*d-b*c) > 1e-18 }
}

@MainActor
enum EditorRenderer {
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let effects = CIContext(options: [.cacheIntermediates: false])
    private static let softwareEffects = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

    private static func context(_ size: CGSize) -> CGContext? {
        guard EditorSheet.validSize(size) else { return nil }
        return CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw EditorFailure.encode }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw EditorFailure.encode }
        return data as Data
    }

    // Mask each source raster on its own pixel grid before any resampling. Otherwise
    // interpolation can carry a hidden edge pixel into a neighboring output pixel.
    private static func protectedRaster(_ source: CGImage, transform: CGAffineTransform, clip: CGRect?, covers: [CGRect]) -> CGImage? {
        guard !covers.isEmpty || clip != nil else { return source }
        let size = CGSize(width: source.width, height: source.height)
        let bounds = CGRect(origin: .zero, size: size)
        let inverse = transform.inverted()
        let sourceClip = clip.map { $0.applying(inverse).intersection(bounds) }
        let masks = covers.map { $0.applying(inverse).integral.intersection(bounds) }.filter { !$0.isNull && !$0.isEmpty }
        guard !masks.isEmpty || (sourceClip != nil && sourceClip != bounds) else { return source }
        guard let safe = context(size) else { return nil }
        safe.setShouldAntialias(false)
        if let sourceClip { safe.clip(to: sourceClip.isNull ? .zero : sourceClip) }
        safe.draw(source, in: bounds)
        safe.setBlendMode(.copy)
        safe.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        masks.forEach { safe.fill($0) }
        return safe.makeImage()
    }

    static func render(_ sheet: EditorSheet) -> CGImage? {
        guard let ctx = context(sheet.size), EditorSheet.validSize(sheet.outputSize) else { return nil }
        var masks = sheet.marks.enumerated().compactMap { i, mark -> (Int, CGRect)? in
            guard mark.tool == .redact else { return nil }
            let area = mark.secureRegion(in: sheet.bounds)
            return area.isEmpty ? nil : (i, area)
        }[...]
        guard let base = protectedRaster(sheet.base.cg, transform: sheet.baseTransform, clip: sheet.baseClip, covers: masks.map { $0.1 }) else { return nil }
        ctx.interpolationQuality = .high
        ctx.saveGState()
        if let clip = sheet.baseClip { ctx.clip(to: clip) }
        ctx.concatenate(sheet.baseTransform)
        ctx.draw(base, in: CGRect(x: 0, y: 0, width: base.width, height: base.height))
        ctx.restoreGState()
        // Spotlight marks are holes in one dimming effect. Keep this effect at
        // the first spotlight's layer, leaving subsequent annotations on top.
        var spotlights = sheet.marks.filter { $0.tool == .spotlight }
        for (index, stored) in sheet.marks.enumerated() {
            if stored.tool == .spotlight {
                if !spotlights.isEmpty {
                    drawSpotlights(spotlights, in: ctx, canvas: sheet.bounds)
                    spotlights.removeAll()
                }
                continue
            }
            var mark = stored
            if masks.first?.0 == index { masks = masks.dropFirst() }
            if mark.tool == .image, let original = mark.bitmap?.cg, !mark.box.isEmpty {
                let box = mark.box
                let placement = CGAffineTransform(a: box.width/CGFloat(original.width), b: 0, c: 0, d: box.height/CGFloat(original.height),
                                                  tx: box.minX, ty: box.minY).concatenating(mark.transform)
                guard let safe = protectedRaster(original, transform: placement, clip: mark.clip, covers: masks.map { $0.1 }) else { return nil }
                mark.bitmap = EditorRaster(safe)
            }
            draw(mark, in: ctx, canvas: sheet.bounds, liveEffects: true)
        }
        guard let content = ctx.makeImage() else { return nil }
        if sheet.backdrop == .original { return content }
        guard let framed = context(sheet.outputSize) else { return nil }
        let overall = CGRect(origin: .zero, size: sheet.outputSize)
        if sheet.backdrop == .photo, let photo = sheet.backgroundImage?.cg {
            let factor = max(overall.width/CGFloat(photo.width),overall.height/CGFloat(photo.height))
            let size = CGSize(width: CGFloat(photo.width)*factor, height: CGFloat(photo.height)*factor)
            framed.interpolationQuality = .high
            framed.draw(photo, in: CGRect(x: (overall.width-size.width)/2, y: (overall.height-size.height)/2, width: size.width, height: size.height))
        } else if sheet.backdrop != .clear {
            let colors = sheet.backdrop.gradient.map(\.cgColor) as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                framed.drawLinearGradient(gradient, start: CGPoint(x: 0, y: overall.maxY), end: CGPoint(x: overall.maxX, y: 0), options: [])
            }
        }
        let card = CGRect(origin: sheet.contentOrigin, size: sheet.size)
        let radius = min(sheet.inset * 0.27, 20, min(card.width, card.height) / 4)
        let path = CGPath(roundedRect: card, cornerWidth: radius, cornerHeight: radius, transform: nil)
        // Cast a shadow from the clipped screenshot's alpha. The group keeps
        // the rounded clip on the content while allowing its shadow outside.
        framed.saveGState()
        if sheet.inset > 0 {
            framed.setShadow(offset: CGSize(width: 0, height: -sheet.inset * 0.10),
                             blur: sheet.inset * 0.35, color: NSColor.black.withAlphaComponent(0.32).cgColor)
        }
        framed.beginTransparencyLayer(in: card, auxiliaryInfo: nil)
        framed.saveGState()
        framed.addPath(path)
        framed.clip()
        framed.draw(content, in: card)
        framed.restoreGState()
        framed.endTransparencyLayer()
        framed.restoreGState()
        return framed.makeImage()
    }

    private static func drawSpotlights(_ marks: [EditorMark], in ctx: CGContext, canvas: CGRect) {
        let regions = marks.compactMap { mark -> (scope: CGRect, opening: CGRect)? in
            let scope = mark.clip.map { canvas.intersection($0) } ?? canvas
            let opening = mark.box.applying(mark.transform).intersection(scope).integral.intersection(scope)
            return opening.isNull || opening.isEmpty ? nil : (scope, opening)
        }
        guard !regions.isEmpty else { return }
        ctx.saveGState()
        ctx.setAlpha(0.62)
        ctx.beginTransparencyLayer(in: canvas, auxiliaryInfo: nil)
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(regions.map(\.scope))
        for region in regions { ctx.clear(region.opening) }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private static func drawMosaic(_ patch: CGImage, in region: CGRect, mark: EditorMark, context: CGContext) -> Bool {
        let width = min(patch.width, 128), height = min(patch.height, 128)
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let samples = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width*4,
                                      space: space, bitmapInfo: format), let raw = samples.data?.assumingMemoryBound(to: UInt8.self) else { return false }
        samples.interpolationQuality = .high
        samples.draw(patch, in: CGRect(x: 0,y: 0,width: width,height: height))
        var seed = mark.mosaicSeed ?? 1
        func random() -> CGFloat {
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return CGFloat(seed)/CGFloat(UInt32.max)
        }
        let cell = max(5, mark.weight*2.5, sqrt(region.width*region.height/8_000))
        context.setShouldAntialias(false)
        context.setBlendMode(.copy)
        var bottom: CGFloat = 0
        while bottom < region.height {
            let h = min(region.height-bottom, max(1,(cell*(0.7+random()*0.7)).rounded()))
            var left: CGFloat = 0
            while left < region.width {
                let w = min(region.width-left, max(1,(cell*(0.7+random()*0.7)).rounded()))
                let sampleX = Int((left+w*(0.3+random()*0.4))*CGFloat(width)/region.width)
                let sampleY = Int((bottom+h*(0.3+random()*0.4))*CGFloat(height)/region.height)
                let offset = ((height-1-min(height-1,sampleY))*width+min(width-1,sampleX))*4
                let alpha = CGFloat(raw[offset+3]), divisor = max(1,alpha)
                context.setFillColor(red: CGFloat(raw[offset])/divisor, green: CGFloat(raw[offset+1])/divisor,
                                     blue: CGFloat(raw[offset+2])/divisor, alpha: alpha/255)
                context.fill(CGRect(x: region.minX+left, y: region.minY+bottom, width: w, height: h))
                left += w
            }
            bottom += h
        }
        return true
    }

    static func draw(_ mark: EditorMark, in ctx: CGContext, canvas: CGRect, liveEffects: Bool) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if let clip = mark.clip, mark.tool != .redact { ctx.clip(to: clip) }
        let allowed = mark.clip.map { canvas.intersection($0) } ?? canvas
        let region = mark.box.applying(mark.transform).intersection(allowed).integral.intersection(canvas)
        switch mark.tool {
        case .redact:
            let region = mark.secureRegion(in: canvas)
            guard !region.isEmpty else { return }
            ctx.setShouldAntialias(false)
            ctx.setBlendMode(.copy)
            ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
            ctx.fill(region)
            return
        case .blur, .pixelate:
            guard !region.isEmpty else { return }
            if liveEffects, let source = ctx.makeImage() {
                let area = CGRect(x: region.minX, y: canvas.height-region.maxY, width: region.width, height: region.height)
                if let patch = source.cropping(to: area) {
                    if mark.tool == .pixelate, mark.randomizedMosaic == true, drawMosaic(patch, in: region, mark: mark, context: ctx) { return }
                    let input = CIImage(cgImage: patch)
                    let filter = mark.tool == .blur ? "CIGaussianBlur" : "CIPixellate"
                    let parameter = mark.tool == .blur ? kCIInputRadiusKey : kCIInputScaleKey
                    let output = input.clampedToExtent().applyingFilter(filter, parameters: [parameter: max(5, mark.weight*2.5)])
                    if let result = effects.createCGImage(output, from: input.extent) ?? softwareEffects.createCGImage(output, from: input.extent) {
                        ctx.setBlendMode(.copy)
                        ctx.draw(result, in: region)
                        return
                    }
                }
            }
            ctx.setFillColor(NSColor.black.withAlphaComponent(liveEffects ? 1 : 0.5).cgColor)
            ctx.fill(region)
            return
        case .spotlight:
            drawSpotlights([mark], in: ctx, canvas: canvas)
            return
        default: break
        }
        ctx.concatenate(mark.transform)
        ctx.setLineWidth(mark.weight)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        let ink = mark.ink.nsColor
        ctx.setStrokeColor(ink.cgColor)
        ctx.setFillColor(ink.cgColor)
        switch mark.tool {
        case .rectangle:
            if mark.filled == true { ctx.fill(mark.box) } else { ctx.stroke(mark.box) }
        case .ellipse:
            if mark.filled == true { ctx.fillEllipse(in: mark.box) } else { ctx.strokeEllipse(in: mark.box) }
        case .line, .arrow:
            ctx.move(to: mark.first)
            if let control = mark.arrowControl { ctx.addQuadCurve(to: mark.last, control: control) }
            else { ctx.addLine(to: mark.last) }
            ctx.strokePath()
            if mark.tool == .arrow {
                let dx = mark.last.x-mark.first.x, dy = mark.last.y-mark.first.y
                let length = hypot(dx, dy)
                guard length > 0 else { return }
                let style = mark.arrowHead ?? .open
                let head = min(length * (style.hasTwoEnds ? 0.42 : 0.65), max(10, mark.weight*4.5))
                func drawHead(at tip: CGPoint, from previous: CGPoint) {
                    let distance = hypot(tip.x-previous.x, tip.y-previous.y)
                    guard distance > 0 else { return }
                    let ux = (tip.x-previous.x)/distance, uy = (tip.y-previous.y)/distance
                    let back = CGPoint(x: tip.x-head*ux, y: tip.y-head*uy)
                    ctx.move(to: CGPoint(x: back.x+head*0.45*uy, y: back.y-head*0.45*ux))
                    ctx.addLine(to: tip)
                    ctx.addLine(to: CGPoint(x: back.x-head*0.45*uy, y: back.y+head*0.45*ux))
                    if style.isSolid { ctx.closePath(); ctx.drawPath(using: .fillStroke) } else { ctx.strokePath() }
                }
                drawHead(at: mark.last, from: mark.arrowControl ?? mark.first)
                if style.hasTwoEnds { drawHead(at: mark.first, from: mark.arrowControl ?? mark.last) }
            }
        case .pencil, .highlight:
            if mark.tool == .highlight {
                ctx.setStrokeColor(ink.withAlphaComponent(0.40).cgColor)
                ctx.setFillColor(ink.withAlphaComponent(0.40).cgColor)
                ctx.setLineWidth(mark.weight*4)
            }
            if mark.points.count == 1 {
                let w = mark.weight * (mark.tool == .highlight ? 4 : 1)
                ctx.fillEllipse(in: CGRect(x: mark.first.x-w/2, y: mark.first.y-w/2, width: w, height: w))
            } else {
                if mark.tool == .pencil, mark.smoothPencil == true, mark.points.count > 2 {
                    ctx.move(to: mark.first)
                    for i in 1..<(mark.points.count-1) {
                        let pt = mark.points[i], next = mark.points[i+1]
                        ctx.addQuadCurve(to: CGPoint(x: (pt.x+next.x)/2, y: (pt.y+next.y)/2), control: pt)
                    }
                    ctx.addLine(to: mark.last)
                } else { ctx.addLines(between: mark.points) }
                ctx.strokePath()
            }
        case .text, .number:
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            defer { NSGraphicsContext.restoreGraphicsState() }
            var origin = mark.first
            var color = ink
            if mark.tool == .number {
                ctx.fillEllipse(in: mark.localBounds)
                let measured = (mark.text as NSString).size(withAttributes: [.font: mark.font])
                origin = CGPoint(x: origin.x-measured.width/2, y: origin.y-measured.height/2)
                color = (mark.ink.r * 0.299 + mark.ink.g * 0.587 + mark.ink.b * 0.114) > 0.58 ? .black : .white
            }
            if mark.tool == .text, mark.textPadding > 0 {
                let card = CGPath(roundedRect: mark.localBounds, cornerWidth: mark.textPadding, cornerHeight: mark.textPadding, transform: nil)
                ctx.addPath(card)
                if mark.textStyle == .label {
                    ctx.setFillColor(ink.cgColor); ctx.fillPath(); color = mark.ink.contrastingColor
                } else {
                    ctx.setFillColor(NSColor.white.cgColor); ctx.setLineWidth(max(1, mark.weight/2)); ctx.drawPath(using: .fillStroke)
                    color = .black
                }
            }
            var attrs: [NSAttributedString.Key: Any] = [.font: mark.font, .foregroundColor: color]
            if mark.tool == .text, mark.textStyle == .outline {
                attrs[.strokeColor] = mark.ink.contrastingColor; attrs[.strokeWidth] = -4
            }
            (mark.text as NSString).draw(at: origin, withAttributes: attrs)
        case .image:
            if let image = mark.bitmap?.cg { ctx.draw(image, in: mark.box) }
        default: break
        }
    }
}
