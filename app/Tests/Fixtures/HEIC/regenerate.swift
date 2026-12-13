// Regenerate on a Mac with `swift app/Tests/Fixtures/HEIC/regenerate.swift` from the repo root.
// This file lives outside the test targets. The CI runners can hang in the HEIC encoder.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func writeHEIC(_ name: String, width: Int, height: Int, properties: [CFString: Any]) {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(name)
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { fatalError("Cannot create the fixture canvas.") }

    // Use the import tests' blue swatch and the phone test's gradient, without its large noise texture.
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    if properties[kCGImagePropertyOrientation] != nil {
        let gradient = CGGradient(
            colorsSpace: space, colors: [
                CGColor(colorSpace: space, components: [0.22, 0.35, 0.85, 1])!,
                CGColor(colorSpace: space, components: [0.88, 0.52, 0.28, 1])!,
            ] as CFArray, locations: [0, 1]
        )!
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: width, y: height), options: [])
    }

    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)
    else { fatalError("Cannot write \(name).") }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { fatalError("Cannot encode \(name).") }
}

writeHEIC("dated.heic", width: 80, height: 60, properties: [
    kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:07:15 14:30:22"],
])
writeHEIC("rotated.heic", width: 1800, height: 1350, properties: [kCGImagePropertyOrientation: 6])
