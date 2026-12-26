import AppKit
import AVFoundation
@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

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

    static func copy(_ name: String, ext: String, to destination: URL) throws {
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

    /// One shot placed twice on its chosen nine-frame take (numbered 0–8), with a delivered four-frame take
    /// (numbered 8–11) left unused. The first placement plays source frames 2–5 and the second plays 1–2.
    struct RepeatedTake {
        let project: ProductionProject
        let sceneID: String
        let shotID: String
        let chosen: UUID
        let unused: UUID
        let first: UUID
        let second: UUID
    }

    @MainActor static func repeatedTake(at folder: URL) async throws -> RepeatedTake {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var project = try ProductionProject.create(at: folder)
        let scene = try project.createScene(named: "Repeated take")
        let shot = try #require(scene.shots.first)
        let chosen = try await deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 9)
        let unused = try await deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: chosen.id))
        let placements = [
            SceneEdit.Placement(placementID: UUID(), shotID: shot.id, inFrame: 2, outFrameExclusive: 6),
            SceneEdit.Placement(placementID: UUID(), shotID: shot.id, inFrame: 1, outFrameExclusive: 3),
        ]
        try project.updatePlacements(for: scene.id, edit: project.edit(for: scene.id), placements: placements)
        return RepeatedTake(
            project: project, sceneID: scene.id, shotID: shot.id, chosen: chosen.id, unused: unused.id,
            first: placements[0].placementID, second: placements[1].placementID
        )
    }

    /// The number each frame of a numbered movie carries in its four bands, in playback order.
    static func frameNumbers(_ movie: URL) async throws -> [Int] {
        // Three of these at once held every shared thread on the CI runner, and none of them returned.
        try await withTaskExecutorPreference(SceneReadExecutor.shared) { try await readFrameNumbers(movie) }
    }

    private static func readFrameNumbers(_ movie: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: movie)
        let reader = try AVAssetReader(asset: asset)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 32,
        ])
        reader.add(output)
        #expect(reader.startReading())
        var numbers: [Int] = []
        while let buffer = output.copyNextSampleBuffer()?.imageBuffer {
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(buffer) * 16
            let bits = [8, 24, 40, 56].map { base[row + $0 * 4 + 1] > 127 }
            numbers.append(bits.enumerated().reduce(0) { $0 + ($1.element ? 1 << $1.offset : 0) })
        }
        return numbers
    }
}
