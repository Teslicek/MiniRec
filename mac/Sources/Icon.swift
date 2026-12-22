import CoreGraphics
import Foundation

private let tileTop: [Float] = [74, 124, 246]
private let tileBottom: [Float] = [38, 80, 214]
private let recordingBadge: (tint: [Float], top: Float) = ([236, 60, 64], 0.75)
private let replayBadge: (tint: [Float], top: Float) = ([46, 196, 98], 0.25)
private let badgeRadius: Float = 0.22
private let badgeGap: Float = 0.07

func appIcon(_ size: Int, recording: Bool = false, replay: Bool = false) -> CGImage? {
    let full = Float(size)
    let center = full / 2
    let badges = [(recording, recordingBadge), (replay, replayBadge)].filter(\.0).map(\.1)
    var pixels: [UInt8] = []

    pixels.reserveCapacity(size * size * 4)

    for y in 0..<size {
        for x in 0..<size {
            let (px, py) = (Float(x) + 0.5, Float(y) + 0.5)
            let (dx, dy) = (px - center, py - center)
            let distance = hypot(dx, dy)
            let dots = badges.map { (tint: $0.tint, distance: hypot(px - full * 0.75, py - full * $0.top)) }
            let cut = dots.reduce(1) { $0 * coverage($1.distance - full * (badgeRadius + badgeGap)) }
            let tile = coverage(-roundedBox(dx, dy, center - full * 0.03, full * 0.24)) * cut
            let glyph = max(coverage(full * 0.045 - abs(distance - full * 0.25)), coverage(full * 0.12 - distance)) * tile
            var color = (0..<3).map { (tileTop[$0] + (tileBottom[$0] - tileTop[$0]) * py / full) * tile }
            var alpha = tile

            for (tint, cover) in [([255, 255, 255], glyph)] + dots.map({ ($0.tint, coverage(full * badgeRadius - $0.distance)) }) {
                color = (0..<3).map { color[$0] * (1 - cover) + tint[$0] * cover }
                alpha = alpha * (1 - cover) + cover
            }

            pixels += color.map { UInt8($0.rounded()) } + [UInt8((alpha * 255).rounded())]
        }
    }

    return CGDataProvider(data: Data(pixels) as CFData).flatMap {
        CGImage(width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

private func coverage(_ inside: Float) -> Float {
    min(max(inside + 0.5, 0), 1)
}

private func roundedBox(_ x: Float, _ y: Float, _ half: Float, _ radius: Float) -> Float {
    let (qx, qy) = (abs(x) - half + radius, abs(y) - half + radius)

    return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius
}
