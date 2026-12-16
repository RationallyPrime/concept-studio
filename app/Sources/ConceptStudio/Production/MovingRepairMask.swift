import Accelerate
import ConceptCore
import Foundation
import ImageIO
import PrevisCore
import UniformTypeIdentifiers

extension ProductionProject {
    /// Comfy reads red from an animated PNG. Its grayscale video conversion changes the edge weights.
    func retainMovingMask(
        _ approval: RepairMask.Approval, for parent: TakeRecord, sceneID: String
    ) async throws -> TakeInput {
        guard let mask = try repairMask(for: parent, sceneID: sceneID), mask.approval == approval else {
            throw StudioError.message("The mask changed. Reopen the repair and select the approved mask again.")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("moving-mask.png")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard let destination = CGImageDestinationCreateWithURL(
            file as CFURL, UTType.png.identifier as CFString, approval.frames.count, nil
        ) else { throw StudioError.message("Could not start the moving mask.") }
        let checked = try await self
            .approval(of: mask, frames: approval.frames, for: parent, sceneID: sceneID) { bytes in
                let image = try mask.rgbImage(bytes)
                let timing =
                    [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 1.0 / Double(FrameGrid.fps)]]
                CGImageDestinationAddImage(destination, image, timing as CFDictionary)
            }
        guard checked == approval, CGImageDestinationFinalize(destination),
              let animation = CGImageSourceCreateWithURL(file as CFURL, nil),
              CGImageSourceGetCount(animation) == approval.frames.count else {
            throw StudioError.message("Could not preserve every approved mask frame. Check the mask again.")
        }
        return try retainTakeInput(
            file, role: "mask", slot: "Approved moving mask", sourceID: approval.digest,
            socket: .init(node: "11", input: "image")
        )
    }
}

private extension RepairMask {
    func rgbImage(_ bytes: Data) throws -> CGImage {
        var rgb = Data(count: bytes.count * 3)
        let status = bytes.withUnsafeBytes { source in
            rgb.withUnsafeMutableBytes { target in
                let plane = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: source.baseAddress),
                    height: UInt(height), width: UInt(width), rowBytes: width
                )
                let result = vImage_Buffer(
                    data: target.baseAddress,
                    height: UInt(height),
                    width: UInt(width),
                    rowBytes: 3 * width
                )
                return withUnsafePointer(to: plane) { channel in
                    withUnsafePointer(to: result) { vImageConvert_Planar8toRGB888(channel, channel, channel, $0, 0) }
                }
            }
        }
        guard status == kvImageNoError,
              let provider = CGDataProvider(data: rgb as CFData),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: [], provider: provider,
                  decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw StudioError.message("Could not encode the moving mask.") }
        return image
    }
}
