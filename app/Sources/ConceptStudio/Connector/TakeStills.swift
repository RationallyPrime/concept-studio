import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Still frames from a delivered take, small enough to send in one reply.
struct TakeStills {
    struct Still {
        let frame: Int
        let jpeg: Data
    }

    /// AI apps cap the size of a reply. Eight frames at this size stay well under a megabyte.
    static let limit = 8
    private static let pixels = 640

    let frameCount: Int
    let stills: [Still]

    @MainActor static func read(
        _ project: ProductionProject, sceneID: String, shotID: String, takeID: UUID, frames: [Int]?
    ) async throws -> Self {
        guard let scene = project.scenes.first(where: { $0.id == sceneID }),
              scene.shots.contains(where: { $0.id == shotID }) else {
            throw StudioError.message("Use a scene ID and a shot ID from read.")
        }
        let take = try project.take(sceneID: sceneID, shotID: shotID, id: takeID)
        guard let output = take.playableOutput, let media = output.media,
              let times = TakeReviewTiming(media: media)?.timeline.times, !times.isEmpty else {
            throw StudioError.message("This take has no delivered movie to look at.")
        }
        let url = try project.reviewMovieURL(output, sceneID: sceneID, shotID: shotID, takeID: takeID)
        return try await read(url, times: times, frames)
    }

    static func read(_ url: URL, times: [CMTime], _ frames: [Int]?) async throws -> Self {
        let wanted = try choose(frames, of: times.count)
        var stills: [Still] = []
        for frame in wanted {
            let image = try await MediaEditor.frame(url: url, at: times[frame], pixels: pixels).image
            try stills.append(Still(frame: frame, jpeg: jpeg(image)))
        }
        return Self(frameCount: times.count, stills: stills)
    }

    static func jpeg(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        let type = UTType.jpeg.identifier as CFString
        guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else {
            throw StudioError.message("This picture could not be prepared.")
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw StudioError.message("This picture could not be prepared.")
        }
        return output as Data
    }

    static func choose(_ frames: [Int]?, of count: Int) throws -> [Int] {
        guard let frames, !frames.isEmpty else {
            let shown = min(6, count)
            return (0 ..< shown).map { shown == 1 ? 0 : $0 * (count - 1) / (shown - 1) }
        }
        guard frames.count <= limit else { throw StudioError.message("Ask for at most \(limit) frames at a time.") }
        guard frames.allSatisfy({ (0 ..< count).contains($0) }) else {
            throw StudioError.message("There are frames 0 to \(count - 1).")
        }
        return frames
    }
}
