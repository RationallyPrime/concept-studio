@testable import ConceptStudio
import Foundation

/// Local media fixtures have an exact 24 fps timebase and never require a hardware encoder.
enum ProductionMovieFixture {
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
        if dialogue {
            try copy("dialogue-\(frames)", ext: "mov", to: url)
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
