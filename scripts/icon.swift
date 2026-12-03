import AppKit
import ImageIO
import UniformTypeIdentifiers

// Draw at each icon size so Finder and the small-size variants stay sharp.
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
for base in [16, 32, 128, 256, 512] {
    for density in [1, 2] {
        let size = base * density
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let factor = CGFloat(size) / 128
        ctx.scaleBy(x: factor, y: factor)
        let shape = CGPath(roundedRect: CGRect(x: 6, y: 6, width: 116, height: 116), cornerWidth: 28, cornerHeight: 28, transform: nil)
        ctx.addPath(shape); ctx.clip()
        let gradient = CGGradient(colorsSpace: space, colors: [CGColor(srgbRed: 0.16, green: 0.75, blue: 0.70, alpha: 1),
                                                                  CGColor(srgbRed: 0.02, green: 0.27, blue: 0.35, alpha: 1)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 23, y: 120), end: CGPoint(x: 103, y: 10), options: [.drawsBeforeStartLocation,.drawsAfterEndLocation])
        ctx.setStrokeColor(CGColor(srgbRed: 0.93, green: 1, blue: 0.98, alpha: 1))
        ctx.setLineCap(.round); ctx.setLineJoin(.round); ctx.setLineWidth(7)
        for (x,y,dx,dy) in [(35,88,1,-1),(93,88,-1,-1),(35,40,1,1),(93,40,-1,1)] {
            ctx.move(to: CGPoint(x:x+dx*14, y:y)); ctx.addLine(to: CGPoint(x:x,y:y)); ctx.addLine(to: CGPoint(x:x,y:y+dy*12)); ctx.strokePath()
        }
        ctx.setFillColor(CGColor(srgbRed: 0.76, green: 1, blue: 0.70, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 55, y: 55, width: 18, height: 18))
        let suffix = density == 2 ? "@2x" : ""
        let url = directory.appendingPathComponent("icon_\(base)x\(base)\(suffix).png")
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(dest))
    }
}
