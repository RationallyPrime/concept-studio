import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
struct SolarBlockingTests {
    @Test(.enabled(if: ShotFrameRenderer.isAvailable
            && ProcessInfo.processInfo.environment["SHOTS_SKIP_RENDER"] == nil))
    func freezeCleanBlockingAndReopen() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Blocking")
        scene.shots[0].resize(frames: 22)
        scene.shots[0].canvas = ShotCanvas(width: 896, height: 512)
        let shot = scene.shots[0]
        scene.entities = [PrevisEntity(
            id: "actor", assetID: "person.woman", name: "Anna",
            placement: Placement(position: .zero, heading: 0, scale: 1)
        )]
        var plan = ShotPlan(writtenShot: "An actor waits in a courtyard.", fixedSeed: 73)
        plan.branches.insert(.controlVideo)
        plan.fullScene = true
        plan.setSource(.blockout, for: .first)
        let take = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(take.controlInput?.sourceID?.hasSuffix("/reference/clean.mp4") == true)
        try project.saveTake(take, sceneID: scene.id)
        let saved = try project.take(sceneID: scene.id, shotID: shot.id, id: take.id)
        var replay = try project.replay(saved)
        #expect(try replay.serverlessVariant == .solar(.economy))
        let body = try replay.solarPayload(directory: root, transfers: [:])
        let assets = try #require(body["assets"]?.objectValue)
        #expect(assets["first.png"] != nil && assets["structure.mp4"] != nil)
        let movie = try #require(take.controlInput)
        let media = try await TakeMedia.measure(root.appendingPathComponent(movie.retainedPath))
        #expect(media.covers(request: replay.request))
        #expect(media.audioTracks == 0)
        if let out = ProcessInfo.processInfo.environment["SOLAR_TEST_OUT"] {
            try JSONValue.object(body).pythonDumpsData().write(to: URL(fileURLWithPath: out))
        }
        if let path = ProcessInfo.processInfo.environment["SOLAR_RECORDED_TICKET"] {
            let ticket = URL(fileURLWithPath: path)
            let files = try FileManager.default.contentsOfDirectory(atPath: path).sorted()
            var pages = try ServerlessMovie(output: root)
            for name in files where name.hasPrefix("page-") && name.hasSuffix(".json") {
                let data = try Data(contentsOf: ticket.appendingPathComponent(name))
                let page = try JSONValue(parsing: data).objectValue
                try pages.save(page?["stream"]?.arrayValue?.compactMap { $0.objectValue?["output"] } ?? [])
            }
            try pages.finish()
            let url = root.appendingPathComponent("collected.mp4")
            let result = try pages.assemble(to: url)
            #expect(result.path == "shot_0001.mp4")
            #expect(try Data(contentsOf: url) == Data(contentsOf: ticket.appendingPathComponent(result.path)))
            #expect(try await replay.accepts(TakeMedia.measure(url)))
        }
    }
}
