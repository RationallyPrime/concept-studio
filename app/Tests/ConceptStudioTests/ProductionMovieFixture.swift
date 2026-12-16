import AppKit
import AVFoundation
@testable import ConceptStudio
import Foundation

/// Local media fixtures have an exact 24 fps timebase and never require a hardware encoder.
enum ProductionMovieFixture {
    /// The sandbox may read movie timing but be denied hardware decoding. The optional PNG supplied with
    /// the fixture movie is its first decoded frame (ffmpeg -i clip.mp4 -frames:v 1 clip.frame-0.png).
    @MainActor static func prewarmPoster(for movie: URL, from name: String, media: TakeMedia) async {
        guard let clips = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_PREVIEW_MOVIES"] else { return }
        let poster = URL(fileURLWithPath: clips).appendingPathComponent(name + ".frame-0.png")
        guard FileManager.default.fileExists(atPath: poster.path) else { return }
        for pixels in PhotoThumbnails.buckets {
            guard let frame = PhotoThumbnails.decode(poster, maxPixels: pixels) else { continue }
            let image = NSImage(cgImage: frame, size: CGSize(width: frame.width, height: frame.height))
            PhotoThumbnails.store(image, for: .init(url: movie, pixels: pixels), cost: frame.bytesPerRow * frame.height)
        }
        // Optional contact frames decoded from this same clip, numbered from zero in presentation order.
        let directory = URL(fileURLWithPath: clips).appendingPathComponent(name + ".frames")
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let timing = TakeReviewTiming(media: media) else { return }
        let pixels = PhotoThumbnails.bucket(for: 60)
        for file in files {
            guard let index = Int(file.deletingPathExtension().lastPathComponent),
                  timing.timeline.times.indices.contains(index),
                  let frame = PhotoThumbnails.decode(file, maxPixels: pixels) else { continue }
            let key = PhotoThumbnails.Key(url: movie, pixels: pixels, time: timing.timeline.times[index])
            let image = NSImage(cgImage: frame, size: CGSize(width: frame.width, height: frame.height))
            PhotoThumbnails.store(image, for: key, cost: frame.bytesPerRow * frame.height)
        }
    }

    static func copy(frames: Int, to destination: URL) throws {
        try copy("clip-\(frames)", ext: "mp4", to: destination)
    }

    /// Four black/white RGB bands represent the frame's binary ID, least significant digit on the left.
    static func copyNumbered(first: Int, frames: Int, to destination: URL) throws {
        try copy("numbered-\(first)-\(frames)", ext: "mov", to: destination)
    }

    private static func copy(_ name: String, ext: String, to destination: URL) throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/\(name).\(ext)")
        try FileManager.default.copyItem(at: source, to: destination)
    }

    @MainActor static func deliver(
        in project: ProductionProject,
        sceneID: String,
        shotID: String,
        frames: Int,
        dialogue: Bool = false
    ) async throws -> TakeRecord {
        let id = UUID()
        let folder = try project.takeFolder(sceneID: sceneID, shotID: shotID, id: id).appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("movie.mov")
        if frames == 124, !dialogue {
            try copy(frames: frames, to: url)
        } else if dialogue {
            try copy("dialogue-\(frames)", ext: "mov", to: url)
        } else if frames == 48 {
            // A red garment moves right by 2 px a frame. A hand rests on it, and a blue figure crosses in front.
            try copy("crossing-48", ext: "mp4", to: url)
        } else {
            try copyNumbered(first: frames == 9 ? 0 : 8, frames: frames, to: url)
        }
        let request = TakeRequest(recipeID: .clip, seed: 4211, expectedFrameCount: frames, graph: [:])
        var take = TakeRecord(takeID: id, shotID: shotID, sceneRevision: 1, request: request, inputs: [])
        take.outputs = try await [TakeOutput(
            server: .init(filename: "movie.mov", subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(url, within: project.directory),
            format: "mov", byteCount: Data(contentsOf: url).count, digest: RunArtifacts.sha256(of: url),
            downloadedAt: Date(), media: TakeMedia.measure(url)
        )]
        take.execution.state = .done
        try project.saveTake(take, sceneID: sceneID)
        return take
    }
}
