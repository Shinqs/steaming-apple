import AppKit

func appleSilhouette() -> CGPath {
    let apple = CGMutablePath()
    apple.move(to: CGPoint(x: 512, y: 720))
    apple.addCurve(to: CGPoint(x: 695, y: 783),
                   control1: CGPoint(x: 563, y: 720), control2: CGPoint(x: 618, y: 792))
    apple.addCurve(to: CGPoint(x: 862, y: 604),
                   control1: CGPoint(x: 782, y: 774), control2: CGPoint(x: 850, y: 705))
    apple.addCurve(to: CGPoint(x: 743, y: 258),
                   control1: CGPoint(x: 878, y: 475), control2: CGPoint(x: 810, y: 350))
    apple.addCurve(to: CGPoint(x: 607, y: 151),
                   control1: CGPoint(x: 700, y: 200), control2: CGPoint(x: 653, y: 148))
    apple.addCurve(to: CGPoint(x: 513, y: 178),
                   control1: CGPoint(x: 570, y: 151), control2: CGPoint(x: 548, y: 178))
    apple.addCurve(to: CGPoint(x: 410, y: 151),
                   control1: CGPoint(x: 477, y: 178), control2: CGPoint(x: 448, y: 151))
    apple.addCurve(to: CGPoint(x: 274, y: 251),
                   control1: CGPoint(x: 362, y: 149), control2: CGPoint(x: 312, y: 196))
    apple.addCurve(to: CGPoint(x: 161, y: 612),
                   control1: CGPoint(x: 206, y: 348), control2: CGPoint(x: 142, y: 487))
    apple.addCurve(to: CGPoint(x: 333, y: 784),
                   control1: CGPoint(x: 174, y: 711), control2: CGPoint(x: 250, y: 780))
    apple.addCurve(to: CGPoint(x: 512, y: 720),
                   control1: CGPoint(x: 412, y: 788), control2: CGPoint(x: 461, y: 720))
    apple.closeSubpath()

    apple.move(to: CGPoint(x: 522, y: 777))
    apple.addCurve(to: CGPoint(x: 661, y: 919),
                   control1: CGPoint(x: 517, y: 845), control2: CGPoint(x: 584, y: 908))
    apple.addCurve(to: CGPoint(x: 522, y: 777),
                   control1: CGPoint(x: 656, y: 842), control2: CGPoint(x: 595, y: 779))
    apple.closeSubpath()
    return apple
}

func draw(_ size: Int) -> Data {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let surface = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: size * 4, space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    surface.clear(CGRect(x: 0, y: 0, width: size, height: size))
    let scale = CGFloat(size) / 1024
    surface.scaleBy(x: scale, y: scale)

    let apple = appleSilhouette()
    surface.saveGState()
    if size >= 128 {
        surface.setShadow(offset: CGSize(width: 0, height: -14 * scale), blur: 21 * scale,
                          color: CGColor(red: 0.02, green: 0.10, blue: 0.19, alpha: 0.25))
    }
    surface.addPath(apple)
    surface.setFillColor(CGColor(red: 0.04, green: 0.18, blue: 0.35, alpha: 1))
    surface.fillPath()
    surface.restoreGState()

    surface.saveGState()
    surface.addPath(apple)
    surface.clip()
    let blues = [
        CGColor(red: 0.12, green: 0.28, blue: 0.53, alpha: 1),
        CGColor(red: 0.06, green: 0.28, blue: 0.51, alpha: 1),
        CGColor(red: 0.07, green: 0.55, blue: 0.73, alpha: 1)
    ]
    let gradient = CGGradient(colorsSpace: colorSpace, colors: blues as CFArray, locations: [0, 0.40, 1])!
    surface.drawLinearGradient(gradient, start: CGPoint(x: 335, y: 919),
                               end: CGPoint(x: 654, y: 133),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    surface.restoreGState()

    surface.addPath(apple)
    surface.setStrokeColor(CGColor(red: 0.68, green: 0.87, blue: 1, alpha: 0.28))
    surface.setLineWidth(4)
    surface.strokePath()

    let small = CGPoint(x: 405, y: 368)
    let large = CGPoint(x: 592, y: 543)
    let smallRadius: CGFloat = 59
    let largeRadius: CGFloat = 99
    let distance = hypot(large.x - small.x, large.y - small.y)
    let dx = (large.x - small.x) / distance
    let dy = (large.y - small.y) / distance
    let ringWidth = max(32, 0.72 / scale)

    surface.setStrokeColor(CGColor(red: 0.97, green: 0.99, blue: 1, alpha: 1))
    surface.setLineCap(.round)
    surface.setLineWidth(max(43, ringWidth))
    surface.move(to: CGPoint(x: small.x + dx * (smallRadius + 9),
                             y: small.y + dy * (smallRadius + 9)))
    surface.addLine(to: CGPoint(x: large.x - dx * (largeRadius + 9),
                               y: large.y - dy * (largeRadius + 9)))
    surface.strokePath()

    surface.setLineWidth(ringWidth)
    for (center, radius) in [(small, smallRadius), (large, largeRadius)] {
        surface.strokeEllipse(in: CGRect(x: center.x - radius, y: center.y - radius,
                                         width: radius * 2, height: radius * 2))
    }

    return NSBitmapImageRep(cgImage: surface.makeImage()!).representation(using: .png, properties: [:])!
}

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let iconset = destination.deletingLastPathComponent().appending(path: ".\(UUID()).iconset")
let files = FileManager.default
try files.createDirectory(at: iconset, withIntermediateDirectories: false)
defer { try? files.removeItem(at: iconset) }

var images: [Int: Data] = [:]
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = points * scale
        let image = images[size] ?? draw(size)
        images[size] = image
        let suffix = scale == 2 ? "@2x" : ""
        let name = "icon_\(points)x\(points)\(suffix).png"
        try image.write(to: iconset.appending(path: name))
    }
}

let compiler = Process()
compiler.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
compiler.arguments = ["-c", "icns", iconset.path, "-o", destination.path]
try compiler.run()
compiler.waitUntilExit()
guard compiler.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
