import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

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
            in: project, sceneID: scene.id, shotID: shot, frames: 9, dialogue: operation == .dialogue
        )
        let media = try #require(parent.completedMovie?.media)
        let mask = RepairRegion(sourceWidth: media.width, sourceHeight: media.height, x: 1, y: 0, width: 8, height: 9)
        let line = root.appendingPathComponent("replacement.wav")
        if operation == .dialogue {
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3000))
            buffer.frameLength = 3000
            try AVAudioFile(forWriting: line, settings: format.settings).write(from: buffer)
        }
        var child = try await project.freezeRepair(
            parentID: parent.id, sceneID: scene.id, shotID: shot,
            operation: operation, frames: 2 ..< 5, change: "Raise her hand.",
            region: operation == .region ? mask : nil, recording: operation == .dialogue ? line : nil
        )
        let plan = try ServerlessPost(take: child, project: project, owner: nil)
        #expect(plan.destination == nil)
        #expect(child.parentTakeID == parent.id)
        #expect(try child.serverlessVariant == .fl2va)
        #expect(child.serverlessFileExtension == "mov")
        let payload = try child.prepareHubPost(plan, pins: [:])
        try assertSmallPayload(payload, expected: operation == .span ? 1 : 2)
        let controls = child.request.controls
        if operation == .dialogue {
            #expect(controls["71.first_frame"] == .int(2) && controls["71.end_frame"] == .int(5))
            #expect(controls["71.audio"]?.stringValue?.hasSuffix(".wav") == true)
        } else {
            #expect(controls["20.frame_start"] == .int(2) && controls["20.frame_end"] == .int(4))
            #expect((controls["11.image"]?.stringValue?.hasSuffix(".png") == true) == (operation == .region))
        }
        #expect(try project.takes(sceneID: scene.id, shotID: shot).map(\.id) == [parent.id])
    }

    private func assertSmallPayload(_ payload: JSONObject, expected: Int) throws {
        let assets = try #require(payload["assets"]?.objectValue)
        #expect(assets.pairs.count == expected)
        for (key, value) in assets.pairs {
            let item = try #require(value.objectValue)
            #expect(try key.hasPrefix(#require(item["sha256"]?.stringValue)))
            #expect(item["data"]?.stringValue?.isEmpty == false && item["url"] == nil)
        }
        let runner = RunPodServerless(key: "", transport: RefPackTestHub(), render: .fl2va)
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
        #expect(throws: StudioError.self) { try ServerlessPost(take: child, project: project, owner: nil) }
        let plan = try ServerlessPost(take: child, project: project, owner: "artist")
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
        let plan = try ServerlessPost(take: child, project: project, owner: nil)
        let price = ServerlessPost.Price(hourlyRate: 2, seconds: H3VideoVariant.timeout, account: "account")
        let approval = ServerlessPost.Approval(plan: plan, price: price)
        #expect(price.budget == 0.5)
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
}
