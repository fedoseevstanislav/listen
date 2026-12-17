import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func writeIcon(pixels: Int, to url: URL) throws {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let gradient = CGGradient(colorsSpace: colorSpace, colors: [
              CGColor(red: 0.95, green: 0.28, blue: 0.24, alpha: 1),
              CGColor(red: 0.72, green: 0.14, blue: 0.11, alpha: 1),
          ] as CFArray, locations: nil),
          let highlight = CGGradient(colorsSpace: colorSpace, colors: [
              CGColor(red: 1, green: 0.82, blue: 0.69, alpha: 0.16),
              CGColor(red: 1, green: 0.82, blue: 0.69, alpha: 0),
          ] as CFArray, locations: nil) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
    }

    // Draw in 16-point coordinates so the waveform stays legible at the smallest size.
    let scale = CGFloat(pixels) / 16
    context.scaleBy(x: scale, y: scale)
    context.setShouldAntialias(true)

    let tile = CGMutablePath()
    tile.move(to: CGPoint(x: 5, y: 1.5))
    tile.addLine(to: CGPoint(x: 11, y: 1.5))
    tile.addCurve(to: CGPoint(x: 14.5, y: 5), control1: CGPoint(x: 13.8, y: 1.5),
                  control2: CGPoint(x: 14.5, y: 2.2))
    tile.addLine(to: CGPoint(x: 14.5, y: 11))
    tile.addCurve(to: CGPoint(x: 11, y: 14.5), control1: CGPoint(x: 14.5, y: 13.8),
                  control2: CGPoint(x: 13.8, y: 14.5))
    tile.addLine(to: CGPoint(x: 5, y: 14.5))
    tile.addCurve(to: CGPoint(x: 1.5, y: 11), control1: CGPoint(x: 2.2, y: 14.5),
                  control2: CGPoint(x: 1.5, y: 13.8))
    tile.addLine(to: CGPoint(x: 1.5, y: 5))
    tile.addCurve(to: CGPoint(x: 5, y: 1.5), control1: CGPoint(x: 1.5, y: 2.2),
                  control2: CGPoint(x: 2.2, y: 1.5))
    tile.closeSubpath()
    context.addPath(tile)
    context.clip()
    context.drawLinearGradient(gradient, start: CGPoint(x: 2, y: 15), end: CGPoint(x: 14, y: 1),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.drawLinearGradient(highlight, start: CGPoint(x: 8, y: 14.5), end: CGPoint(x: 8, y: 9),
                               options: [.drawsBeforeStartLocation])

    context.setFillColor(CGColor(red: 0.96, green: 0.98, blue: 1, alpha: 1))
    let barHeights: [CGFloat] = [2.4, 4.7, 7.8, 5.3, 2.9]
    let barWidth: CGFloat = 1.25
    for (index, height) in barHeights.enumerated() {
        let centerX = 4 + 2 * CGFloat(index)
        let bar = CGRect(x: centerX - barWidth / 2, y: 8 - height / 2, width: barWidth, height: height)
        context.addPath(CGPath(roundedRect: bar, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2,
                               transform: nil))
        context.fillPath()
    }

    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
    else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
    }
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: swift generate-icon.swift <AppIcon.iconset>\n".utf8))
    exit(64)
}

do {
    let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
    for size in [16, 32, 128, 256, 512] {
        let name = "icon_\(size)x\(size)"
        try writeIcon(pixels: size, to: iconset.appendingPathComponent("\(name).png"))
        try writeIcon(pixels: size * 2, to: iconset.appendingPathComponent("\(name)@2x.png"))
    }
} catch {
    FileHandle.standardError.write(Data("generate-icon.swift: \(error.localizedDescription)\n".utf8))
    exit(1)
}
