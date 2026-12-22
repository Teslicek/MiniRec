import CoreGraphics
import Foundation
import ImageIO

let sizes = [16, 32, 64, 128, 256, 512, 1024]

guard let file = CGImageDestinationCreateWithURL(URL(filePath: CommandLine.arguments[1]) as CFURL, "com.apple.icns" as CFString, sizes.count, nil) else { exit(1) }

for size in sizes {
    let inset = CGFloat(size) * 0.08
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

    context.interpolationQuality = .high
    context.draw(appIcon(size)!, in: CGRect(x: 0, y: 0, width: size, height: size).insetBy(dx: inset, dy: inset))
    CGImageDestinationAddImage(file, context.makeImage()!, nil)
}

exit(CGImageDestinationFinalize(file) ? 0 : 1)
