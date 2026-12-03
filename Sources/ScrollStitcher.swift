import CoreGraphics
import Foundation

enum ScrollAxis: Sendable {
    case vertical, horizontal
}

enum ScrollStitchError: LocalizedError {
    case invalidFrame, changedSize, allocation, noFrames

    var errorDescription: String? {
        switch self {
        case .invalidFrame: return "Choose an area at least 48 pixels on each side and no larger than 18 megapixels."
        case .changedSize: return "The capture area changed size during scrolling."
        case .allocation: return "There wasn’t enough memory to assemble this capture."
        case .noFrames: return "There are no captured frames to save."
        }
    }
}

enum ScrollSample: Equatable {
    case first, stationary, added(Int), unmatched, limitReached
}

/// Pixel rows start at the top. Each additional frame needs a unique forward overlap.
struct ScrollStitcher {
    static let maxFramePixels = 18_000_000
    static let maxOutputPixels = 32_000_000
    static let maxSide = 32_000

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGBitmapInfo.byteOrder32Big.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    )

    private struct Frame {
        let width: Int
        let height: Int
        let bytes: Data
        let samples: [UInt8]
        let texture: [Int]
    }

    private struct Band {
        let length: Int
        let bytes: Data
    }

    private let axis: ScrollAxis
    private var previous: Frame?
    private var bands: [Band] = []
    private var pendingStart = 0
    private var advance = 0

    init(axis: ScrollAxis) { self.axis = axis }

    private func length(_ frame: Frame) -> Int {
        axis == .vertical ? frame.height : frame.width
    }

    var dimensions: (width: Int, height: Int)? {
        guard let previous else { return nil }
        return (previous.width + (axis == .horizontal ? advance : 0),
                previous.height + (axis == .vertical ? advance : 0))
    }

    mutating func add(_ image: CGImage) throws -> ScrollSample {
        if let previous, (image.width != previous.width || image.height != previous.height) {
            throw ScrollStitchError.changedSize
        }
        let frame = try makeFrame(image)
        guard let old = previous else {
            previous = frame
            return .first
        }
        guard let shift = match(old, frame) else { return .unmatched }
        guard shift > 0 else { return .stationary }
        let extent = length(frame)
        let cross = axis == .vertical ? frame.width : frame.height
        let newLength = extent + advance + shift
        guard newLength <= Self.maxSide, newLength <= Self.maxOutputPixels / cross else {
            return .limitReached
        }

        // A seam in the middle of the overlap keeps fixed headers and footers at the ends.
        let nextStart = (extent - shift) / 2
        let oldEnd = nextStart + shift
        bands.append(extract(old, from: pendingStart, to: oldEnd))
        previous = frame
        pendingStart = nextStart
        advance += shift
        return .added(shift)
    }

    func finish() throws -> CGImage {
        guard let frame = previous, let size = dimensions else { throw ScrollStitchError.noFrames }
        let pixels: Data
        if bands.isEmpty {
            pixels = frame.bytes
        } else {
            let tail = extract(frame, from: pendingStart, to: length(frame))
            if axis == .vertical {
                var result = Data(capacity: size.width * size.height * 4)
                for band in bands { result.append(band.bytes) }
                result.append(tail.bytes)
                pixels = result
            } else {
                var result = Data(count: size.width * size.height * 4)
                result.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                    var x = 0
                    for band in bands + [tail] {
                        band.bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                            let stride = band.length * 4
                            for y in 0..<size.height {
                                destination.baseAddress!.advanced(by: (y * size.width + x) * 4)
                                    .copyMemory(from: source.baseAddress!.advanced(by: y * stride),
                                                byteCount: stride)
                            }
                        }
                        x += band.length
                    }
                }
                pixels = result
            }
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: size.width, height: size.height,
                                  bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: size.width * 4, space: Self.colorSpace,
                                  bitmapInfo: Self.bitmapInfo, provider: provider, decode: nil,
                                  shouldInterpolate: false, intent: .defaultIntent) else {
            throw ScrollStitchError.allocation
        }
        return image
    }

    private func extract(_ frame: Frame, from start: Int, to end: Int) -> Band {
        let count = end - start
        let bytes: Data = frame.bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            if axis == .vertical {
                let stride = frame.width * 4
                return Data(bytes: source.baseAddress!.advanced(by: start * stride), count: count * stride)
            }
            let stride = count * 4
            var result = Data(count: stride * frame.height)
            result.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                for y in 0..<frame.height {
                    destination.baseAddress!.advanced(by: y * stride).copyMemory(
                        from: source.baseAddress!.advanced(by: (y * frame.width + start) * 4),
                        byteCount: stride)
                }
            }
            return result
        }
        return Band(length: count, bytes: bytes)
    }

    private static let lanes = 32

    private func makeFrame(_ image: CGImage) throws -> Frame {
        let width = image.width, height = image.height
        guard min(width, height) >= 48, max(width, height) <= Self.maxSide,
              width <= Self.maxFramePixels / height else { throw ScrollStitchError.invalidFrame }
        let extent = axis == .vertical ? height : width
        let cross = axis == .vertical ? width : height
        var bytes = Data(count: width * height * 4)
        try bytes.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
            guard let context = CGContext(data: storage.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: Self.colorSpace, bitmapInfo: Self.bitmapInfo.rawValue) else {
                throw ScrollStitchError.allocation
            }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }

        let lanes = Self.lanes
        let inset = cross / 25
        let positions = (0..<lanes).map { inset + (2 * $0 + 1) * (cross - 2 * inset) / (2 * lanes) }
        var samples = [UInt8](repeating: 0, count: extent * lanes)
        bytes.withUnsafeBytes { (storage: UnsafeRawBufferPointer) in
            let source = storage.bindMemory(to: UInt8.self)
            for line in 0..<extent {
                for lane in 0..<lanes {
                    let pixel = axis == .vertical ? line * width + positions[lane] : positions[lane] * width + line
                    samples[line * lanes + lane] = source[pixel * 4 + lane % 3]
                }
            }
        }
        // Measure local variation along the scrolling direction. Uniform regions cannot prove a match.
        var texture = [Int](repeating: 0, count: extent)
        for line in 0..<extent {
            let nearby = (line + 5 < extent ? line + 5 : line - 5) * lanes
            let farther = (line + 13 < extent ? line + 13 : line - 13) * lanes
            for lane in 0..<lanes {
                let value = Int(samples[line * lanes + lane])
                texture[line] += (abs(value - Int(samples[nearby + lane]))
                                + abs(value - Int(samples[farther + lane]))) / 2
            }
        }
        return Frame(width: width, height: height, bytes: bytes, samples: samples, texture: texture)
    }

    private func match(_ old: Frame, _ new: Frame) -> Int? {
        let extent = length(old)
        let lanes = Self.lanes
        if old.samples == new.samples { return 0 }

        // Compare translated samples after excluding the outside edges where fixed UI often lives.
        // Normalize the difference by the texture in these same rows. A nearly blank overlap
        // or a repeated pattern with several plausible shifts is deliberately inconclusive.
        func score(_ shift: Int, lines: Int) -> Double {
            let overlap = extent - shift
            let inset = min(extent / 8, overlap / 4)
            let span = overlap - 2 * inset
            let lineCount = min(lines, span)
            var difference = 0, energy = 0, informative = 0
            for probe in 0..<lineCount {
                let j = inset + (2 * probe + 1) * span / (2 * lineCount)
                let i = j + shift
                let rowEnergy = (old.texture[i] + new.texture[j]) / 2
                energy += rowEnergy
                if rowEnergy >= lanes * 3 { informative += 1 }
                let a = i * lanes, b = j * lanes
                for lane in 0..<lanes {
                    difference += abs(Int(old.samples[a + lane]) - Int(new.samples[b + lane]))
                }
            }
            guard informative >= max(3, lineCount / 8), energy >= lineCount * lanes * 2 else {
                return .infinity
            }
            return Double(difference) / Double(energy)
        }

        let zero = score(0, lines: 71)
        if zero < 0.008 { return 0 }
        let last = extent * 7 / 10
        var scores = [Double](repeating: .infinity, count: last + 1)
        var best = 0, bestScore = Double.infinity
        for shift in 1...last {
            let error = score(shift, lines: 35)
            scores[shift] = error
            if error < bestScore {
                best = shift
                bestScore = error
            }
        }
        guard best > 0, bestScore < 0.32 else { return nil }
        let confirmed = score(best, lines: 117)
        guard confirmed < 0.28, zero > confirmed + 0.045 else { return nil }
        // A distinct second good offset indicates repeated content or too little overlap.
        for shift in 1...last where abs(shift - best) > 2 && scores[shift] < confirmed + 0.15 {
            if score(shift, lines: 117) < confirmed + 0.11 { return nil }
        }
        if best > 1 && scores[best - 1] == bestScore { return nil }
        if best < last && scores[best + 1] == bestScore { return nil }
        return best
    }
}
