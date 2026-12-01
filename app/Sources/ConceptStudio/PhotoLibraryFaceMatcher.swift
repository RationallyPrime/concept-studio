import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct PhotoLibraryFaceScanClient: Sendable {
    let prepare: @Sendable ([String: URL]) async throws -> PreparedFaceReferences
    let recognizeChunk: @Sendable ([URL], PreparedFaceReferences) async throws -> FaceRecognitionBatch

    static func live(_ recognizer: SFaceRecognizer) -> Self {
        Self(
            prepare: { references in try await recognizer.prepareReferences(references) },
            recognizeChunk: { urls, prepared in try await recognizer.recognize(images: urls, prepared: prepared) }
        )
    }
}

struct PhotoLibraryFaceMatchResult: Equatable, Sendable {
    let trigger: String
    var matchedScores: [String: Float] = [:]
    var scoredCount = 0
    var unavailableCount = 0

    var message: String {
        if scoredCount == 0, unavailableCount > 0 {
            let noun = unavailableCount == 1 ? "item" : "items"
            return "Could not load thumbnails for \(unavailableCount) \(noun). "
                + "Check your iCloud connection and try again."
        }
        let scoredNoun = scoredCount == 1 ? "item" : "items"
        let unavailableNote = unavailableCount > 0 ? " (\(unavailableCount) unavailable)" : ""
        let matched = matchedScores.count
        if matched == 0 {
            return "No clear matches for \(trigger) among \(scoredCount) scored \(scoredNoun)"
                + "\(unavailableNote)."
        }
        return "\(matched) of \(scoredCount) scored \(scoredNoun) matched \(trigger)"
            + "\(unavailableNote)."
    }
}

enum PhotoLibraryFaceMatcher {
    static func match(
        assets: [PhotoLibraryAsset],
        trigger: String,
        referenceURL: URL,
        client: any PhotoLibraryClient,
        scanClient: PhotoLibraryFaceScanClient,
        chunkSize: Int,
        onProgress: @MainActor @Sendable (Int) -> Void
    ) async throws -> PhotoLibraryFaceMatchResult {
        var result = PhotoLibraryFaceMatchResult(trigger: trigger)
        let prepared = try await scanClient.prepare([trigger: referenceURL])
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConceptStudio-Photos-Faces-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let size = max(1, chunkSize)

        for start in stride(from: 0, to: assets.count, by: size) {
            try Task.checkCancellation()
            let end = min(start + size, assets.count)
            var thumbnails: [(file: URL, assetID: String)] = []
            for index in start ..< end {
                let asset = assets[index]
                try Task.checkCancellation()
                let thumbnail = await client.thumbnail(for: asset.id, maxPixels: 512)
                try Task.checkCancellation()
                guard let thumbnail, let jpeg = encodeJPEG(thumbnail) else {
                    result.unavailableCount += 1
                    continue
                }
                let file = tempDirectory.appendingPathComponent("thumb-\(index).jpg")
                try jpeg.write(to: file)
                thumbnails.append((file, asset.id))
            }
            defer {
                for thumbnail in thumbnails {
                    try? FileManager.default.removeItem(at: thumbnail.file)
                }
            }
            if !thumbnails.isEmpty {
                let batch = try await scanClient.recognizeChunk(thumbnails.map(\.file), prepared)
                result.scoredCount += thumbnails.count
                for (file, assetID) in thumbnails {
                    let best = batch.samples[file.lastPathComponent]?.faces
                        .compactMap(\.match)
                        .filter { $0.trigger == trigger }
                        .map(\.similarity)
                        .max()
                    if let best { result.matchedScores[assetID] = best }
                }
            }
            await onProgress(end)
        }
        return result
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
