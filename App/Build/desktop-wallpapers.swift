import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct Palette {
    let id: String
    let name: String
    let germanName: String
    let sky: (UInt32, UInt32)
    let light: (UInt32, Double, Double)
    let distant: (UInt32, UInt32)
    let near: (UInt32, UInt32)
    let foreground: (UInt32, UInt32)
    let contours: [Double]
}

let palettes = [
    Palette(id: "steaming-blue-hour", name: "Blue Hour", germanName: "Blaue Stunde",
            sky: (0x091320, 0x3e657f), light: (0x95c6d9, 0.72, 0.67),
            distant: (0x345268, 0x182b3d), near: (0x203b52, 0x0f2235),
            foreground: (0x14293d, 0x0a1422), contours: [0.15, 0.54, 0.33, 0.48]),
    Palette(id: "steaming-pine-mist", name: "Pine Mist", germanName: "Waldnebel",
            sky: (0x0d1d1b, 0x56736b), light: (0xa5bc95, 0.30, 0.66),
            distant: (0x3d5d54, 0x1c342f), near: (0x27483d, 0x132d25),
            foreground: (0x183a2e, 0x0b201a), contours: [0.37, 0.21, 0.54, 0.29]),
    Palette(id: "steaming-ember-coast", name: "Ember Coast", germanName: "Glutküste",
            sky: (0x191521, 0x80584f), light: (0xeeb687, 0.68, 0.64),
            distant: (0x62494b, 0x382a37), near: (0x47343e, 0x2b2230),
            foreground: (0x342530, 0x1b1823), contours: [0.26, 0.50, 0.27, 0.39]),
]

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let width = 3840
let height = 2160

func shade(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
    let components = [16, 8, 0].map { CGFloat((rgb >> $0) & 255) / 255 } + [alpha]
    return CGColor(colorSpace: space, components: components)!
}

func point(_ x: Double, _ y: Double) -> CGPoint {
    CGPoint(x: x, y: y)
}

func gradient(_ context: CGContext, _ top: UInt32, _ bottom: UInt32, _ from: Double, _ to: Double) {
    let colors = [shade(top), shade(bottom)] as CFArray
    let fill = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!
    context.drawLinearGradient(fill, start: point(0, from), end: point(0, to),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func ridge(_ context: CGContext, heights: [Double], top: UInt32, bottom: UInt32) {
    let path = CGMutablePath()
    let positions = [-0.06, 0.18, 0.40, 0.63, 0.83, 1.06]
    let y = [heights[0] * 0.72] + heights + [heights[3] * 0.69]
    path.move(to: point(positions[0], y[0]))
    for next in 1..<positions.count {
        let left = positions[next - 1]
        let right = positions[next]
        let span = right - left
        path.addCurve(to: point(right, y[next]), control1: point(left + span * 0.40, y[next - 1]),
                      control2: point(right - span * 0.38, y[next]))
    }
    path.addLine(to: point(1.06, 0))
    path.addLine(to: point(-0.06, 0))
    path.closeSubpath()
    context.saveGState()
    context.addPath(path)
    context.clip()
    gradient(context, top, bottom, (heights.max() ?? 0.5) + 0.04, 0)
    context.restoreGState()
}

func render(_ palette: Palette, to output: URL) throws {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: width * 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.scaleBy(x: CGFloat(width), y: CGFloat(height))
    gradient(context, palette.sky.0, palette.sky.1, 1, 0.36)

    let (light, x, y) = palette.light
    let glowColors = [shade(light, alpha: 0.42), shade(light, alpha: 0)] as CFArray
    let glow = CGGradient(colorsSpace: space, colors: glowColors, locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: point(x, y), startRadius: 0,
                               endCenter: point(x, y), endRadius: 0.39, options: [])
    ridge(context, heights: palette.contours.map { $0 * 0.52 + 0.28 },
          top: palette.distant.0, bottom: palette.distant.1)
    ridge(context, heights: palette.contours.reversed().map { $0 * 0.65 + 0.07 },
          top: palette.near.0, bottom: palette.near.1)
    ridge(context, heights: palette.contours.map { $0 * 0.32 + 0.12 },
          top: palette.foreground.0, bottom: palette.foreground.1)

    let package = output.appendingPathComponent(palette.id, isDirectory: true)
    let images = package.appendingPathComponent("contents/images", isDirectory: true)
    try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
    let file = images.appendingPathComponent("\(width)x\(height).jpg")
    let writer = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(writer, context.makeImage()!, [
        kCGImageDestinationLossyCompressionQuality: 0.88,
    ] as CFDictionary)
    guard CGImageDestinationFinalize(writer) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: file])
    }
    let metadata: [String: Any] = [
        "KPlugin": ["Id": palette.id, "Name": palette.name, "Name[de]": palette.germanName],
    ]
    let json = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
    try (json + Data([10])).write(to: package.appendingPathComponent("metadata.json"), options: .atomic)
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift desktop-wallpapers.swift OUTPUT_DIRECTORY\n", stderr)
    exit(64)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for palette in palettes { try render(palette, to: output) }
