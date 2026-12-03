import CoreGraphics
import Foundation

/// Compile with Sources/ScrollStitcher.swift and -D SCROLL_STITCH_TEST_MAIN to run alone.
enum ScrollStitchTests {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() throws {
        for axis in [ScrollAxis.vertical, .horizontal] {
            try checkScrolling(axis)
            try checkSparsePage(axis)
            try checkRepeatedPattern(axis)
            try checkFlatFrame(axis)
        }
    }

    private static func checkSparsePage(_ axis: ScrollAxis) throws {
        let extent = 252, cross = 204
        func page(_ position: Int, _ lane: Int) -> UInt8 {
            let line = position / 23
            let row = position % 23
            let lineEnd = 150 + Int(pattern(line, 0, 59)) % 42
            guard row >= 4, row <= 12, lane >= 14, lane < lineEnd, lane % 7 < 5 else { return 250 }
            let ink = pattern(line, lane / 7, 4)
            return (ink >> (row % 8)) & 1 == 1 || lane % 7 == 0 ? 44 : 250
        }
        var stitcher = ScrollStitcher(axis: axis)
        var previous = 0
        for offset in [0, 3, 22, 81, 120] {
            let frame = try image(axis: axis, extent: extent, cross: cross) { line, lane in
                page(line + offset, lane)
            }
            let result = try stitcher.add(frame)
            try require(result == (offset == 0 ? .first : .added(offset - previous)), "Missed sparse page text")
            previous = offset
        }
        let result = try stitcher.finish()
        let expected = try image(axis: axis, extent: extent + previous, cross: cross, paint: page)
        try require(result.dataProvider!.data! as Data == expected.dataProvider!.data! as Data, "Sparse page pixels changed")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(description: message) }
    }

    private static func checkScrolling(_ axis: ScrollAxis) throws {
        let extent = 192, cross = 124
        func view(offset: Int, bars: Bool, salt: Int = 0) throws -> CGImage {
            try image(axis: axis, extent: extent, cross: cross) { line, lane in
                if bars && line < 12 { return 24 }
                if bars && line >= extent - 12 { return 214 }
                return pattern(line + offset, lane, salt)
            }
        }
        for bars in [false, true] {
            var stitcher = ScrollStitcher(axis: axis)
            let first = try view(offset: 0, bars: bars)
            try require(try stitcher.add(first) == .first, "Missing initial frame")
            try require(try stitcher.add(first) == .stationary, "Duplicated a stationary frame")
            try require(try stitcher.add(view(offset: 41, bars: bars)) == .added(41), "Missed first overlap")
            try require(try stitcher.add(view(offset: 12, bars: bars)) == .unmatched, "Appended a reversed scroll")
            try require(try stitcher.add(view(offset: 199, bars: bars, salt: 394)) == .unmatched, "Accepted unrelated content")
            try require(try stitcher.add(view(offset: 210, bars: bars)) == .unmatched, "Accepted a jump without enough overlap")
            try require(try stitcher.add(view(offset: 118, bars: bars)) == .added(77), "Did not recover after lost overlap")
            let actual = try stitcher.finish()
            let expected = try image(axis: axis, extent: extent + 118, cross: cross) { line, lane in
                if bars && line < 12 { return 24 }
                if bars && line >= extent + 118 - 12 { return 214 }
                return pattern(line, lane, 0)
            }
            try require(actual.width == expected.width && actual.height == expected.height, "Wrong stitched dimensions")
            try require(actual.dataProvider!.data! as Data == expected.dataProvider!.data! as Data,
                        "Pixels differ from the source document")
        }
    }

    private static func checkRepeatedPattern(_ axis: ScrollAxis) throws {
        var stitcher = ScrollStitcher(axis: axis)
        for offset in [0, 7] {
            let repeated = try image(axis: axis, extent: 192, cross: 124) { line, lane in
                pattern((line + offset) % 23, lane, 0)
            }
            let result = try stitcher.add(repeated)
            try require(result == (offset == 0 ? .first : .unmatched), "Guessed a shift in repeated content")
        }
    }

    private static func checkFlatFrame(_ axis: ScrollAxis) throws {
        var stitcher = ScrollStitcher(axis: axis)
        let first = try image(axis: axis, extent: 192, cross: 124) { _, _ in 255 }
        let second = try image(axis: axis, extent: 192, cross: 124) { _, _ in 128 }
        _ = try stitcher.add(first)
        try require(try stitcher.add(second) == .unmatched, "Matched textureless views")
        let final = try stitcher.finish()
        try require(final.dataProvider!.data! as Data == first.dataProvider!.data! as Data, "An unmatched view replaced the first frame")
    }

    private static func pattern(_ line: Int, _ lane: Int, _ salt: Int) -> UInt8 {
        var value = UInt32(line + salt) &* 0x85ebca6b &+ UInt32(lane) &* 0xc2b2ae35
        value ^= value >> 13
        value = value &* 0x27d4eb2d
        return UInt8(truncatingIfNeeded: value >> 14)
    }

    private static func image(axis: ScrollAxis, extent: Int, cross: Int,
                              paint: (Int, Int) -> UInt8) throws -> CGImage {
        let w = axis == .vertical ? cross : extent
        let h = axis == .vertical ? extent : cross
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let value = axis == .vertical ? paint(y, x) : paint(x, y)
                let i = (y * w + x) * 4
                pixels[i] = value
                pixels[i + 1] = value
                pixels[i + 2] = value
            }
        }
        let bitmap = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue))
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let result = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bitmap, provider: provider,
                                   decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw Failure(description: "Couldn’t create a synthetic frame")
        }
        return result
    }
}

#if SCROLL_STITCH_TEST_MAIN
@main
private enum ScrollStitchTestMain {
    static func main() throws {
        try ScrollStitchTests.run()
        print("Scrolling capture tests passed")
    }
}
#endif
