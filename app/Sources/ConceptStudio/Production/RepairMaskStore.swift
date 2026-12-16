import ConceptCore
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// The mask is kept beside its take and checked against that take's movie whenever it is read or approved.
extension ProductionProject {
    private func maskFolder(_ take: TakeRecord, sceneID: String) throws -> URL {
        try takeFolder(sceneID: sceneID, shotID: take.shotID, id: take.id).appendingPathComponent("mask")
    }

    func repairMask(for take: TakeRecord, sceneID: String) throws -> RepairMask? {
        let file = try maskFolder(take, sceneID: sceneID).appendingPathComponent("mask.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(RepairMask.self, from: Data(contentsOf: file))
    }

    @MainActor func saveRepairMask(_ mask: RepairMask, for take: TakeRecord, sceneID: String) throws {
        try requireWritableScene(sceneID)
        let folder = try maskFolder(take, sceneID: sceneID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try AtomicFile.write(JSONEncoder().encode(mask), to: folder.appendingPathComponent("mask.json"))
    }

    /// Copy one picture per marked frame, in name order. Nothing is resized, padded or repeated to make them fit.
    @MainActor func importRepairMask(
        _ files: [URL], whiteKeeps: Bool, into mask: RepairMask, for take: TakeRecord, sceneID: String
    ) throws -> RepairMask {
        try requireWritableScene(sceneID)
        let pictures = files.filter { ["png", "tif", "tiff"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard pictures.count == mask.frames.count else {
            throw StudioError.message(
                "The marked range has \(mask.frames.count) frames and this folder has \(pictures.count) PNG or TIFF "
                    + "pictures. Choose one picture for each frame."
            )
        }
        let folder = try maskFolder(take, sceneID: sceneID)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let digests = try pictures.map { url in
            let data = try Data(contentsOf: url)
            _ = try Self.maskPicture(data, name: url.lastPathComponent, width: mask.width, height: mask.height)
            let digest = VisionInspector.contentHash(data)
            try AtomicFile.write(data, to: folder.appendingPathComponent(digest))
            return digest
        }
        var mask = mask
        mask.prepared = .init(firstFrame: mask.frames.lowerBound, digests: digests, whiteKeeps: whiteKeeps)
        return mask
    }

    private static func maskPicture(_ data: Data, name: String, width: Int, height: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw StudioError.message("\(name) is not a readable picture.")
        }
        guard image.width == width, image.height == height else {
            throw StudioError.message(
                "\(name) is \(image.width) × \(image.height). The take is \(width) × \(height)."
            )
        }
        guard [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) else {
            throw StudioError.message("\(name) has transparency. Save the mask as black and white without alpha.")
        }
        return image
    }

    /// The mask at one frame, or nil where a part is lost or not followed yet.
    func repairMaskPixels(_ mask: RepairMask, at frame: Int, for take: TakeRecord, sceneID: String) throws -> Data? {
        guard let prepared = mask.prepared else { return mask.pixels(at: frame) }
        let index = frame - prepared.firstFrame
        guard prepared.digests.indices.contains(index) else { return nil }
        let data = try Data(contentsOf: maskFolder(take, sceneID: sceneID)
            .appendingPathComponent(prepared.digests[index]))
        guard VisionInspector.contentHash(data) == prepared.digests[index] else {
            throw StudioError.message("The prepared picture for frame \(frame) has changed. Choose the folder again.")
        }
        let name = "The picture for frame \(frame)"
        return try mask.pixels(
            at: frame, prepared: Self.maskPicture(data, name: name, width: mask.width, height: mask.height)
        )
    }

    /// Read every mask pixel in the range against the unchanged source movie.
    func approval(
        of mask: RepairMask, frames: Range<Int>, for take: TakeRecord, sceneID: String,
        consume: (Data) throws -> Void = { _ in }
    ) async throws -> RepairMask.Approval {
        if let problem = mask.problem(in: frames) { throw StudioError.message(problem) }
        guard let output = take.completedMovie, let media = output.media, output.digest == mask.sourceDigest,
              media.width == mask.width, media.height == mask.height, frames.upperBound <= media.frameCount,
              try await VisionInspector.contentHash(
                  fileURL: reviewMovieURL(output, sceneID: sceneID, shotID: take.shotID, takeID: take.id)
              ) == mask.sourceDigest else {
            throw StudioError.message("The movie is not the one this mask was drawn on. Draw it again on this movie.")
        }
        var hash = SHA256()
        var coverage: [Double] = []
        for frame in frames {
            try Task.checkCancellation()
            guard let pixels = try repairMaskPixels(mask, at: frame, for: take, sceneID: sceneID) else {
                throw StudioError.message("The mask is incomplete at frame \(frame).")
            }
            let covered = pixels.count { $0 > 0 }
            guard covered > 0 else {
                throw StudioError.message("Nothing is left to change at frame \(frame). Redraw it or approve less.")
            }
            guard covered < pixels.count else {
                throw StudioError.message(
                    "The mask covers the whole picture at frame \(frame). Check which colour marks the part to change."
                )
            }
            try consume(pixels)
            hash.update(data: pixels)
            coverage.append(Double(covered) / Double(pixels.count))
        }
        return .init(
            frames: frames, coverage: coverage, digest: hash.finalize().map { String(format: "%02x", $0) }.joined()
        )
    }

    /// Write the approved frames as PNGs, white where the picture may change, after approving them afresh.
    func exportRepairMask(_ mask: RepairMask, for take: TakeRecord, sceneID: String, to folder: URL) async throws {
        guard let approval = mask.approval else { throw StudioError.message("Approve the mask before saving it.") }
        guard try await self.approval(of: mask, frames: approval.frames, for: take, sceneID: sceneID) == approval else {
            throw StudioError.message("The mask changed after it was approved. Review it again.")
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for frame in approval.frames {
            try Task.checkCancellation()
            guard let pixels = try repairMaskPixels(mask, at: frame, for: take, sceneID: sceneID),
                  let image = mask.image(pixels) else { throw StudioError.message("Could not write frame \(frame).") }
            try MediaEditor.png(image).write(to: folder.appendingPathComponent(String(format: "mask-%05d.png", frame)))
        }
    }
}
