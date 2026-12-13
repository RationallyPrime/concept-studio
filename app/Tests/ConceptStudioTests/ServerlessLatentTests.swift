import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ServerlessLatentTests {
    private let movie = "original.mp4"
    private let latent = "source.h3latent"

    private func part(_ path: String, _ bytes: Data, index: Int = 0, total: Int = 1) -> JSONValue {
        .object([
            "path": .string(path), "chunk": .int(index), "chunks": .int(total),
            "data": .string(bytes.base64EncodedString()),
        ])
    }

    private func file(_ path: String, _ bytes: Data) -> JSONValue {
        .object(["path": .string(path), "size": .int(bytes.count), "sha256": .string(sha256(bytes))])
    }

    private func manifest(_ files: JSONValue...) -> JSONValue {
        .object(["files": .array(files)])
    }

    private func submittedTake(in project: inout ProductionProject) throws -> (String, TakeRecord) {
        let scene = try project.createScene(named: "Station")
        let graph = try H3CockpitGraph.bundled()
        let nodes = try graph.prompt(for: graph.defaults, stage: .generateOnly)
        var take = TakeRecord(
            takeID: UUID(), shotID: scene.shots[0].id, sceneRevision: scene.revision,
            request: TakeRequest(recipeID: .clip, seed: 42, expectedFrameCount: 124, graph: nodes), inputs: []
        )
        take.execution.retainLatent = true
        take.execution.renderEndpoint = .init(endpointID: "fixture", templateID: "worker", image: "test")
        take.execution.server = take.execution.renderEndpoint?.queueURL
        take.execution.promptID = "original-job"
        take.execution.state = .submitted
        take.execution.submittedAt = Date()
        _ = try project.publishNewTake(take, sceneID: scene.id)
        return (scene.id, take)
    }

    @Test(arguments: [false, true])
    func offlineRecoveryDeliversBothOutputsOnTheOriginalJob(didDrain: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let (scene, take) = try submittedTake(in: &project)
        let fixture = root.appendingPathComponent("fixture.mp4")
        try ProductionMovieFixture.copy(frames: 124, to: fixture)
        let video = try Data(contentsOf: fixture)
        let head = Data(repeating: 31, count: 512 * 1024)
        let tail = Data("last part".utf8)
        let output = try project.attemptFolder(take, sceneID: scene).appendingPathComponent("outputs")
        var first = try ServerlessMovie(output: output)
        try first.save([part(latent, tail, index: 1, total: 2), part(movie, video)])
        try await first.recoverManifest(for: "mp4", retainLatent: true)
        #expect(!first.drained)
        var next = try ServerlessMovie(output: output)
        try next.save([
            part(latent, head, total: 2),
            manifest(file(latent, head + tail), file(movie, video)),
            .object(["stats": .object([:])]),
        ])
        if didDrain {
            try next.finish()
            // A previous delivery moved the sidecar just before the app closed.
            try (head + tail).write(to: output.appendingPathComponent(latent))
        }
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let session = makeTestSession(preferences: prefs.defaults)
        session.gpu.provider = nil
        var job = ComputeJob(id: take.id, kind: .render, origin: root, state: .unknown)
        job.bookmark = Data()
        job.request = .productionTake(sceneID: scene, shotID: take.shotID)
        job.externalEndpoint = take.execution.server
        session.compute.jobs.restore([job])
        session.compute.jobs.resolveBookmark = { _ in root }
        session.checkComputeJob(job)
        await session.task?.value
        #expect(session.errorMessage == nil)
        let saved = try project.take(sceneID: scene, shotID: take.shotID, id: take.id)
        #expect(session.compute.jobs.records.map(\.remoteID) == ["original-job"])
        #expect(session.compute.jobs.records.first?.state == .done)
        #expect(saved.execution.retainLatent == true)
        #expect(saved.outputs.map(\.role) == [.playable, .latent])
        #expect(saved.completedMovie?.media?.frameCount == 124)
        #expect(try Data(contentsOf: output.appendingPathComponent("take.mp4")) == video)
        let sidecar = try #require(saved.outputs.last)
        #expect(sidecar.server.filename == latent && sidecar.format == "h3latent" && sidecar.media == nil)
        #expect(sidecar.relativePath.hasSuffix("/outputs/" + latent))
        #expect(sidecar.digest == sha256(head + tail) && sidecar.byteCount == head.count + tail.count)
        #expect(try Data(contentsOf: root.appendingPathComponent(sidecar.relativePath)) == head + tail)
        #expect(!FileManager.default.fileExists(atPath: next.folder.path))
    }

    @Test func partialCrossedExtraOrTamperedStreamsPublishNeitherFile() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let (_, take) = try submittedTake(in: &project)
        let fixture = root.appendingPathComponent("fixture.mp4")
        try ProductionMovieFixture.copy(frames: 124, to: fixture)
        let video = try Data(contentsOf: fixture)
        let bytes = Data("latent".utf8)
        let clip = part(movie, video)
        let saved = part(latent, bytes)
        let list = manifest(file(movie, video), file(latent, bytes))
        let cases = [
            [clip, manifest(file(movie, video))],
            [clip, saved, manifest(file(movie, video), file(movie, video))],
            [clip, saved, saved, list],
            [clip, saved, list, list],
            [clip, list, saved],
            [clip, part(latent, bytes, total: 2), list],
            [clip, saved, part("other.mp4", video), list],
            [clip, saved, manifest(file(movie, video), file(latent, bytes), file("other.mp4", video))],
            [clip, part("../" + latent, bytes), list],
            [clip, part(latent, Data("broken".utf8)), list],
            [part(movie, bytes), part(latent, video), list],
        ]
        for items in cases {
            let output = root.appendingPathComponent(UUID().uuidString)
            var pages = try ServerlessMovie(output: output)
            try pages.save(items)
            try pages.finish()
            await #expect(throws: StudioError.self) { try await pages.collect(take, in: project, output: output) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == [".stream"])
        }
        let output = root.appendingPathComponent("unsolicited")
        var pages = try ServerlessMovie(output: output)
        try pages.save([clip, saved, list])
        var ordinary = take
        ordinary.execution.retainLatent = nil
        await #expect(throws: StudioError.self) { try await pages.collect(ordinary, in: project, output: output) }
        let conflict = output.appendingPathComponent(latent)
        try video.write(to: conflict)
        await #expect(throws: StudioError.self) { try await pages.collect(take, in: project, output: output) }
        #expect(try Data(contentsOf: conflict) == video)
        #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent("take.mp4").path))
    }
}
