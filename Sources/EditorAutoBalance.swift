import CoreGraphics

enum EditorAutoBalance {
    /// The input is the current, unframed render, including its edits and crop.
    /// Returns an inward-only crop in the editor's bottom-left coordinate system.
    static func balancedCrop(in image: CGImage) -> CGRect? {
        let width = image.width, height = image.height
        guard width > 1, height > 1, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let layout = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

        // Compare normalized premultiplied pixels. A translucent edge, a shadow,
        // or a single differing text pixel counts as content, even when faint.
        func bitmap(top: Int, rows: Int, x: Int = 0, columns: Int) -> CGContext? {
            let source = CGRect(x: x, y: top, width: columns, height: rows)
            guard let slice = image.cropping(to: source),
                  let context = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8,
                                          bytesPerRow: columns * 4, space: space, bitmapInfo: layout) else { return nil }
            context.setBlendMode(.copy)
            context.interpolationQuality = .none
            context.draw(slice, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return context
        }

        var votes: [UInt32: Int] = [:]
        for y in [0, height - 1] {
            for x in [0, width - 1] {
                guard let pixel = bitmap(top: y, rows: 1, x: x, columns: 1),
                      let bytes = pixel.data else { return nil }
                let value = withExtendedLifetime(pixel) { bytes.load(as: UInt32.self) }
                votes[value, default: 0] += 1
            }
        }
        guard let background = votes.first(where: { $0.value >= 3 })?.key else { return nil }

        var leftmost = width, rightmost = -1, topmost = height, bottommost = -1
        // Tiles bound scratch memory for long scrolling screenshots. Inspect only
        // each row's outside runs, without decoding content into a second document.
        for top in stride(from: 0, to: height, by: 64) {
            let count = min(64, height - top)
            guard let tile = bitmap(top: top, rows: count, columns: width),
                  let data = tile.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
            withExtendedLifetime(tile) {
                for y in 0..<count {
                    let row = data.advanced(by: y * width)
                    var left = 0
                    while left < width, row[left] == background { left += 1 }
                    if left == width { continue }
                    var right = width - 1
                    while right > left, row[right] == background { right -= 1 }
                    leftmost = min(leftmost, left)
                    rightmost = max(rightmost, right)
                    topmost = min(topmost, top + y)
                    bottommost = top + y
                }
            }
        }
        guard rightmost >= 0 else { return nil }
        let rightMargin = width - rightmost - 1
        let bottomMargin = height - bottommost - 1
        let horizontal = leftmost - rightMargin
        let vertical = bottomMargin - topmost
        guard horizontal != 0 || vertical != 0 else { return nil }
        return CGRect(x: max(horizontal, 0), y: max(vertical, 0),
                      width: width - abs(horizontal), height: height - abs(vertical))
    }
}
