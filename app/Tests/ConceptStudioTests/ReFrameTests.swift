import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ReFrameTests {
    @Test func earlierSolarQueuesStillCollect() throws {
        let prefs = IsolatedDefaults()
        let gpu = GPUWorkspace(demoMode: false, preferences: prefs.defaults, secrets: MemorySecretStore())
        for mode in SolarMode.allCases {
            let old = RunPodServerless.Endpoint(
                endpointID: "previous-" + mode.rawValue,
                templateID: "fixture",
                image: "old"
            )
            let route = ServerlessRenderRoute.solar(mode)
            let key = gpu.renderEndpointKey(
                route,
                name: "solar-" + mode.rawValue + "-v1",
                revision: "6f7b3a178cfd1d45e64401ea6fbda2e44af88335"
            )
            try prefs.defaults.set(JSONEncoder().encode(old), forKey: key)
            #expect(gpu.renderEndpoint(route) == nil)
            #expect(gpu.receiptEndpoint(old.queueURL, route: route) == old)
            #expect(gpu.receiptEndpoint(old.queueURL, route: .reframe) == nil)
        }
    }

    @Test func rejectChangedPerformanceAndRetryOriginal() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Actor")
        let shot = scene.shots[0].id
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 48)
        let media = try #require(parent.completedMovie?.media)
        let box = RepairRegion(sourceWidth: media.width, sourceHeight: media.height, x: 0, y: 32, width: 32, height: 32)
        let wav = root.appendingPathComponent("line.wav")
        try TakeSound.cup(at: wav)
        func make(_ digest: String) async throws -> TakeRecord {
            try await project.freezeRepair(
                parentID: parent.id,
                sceneID: scene.id,
                shotID: shot,
                operation: .performance,
                frames: 1 ..< 26,
                change: "Hello",
                region: box,
                recording: wav,
                approvedVoiceDigest: digest
            )
        }
        await #expect(throws: StudioError.self) { try await make("changed") }
        var child = try await make(RunArtifacts.sha256(of: wav))
        child.execution.state = .failed
        try project.saveTake(child, sceneID: scene.id)
        try FileManager.default.removeItem(at: wav)
        let replay = try await project.retryRepair(child, sceneID: scene.id)
        #expect(replay.repair?.recordingDuration == 0.5)
        #expect(replay.repair?.region == box)
        #expect(replay.inputs.map(\.digest) == child.inputs.map(\.digest))
        #expect(try replay.serverlessVariant == .performance)
    }

    @Test func localSoundAfterRepairCanPrecedeAnotherLine() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Sound")
        let shot = scene.shots[0].id
        var parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 48)
        let output = try #require(parent.completedMovie)
        let media = try #require(output.media)
        // An ordinary render, before it becomes a repair below.
        #expect(parent.canMixSound)
        let box = RepairRegion(sourceWidth: media.width, sourceHeight: media.height, x: 0, y: 32, width: 32, height: 32)
        parent.repair = try TakeRepair(
            operation: .reframe,
            frames: 0 ..< 20,
            output: output,
            change: "Cup",
            region: box
        )
        parent.origin = "repair"
        try project.saveTake(parent, sceneID: scene.id)
        #expect(parent.canMixSound)
        let url = root.appendingPathComponent("cup.wav")
        try TakeSound.cup(at: url)
        let mix = try await project.addSound(
            to: parent,
            sceneID: scene.id,
            sounds: [TakeSound(label: "Impact", source: url, frame: 0)]
        )
        let line = try await project.freezeRepair(
            parentID: mix.id,
            sceneID: scene.id,
            shotID: shot,
            operation: .performance,
            frames: 18 ..< 42,
            change: "Hello",
            region: box,
            recording: url
        )
        #expect(line.repair?.recordingDuration == 0.5)
        let layered = try await project.addSound(
            to: mix,
            sceneID: scene.id,
            sounds: [TakeSound(label: "Second", source: url, frame: 24)]
        )
        #expect(layered.completedMovie?.media?.audioTracks == 1)
        #expect(layered.completedMovie?.media?.frameCount == 48)
    }

    /// Supply a private recorded ticket directory to compare the Swift request and collection with a live run.
    @Test func recordedTake() async throws {
        guard let path = ProcessInfo.processInfo.environment["REFRAME_RECORDED_TICKET"] else { return }
        let ticket = URL(fileURLWithPath: path)
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Test")
        let shot = scene.shots[0].id
        let data = try Data(contentsOf: ticket.appendingPathComponent("request.json"))
        let body = try #require(try JSONValue(parsing: data).objectValue?["input"]?.objectValue)
        let fields = try #require(body["graph"]?.objectValue?["10"]?.objectValue?["inputs"]?.objectValue)
        func file(_ key: String) throws -> URL {
            let name = try #require(fields[key]?.stringValue)
            let encoded = try #require(body["assets"]?.objectValue?[name]?.objectValue?["data"]?.stringValue)
            let url = root.appendingPathComponent(URL(fileURLWithPath: name).lastPathComponent)
            try #require(Data(base64Encoded: encoded)).write(to: url)
            return url
        }
        let id = UUID()
        let folder = try project.takeFolder(sceneID: scene.id, shotID: shot, id: id).appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("source.mp4")
        try FileManager.default.copyItem(at: file("source"), to: movie)
        let media = try await TakeMedia.measure(movie)
        let request = try TakeRequest(
            recipeID: .clip,
            seed: #require(fields["seed"]?.intValue),
            expectedFrameCount: media.frameCount,
            graph: [:]
        )
        var parent = TakeRecord(takeID: id, shotID: shot, sceneRevision: 1, request: request, inputs: [])
        parent.outputs = try [TakeOutput(
            server: .init(filename: "source.mp4", subfolder: "", type: "output"),
            role: .playable,
            relativePath: ComputeJobRequest.relative(movie, within: project.directory),
            format: "mp4",
            byteCount: Data(contentsOf: movie).count,
            digest: RunArtifacts.sha256(of: movie),
            downloadedAt: Date(),
            media: media
        )]
        parent.execution.state = .done
        try project.saveTake(parent, sceneID: scene.id)
        let b = try #require(fields["box"]?.arrayValue).compactMap(\.intValue)
        try #require(b.count == 4)
        let region = RepairRegion(
            sourceWidth: media.width,
            sourceHeight: media.height,
            x: b[0],
            y: b[1],
            width: b[2],
            height: b[3],
            featherPixels: fields["feather"]?.intValue
        )
        let audio = try fields["audio"].map { _ in try file("audio") }
        let start = try #require(fields["first_frame"]?.intValue)
        let end = try #require(fields["end_frame"]?.intValue)
        var take = try await project.freezeRepair(
            parentID: id,
            sceneID: scene.id,
            shotID: shot,
            operation: audio == nil ? .reframe : .performance,
            frames: start ..< end,
            change: #require(fields["change"]?.stringValue),
            region: region,
            recording: audio
        )
        let approval = try await ServerlessPost(take: take, project: project) { nil }
        let payload = try take.prepareHubPost(approval, pins: [:])
        #expect(payload["graph"] == body["graph"])
        let sameFiles = payload["assets"] == body["assets"]
        #expect(sameFiles)
        try await checkDelivery(ticket: ticket, root: root, take: take)
    }

    private func checkDelivery(ticket: URL, root: URL, take: TakeRecord) async throws {
        var output = try ServerlessMovie(output: root)
        for name in try FileManager.default.contentsOfDirectory(atPath: ticket.path).sorted()
            where name.hasPrefix("page-") && name.hasSuffix(".json") {
            let page = try JSONValue(parsing: Data(contentsOf: ticket.appendingPathComponent(name))).objectValue
            try output.save(page?["stream"]?.arrayValue?.compactMap { $0.objectValue?["output"] } ?? [])
        }
        try output.finish()
        let url = root.appendingPathComponent("result.mov")
        let received = try output.assemble(to: url)
        #expect(try Data(contentsOf: url) == Data(contentsOf: ticket.appendingPathComponent(received.path)))
        #expect(try await take.accepts(TakeMedia.measure(url)))
    }
}
