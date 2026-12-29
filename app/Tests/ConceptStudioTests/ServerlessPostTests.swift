import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

@MainActor private final class ServerlessPostCatalogTransport: HTTPTransport {
    let gate: AsyncGate?
    var reply: ((URLRequest) throws -> HTTPResponse)?
    private(set) var requests: [String] = []
    private(set) var returnedCancelled: Bool?

    init(gate: AsyncGate? = nil) {
        self.gate = gate
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append((request.httpMethod ?? "GET") + " " + (request.url?.path ?? ""))
        await gate?.wait()
        returnedCancelled = Task.isCancelled
        if let reply { return try reply(request) }
        guard request.url?.path == "/v2/catalog/gpus" else { throw URLError(.badURL) }
        return HTTPResponse(
            status: 200,
            body: Data(#"{"gpus":[{"pool":"BLACKWELL_96","price":{"serverless":2.25}}]}"#.utf8)
        )
    }
}

@MainActor @Suite("Serverless post-production")
struct ServerlessPostTests {
    @Test(arguments: TakeRepair.Operation.allCases)
    func repairUsesTheOriginalMovieAndExactMarks(_ operation: TakeRepair.Operation) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Room")
        let shot = scene.shots[0].id
        let parent = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot, frames: operation == .performance ? 48 : 9,
            dialogue: operation == .dialogue
        )
        let media = try #require(parent.completedMovie?.media)
        let mask = RepairRegion(
            sourceWidth: media.width,
            sourceHeight: media.height,
            x: 0,
            y: operation == .performance ? 32 : 0,
            width: 32,
            height: 32
        )
        let line = root.appendingPathComponent("replacement.wav")
        if operation.needsRecording {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3000))
            buffer.frameLength = 3000
            try AVAudioFile(forWriting: line, settings: format.settings).write(from: buffer)
        }
        var child = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot,
            operation: operation, frames: 2 ..< 5, change: "Raise her hand.",
            region: operation.needsBox ? mask : nil, recording: operation.needsRecording ? line : nil
        )
        let plan = try await ServerlessPost(take: child, project: project) {
            Issue.record("An inline repair should not look up a publishing account.")
            return nil
        }
        #expect(plan.destination == nil)
        #expect(child.parentTakeID == parent.id)
        let route = try child.serverlessVariant
        #expect(route == (operation == .performance ? .performance : operation == .reframe ? .reframe : .fl2va))
        #expect(child.serverlessFileExtension == "mov")
        let payload = try child.prepareHubPost(plan, pins: [:])
        try assertSmallPayload(payload, expected: child.inputs.count, route: route)
        let controls = child.request.controls
        if operation.requiresFixedBox {
            #expect(controls["10.first_frame"] == .int(2) && controls["10.end_frame"] == .int(5))
            #expect(controls["10.source"]?.stringValue?.hasPrefix(child.inputs[0].digest) == true)
            #expect(child.inputs.count == (operation == .performance ? 2 : 1))
            #expect((controls["10.audio"]?.stringValue?.hasSuffix(".wav") == true) == operation.needsRecording)
            if operation == .performance {
                #expect(route.repo == "TMElyralab/MuseTalk" && route.pool == "ADA_32_PRO")
                #expect(try route.image().contains("studio-speech-"))
            } else {
                #expect(route.repo == "RationallyPrime/h3-reframe-int8" && route.pool == "BLACKWELL_96")
                #expect(try route.image().contains("studio-reframe-"))
            }
            #expect(child.accepts(media) == (operation == .reframe))
        } else if operation == .dialogue {
            #expect(controls["71.first_frame"] == .int(2) && controls["71.end_frame"] == .int(5))
            #expect(controls["71.audio"]?.stringValue?.hasSuffix(".wav") == true)
        } else {
            #expect(controls["20.frame_start"] == .int(2) && controls["20.frame_end"] == .int(4))
            #expect((controls["11.image"]?.stringValue?.hasSuffix(".png") == true) == (operation == .region))
        }
        #expect(try project.takes(sceneID: scene.id, shotID: shot).map(\.id) == [parent.id])
    }

    private func assertSmallPayload(
        _ payload: JSONObject,
        expected: Int,
        route: ServerlessRenderRoute = .fl2va
    ) throws {
        let assets = try #require(payload["assets"]?.objectValue)
        #expect(assets.pairs.count == expected)
        for (key, value) in assets.pairs {
            let item = try #require(value.objectValue)
            #expect(try key.hasPrefix(#require(item["sha256"]?.stringValue)))
            #expect(item["data"]?.stringValue?.isEmpty == false && item["url"] == nil)
        }
        let runner = RunPodServerless(key: "", transport: RefPackTestHub(), render: route)
        _ = try runner.submission(payload)
    }

    @Test func largeMediaStaysPrivateAndIsPinnedOnlyOnce() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Large")
        let shot = scene.shots[0].id
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        var child = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot,
            operation: .span, frames: 2 ..< 5, change: "Lift the cup."
        )
        let movie = root.appendingPathComponent("large.mov")
        try Data(repeating: 71, count: 10 * 1024 * 1024).write(to: movie)
        child.inputs[0] = try project.retainTakeInput(
            movie, role: "source", slot: "Parent movie", sourceID: parent.id.uuidString,
            socket: .init(node: "10", input: "source")
        )
        await #expect(throws: StudioError.self) {
            try await ServerlessPost(take: child, project: project) { nil }
        }
        let fixture = HuggingFaceAuthFixture()
        let connection = huggingFaceTestConnection(HuggingFaceTestSecrets(["huggingface": "saved"]), fixture)
        let restored = try await ServerlessPost(take: child, project: project) {
            try await connection.loadPublishingProfile()
        }
        #expect(restored.destination?.id == "manual-user/conceptstudio-takes")
        #expect(await fixture.requests.count == 1)
        let plan = try await ServerlessPost(take: child, project: project) { "artist" }
        #expect(plan.destination?.id == "artist/conceptstudio-takes")
        let blocked = RefPackTestHub()
        blocked.makePublic()
        await #expect(throws: StudioError.self) {
            try await plan.pin(hub: RenderHub(token: "read", transport: blocked)) {
                HubClient(token: "write", transport: blocked)
            }
        }
        #expect(blocked.uploads == 0)
        let hub = RefPackTestHub()
        let reader = RenderHub(token: "read", transport: hub)
        let client = HubClient(token: "write", transport: hub)
        let pins = try await plan.pin(hub: reader) { client }
        _ = try await plan.pin(hub: reader) { client }
        #expect(hub.uploads == 1 && hub.commitCount == 1)
        #expect(throws: StudioError.self) { try child.prepareHubPost(plan, pins: [:]) }
        let payload = try child.prepareHubPost(plan, pins: pins)
        let name = try #require(child.inputs.first?.stagedName)
        let entry = try #require(payload["assets"]?.objectValue?[name]?.objectValue)
        #expect(entry["url"]?.stringValue?.contains("artist/conceptstudio-takes/resolve/\(hub.head)/") == true)
        #expect(entry["data"] == nil && entry["bytes"]?.intValue == 10 * 1024 * 1024)
        #expect(JSONValue.object(payload).pythonDumpsData().count < 65536)
        hub.revokeRead()
        await #expect(throws: StudioError.self) { try await plan.pin(hub: reader) { client } }
        #expect(hub.uploads == 1)
    }

    @Test(arguments: SceneFinish.Settings.allCases)
    func finishPreservesChoiceAndRejectsChangedPrice(_ setting: SceneFinish.Settings) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Cut")
        let shot = scene.shots[0].id
        let parent = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 9)
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot, takeID: parent.id))
        let before = try project.edit(for: scene.id)
        let passes = try await project.freezeTakeFinishes(
            sceneID: scene.id, shotID: shot, takeID: parent.id, upscale: setting == .upscale,
            interpolate: setting == .interpolate
        )
        var child = try #require(passes.first)
        let plan = try await ServerlessPost(take: child, project: project) {
            Issue.record("An inline finish should not look up a publishing account.")
            return nil
        }
        let price = ServerlessPost.Price(hourlyRate: 2, seconds: H3VideoVariant.timeout, account: "account")
        let approval = ServerlessPost.Approval(plan: plan, price: price)
        #expect(price.maximumExecutionCost == 0.5)
        try approval.verify(child, owner: nil, account: "account", rate: 2, project: project, sceneID: scene.id)
        #expect(throws: StudioError.self) {
            try approval.verify(child, owner: nil, account: "account", rate: 3, project: project, sceneID: scene.id)
        }
        let payload = try child.prepareHubPost(plan, pins: [:])
        try assertSmallPayload(payload, expected: 1)
        #expect(child.finish?.targetRate == setting.outputRate)
        #expect(child.request.controls["71.source"]?.stringValue == child.inputs.first?.stagedName)
        #expect(try project.edit(for: scene.id) == before)
    }

    @Test func accountReplacementWhilePinningCannotSaveTheFirstAccountsTokenUnderTheSecondKey() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = MemorySecretStore()
        let session = StudioSession(
            preferences: preferences.defaults, secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        let project = try ProductionProject.create(at: root)
        let graph = try H3CockpitGraph.bundled().prompt(
            for: .init(scene: "A train arrives.", seconds: 5, shotCount: 1, seed: 4),
            stage: .generateOnly, branches: [.manualPrompts],
            overrides: [.init(node: "35", input: "shots_json"): .string(#"[{"text":"A train arrives.","seconds":5}]"#)]
        )
        let digest = String(repeating: "1", count: 64)
        let take = TakeRecord(
            takeID: UUID(), shotID: "train", sceneRevision: 1,
            request: .init(recipeID: .clip, seed: 4, expectedFrameCount: 124, graph: graph),
            inputs: [.init(
                role: "adapter",
                slot: "actor",
                socket: CockpitLoRAValues.rows,
                digest: digest,
                retainedPath: "unused"
            )]
        )
        session.compute.rental.spendingLimit = 0
        let runpod = ServerlessPostCatalogTransport()
        session.gpu.provider = RunPodProvider(key: "first", transport: runpod)
        let first = session.gpu.renderTokenKey
        let hub = ServerlessPostCatalogTransport()
        hub.reply = { request in
            if request.httpMethod == "HEAD" {
                session.gpu.provider = RunPodProvider(key: "second", transport: runpod)
                return HTTPResponse(status: 200)
            }
            let revision = String(repeating: "2", count: 40)
            return HTTPResponse(status: 200, body: Data("""
            {"sha":"\(revision)","siblings":[{"rfilename":"a.safetensors","size":7,"lfs":{"sha256":"\(digest)"}}]}
            """.utf8))
        }
        await #expect(throws: StudioError.self) {
            try await session.submitHubRender(
                take, project: project, sceneID: "scene", repositories: "user/adapter",
                token: "first-token", hubTransport: hub,
                verifiedAccess: .init(account: session.gpu.runpodKeyFingerprint, route: .fl2va, publication: nil)
            )
        }
        #expect(first != session.gpu.renderTokenKey)
        #expect(try secrets.read(first) == nil)
        #expect(try secrets.read(session.gpu.renderTokenKey) == nil)
        #expect(runpod.requests == ["GET /v2/catalog/gpus"])
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func serverlessPostSheetShowsRunPodSignUpWhenUnconfiguredAndModelLinksWhenReady() async throws {
        let root = temporaryTestDirectory("c1-serverless-post-sheet")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Hallway")
        let shot = scene.shots[0].id
        let parent = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot, frames: 9
        )

        // Freeze the two distinct receipts before opening the sheet, so only the quote is delayed.
        func repair(_ line: String) async throws -> TakeRecord {
            try await project.freezeRepair(
                parentID: parent.id, sceneID: scene.id, shotID: shot,
                operation: .span, frames: 2 ..< 5, change: line
            )
        }
        let first = try await repair("Old account.")
        let replacement = try await repair("Steady camera.")
        let secrets = MemorySecretStore()
        let session = StudioSession(
            preferences: preferences.defaults, secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        session.compute.rental.spendingLimit = 0
        let release = AsyncGate()
        let old = ServerlessPostCatalogTransport(gate: release)
        let current = ServerlessPostCatalogTransport()
        var freezeCalls = 0
        let sheet = ShotControls(
            content: ServerlessPostSheet(
                session: session, project: project, sceneID: scene.id,
                freeze: {
                    freezeCalls += 1
                    return freezeCalls == 1 ? first : replacement
                },
                collected: { _ in Issue.record("Review must never submit a job.") }
            ),
            size: CGSize(width: 560, height: 760)
        )
        defer {
            sheet.close()
            Task { await release.open() }
        }
        try await sheet.requireText("Sign up for RunPod")
        try await sheet.requireText("Open Settings")
        #expect(sheet.find("Send and run", control: true) == nil)
        #expect(freezeCalls == 0)

        // Leave this quote suspended. The same sheet must observe a direct key replacement.
        session.gpu.provider = RunPodProvider(key: "first", transport: old)
        try #require(await eventually { old.requests.count == 1 })
        #expect(freezeCalls == 1)
        session.gpu.provider = RunPodProvider(key: "second", transport: current)
        try secrets.save("hf_saved_post_read", account: session.gpu.renderTokenKey)
        try #require(await eventually { current.returnedCancelled == false })
        try await sheet.requireText("Send and run")
        await release.open()
        try #require(await eventually { old.returnedCancelled == true })
        try await sheet.requireText("Frames 2–4 · Steady camera.")
        try await sheet.requireText("Render model access")
        try await sheet.requireText("Hugging Face tokens")
        let submit = try #require(sheet.find("Send and run", control: true))
        #expect(submit.isAccessibilityEnabled?() == true)
        #expect(sheet.find("Frames 2–4 · Old account.") == nil)
        #expect(freezeCalls == 2)
        #expect(old.requests == ["GET /v2/catalog/gpus"])
        #expect(current.requests == ["GET /v2/catalog/gpus"])
        #expect(session.compute.jobs.records.isEmpty)

        session.gpu.provider = nil
        try await sheet.requireText("Sign up for RunPod")
        #expect(sheet.find("Send and run", control: true) == nil)
    }
}
