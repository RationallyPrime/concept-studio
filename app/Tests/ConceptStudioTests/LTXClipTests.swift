import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
struct LTXClipTests {
    @Test(arguments: [0, 1, 2], [false, true])
    func nativeGraphKeepsOneAVClockAndOnlyTheRequestedInputs(keys: Int, adapter: Bool) throws {
        var inputs: [TakeInput] = []
        if adapter {
            inputs.append(TakeInput(
                role: "adapter", slot: "cube", strength: 1, socket: .init(node: "adapter0", input: "lora_name"),
                digest: "fixture", retainedPath: "weights/cube.safetensors"
            ))
        }
        for index in 0 ..< keys {
            let first = index == 0
            let role = first ? "startFrame" : "endFrame"
            inputs.append(TakeInput(
                role: role, slot: role, socket: .init(node: first ? "88" : "90", input: "image"),
                digest: "fixture", retainedPath: first ? "first_frame.png" : "last_frame.png"
            ))
        }
        let nodes = try LTXClip.graph(
            id: UUID(), prompt: "The blue cube slides and stops with a knock.", seed: 2513, frames: 121,
            canvas: .init(width: 768, height: 512), inputs: inputs
        )
        let graph = H3CockpitGraph.Draft(nodes)
        #expect(graph.input("movie", "fps") == .int(24))
        #expect(graph.input("audio", "frames_number") == .int(121))
        #expect(graph.input("video", "length") == .int(121))
        #expect(graph.input("video", "width") == .int(keys == 2 ? 768 : 384))
        #expect(graph.input("noise", "noise_seed") == .int(2513))
        #expect(nodes["71"]?.objectValue?["class_type"] == .string("SaveVideo"))
        #expect(nodes["model"]?.objectValue?["class_type"] == .string("UNETLoader"))
        #expect(graph.input("model", "unet_name")?.stringValue?.contains("distilled") == true)
        #expect(graph.input("guider", "model") == .array([.string(adapter ? "adapter0" : "model"), .int(0)]))
        #expect((nodes["adapter0"] != nil) == adapter)
        if adapter {
            #expect(graph.input("adapter0", "lora_name") == .string("cube.safetensors"))
            #expect(graph.input("adapter0", "strength_model") == .double(1))
        }
        #expect((nodes["88"] != nil) == (keys >= 1))
        #expect((nodes["90"] != nil) == (keys == 2))
        #expect((nodes["upscale"] == nil) == (keys == 2))
        #expect((nodes["firstInPlace"] != nil) == (keys == 1))
        #expect((nodes["refineInPlace"] != nil) == (keys == 1))
        if keys == 2 {
            #expect(graph.input("firstGuide", "frame_idx") == .int(0))
            #expect(graph.input("lastGuide", "frame_idx") == .int(-1))
            #expect(graph.input("decodeVideo", "samples") == .array([.string("crop"), .int(2)]))
            #expect(graph.input("decodeAudio", "samples") == .array([.string("split"), .int(1)]))
        }
    }

    @Test func productionDefaultLeavesExistingShotsAloneAndFreezesPlainTextAndSound() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        _ = try project.createScene(named: "Before")
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "After")
        var asset = ProductionAsset(assetID: UUID(), slug: "cube", name: "Cube", role: .item)
        asset.description = "A matte blue cube."
        try project.saveAssets([asset])
        let opened = try ProductionProject.open(at: root)
        #expect(opened.defaultRenderModel == .ltx25)
        #expect(opened.scenes.first { $0.name == "Before" }?.shots.first?.model == .h3)
        let shot = try #require(opened.scenes.first { $0.id == scene.id }?.shots.first)
        #expect(shot.model == .ltx25 && shot.frameCount == 121)
        var plan = ShotPlan(writtenShot: "The cube slides across the table.")
        plan.controls["35.soundscape"] = .string("A single knock.")
        plan.controls["35.music"] = .string("A piano plays.")
        plan.routes = [opened.defaultRoute(for: asset.slug, model: shot.model)]
        let take = try await opened.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(take.request.renderModel == .ltx25)
        #expect(throws: StudioError.self) { try take.serverlessVariant }
        #expect(take.request.recipeID == .clip)
        #expect(take.request.reviewedPrompt.contains("A matte blue cube. A single knock. A piano plays."))
        #expect(take.request.controls["prompt.text"] == .string(take.request.reviewedPrompt))
        #expect(take.execution.modelRevisions?["Lightricks/LTX-2.5"]?.count == 40)
        #expect(take.inputs.isEmpty)
        let copy = try project.replay(take)
        #expect(copy.execution.modelRevisions == take.execution.modelRevisions)
        #expect(copy.request.controls["71.filename_prefix"] != take.request.controls["71.filename_prefix"])
        let canvas = try #require(ShotFrame.resolution(for: take.request))
        #expect(try canvas == ShotFrame(shot: shot, plan: plan).resolution())
        func media(_ sound: Int) -> TakeMedia {
            TakeMedia(
                startSeconds: 0, frameCount: 121, frameRateNumerator: 24, frameRateDenominator: 1,
                durationSeconds: 121.0 / 24, presentationTimes: (0 ..< 121).map { Double($0) / 24 },
                width: canvas.width, height: canvas.height, audioTracks: sound
            )
        }
        #expect(take.accepts(media(1)))
        #expect(!take.accepts(media(0)))
    }

    @Test func lastOnlyRefPacksImportedAdaptersAndLongShotsFailBeforeDispatch() throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        var project = f.project
        let scene = try #require(project.scenes.first)
        var shot = try #require(scene.shots.first)
        shot.setRenderModel(.ltx25)
        let asset = ProductionAsset(assetID: UUID(), slug: "cube", name: "Cube", role: .item)
        try project.saveAssets([asset])
        var plan = ShotPlan(writtenShot: "A cube moves.")
        func issues() -> [String] {
            project.routeIssues(scene: scene, shot: shot, plan: plan) { _ in throw CancellationError() }
        }
        plan.setSource(.blockout, for: .last)
        #expect(issues() == [LTXClip.lastNeedsFirst])
        plan.setSource(.none, for: .last)
        plan.routes = [.init(slug: asset.slug, method: .refpack)]
        #expect(issues().first?.contains("RefPacks require H3") == true)
        plan.routes = [.init(slug: asset.slug, method: .adapter, importedAdapterID: UUID())]
        #expect(issues().first?.contains("Text only") == true)
        plan.routes = [.init(slug: asset.slug, method: .textOnly)]
        #expect(issues().isEmpty)
        shot.resize(frames: 481)
        #expect(!plan.hasValidDuration(for: shot))
        shot.setRenderModel(.h3)
        #expect(plan.hasValidDuration(for: shot))
        #expect(!issues().isEmpty)
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func ltxClipPostsItsFrozenAVGraphByteForByteAfterCheckingTheInstalledNodes() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        var scene = try #require(f.project.scenes.first)
        scene.shots[0].setRenderModel(.ltx25)
        let take = try await f.project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: ShotPlan(writtenShot: "A cube falls with a thud."),
            catalog: .bundled()
        ) { _ in throw CancellationError() }
        var info: JSONObject = [:]
        for (_, entry) in take.request.graph.pairs {
            let node = try #require(entry.objectValue)
            let kind = try #require(node["class_type"]?.stringValue)
            let input = try #require(node["inputs"]?.objectValue)
            var fields: JSONObject = [:]
            for name in input.keys where !name.contains(".") {
                fields[name] = .array([.string("STRING")])
            }
            if kind == "SaveVideo" {
                fields["format"] = try JSONValue(parsing: """
                ["COMFY_DYNAMICCOMBO_V3",{"options":[{"key":"mp4","inputs":{"required":{"codec":[["auto"]]}}}]}]
                """)
            }
            info[kind] = .object(["input": .object(["required": .object(fields)])])
        }
        var missing = info
        missing["LTXVAudioVAEDecode"] = nil
        #expect(throws: StudioError.self) { try ProductionGraphCapabilities.validate(take, info: missing) }
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(JSONValue.object(info).pythonDumps()),
            .init(#"{"error":{"message":"synthetic rejection"}}"#, status: 400),
        ])
        defer { wire.invalidateAndCancel() }
        await #expect(throws: (any Error).self) { try await f.renderer(wire).submit(take, rental: nil, approve: {}) }
        let captured = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(captured.map { $0.url?.lastPathComponent } == ["object_info", "prompt"])
        let post = try #require(captured.last?.httpBody)
        let saved = try f.read(take)
        let path = try #require(saved.request.submittedPath)
        #expect(try post == Data(contentsOf: f.folder.appending(path: path)))
        #expect(try JSONValue(parsing: post).objectValue?["prompt"] == .object(saved.request.graph))
    }
}

extension LTXClipTests {
    @Test func mixedSceneChoosesAndExportsTwoDifferentFrameGrids() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Two clocks")
        let h3 = scene.shots[0]
        var ltx = Shot.make(id: "ltx", name: "Sound", takeID: h3.blockingTakeID, cameraMarkID: "ltx-camera")
        ltx.setRenderModel(.ltx25)
        ltx.resize(frames: 9)
        ltx.canvas = h3.canvas
        scene.shots.append(ltx)
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let first = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: h3.id, frames: h3.frameCount
        )
        var second = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: ltx.id, frames: ltx.frameCount, dialogue: true
        )
        second.request.renderModel = .ltx25
        try project.saveTake(second, sceneID: scene.id)
        for take in [first, second] {
            let choice = try await project.prepareChoice(sceneID: scene.id, shotID: take.shotID, takeID: take.id)
            try project.commitChoice(choice)
            try project.addToScene(shotID: take.shotID, sceneID: scene.id)
        }
        let reopened = try ProductionProject.open(at: root)
        let cut = try await reopened.resolveCut(scene: scene, edit: reopened.edit(for: scene.id))
        #expect(cut.placements.map(\.frameCount) == [124, 9])
        #expect(cut.duration == TakeReviewTiming.shotTime(133))
        #expect(cut.placements.last?.source?.hasAudio == true)
        let list = try await SceneExport.write(
            cut, mode: .fcpxml, codec: .proRes, gainDB: 0, allowGaps: false, to: root
        )
        #expect(try XMLDocument(contentsOf: list).nodes(forXPath: "//spine/asset-clip").count == 2)
        await #expect(throws: StudioError.self) {
            try await reopened.freezeRepair(
                parentID: second.id, sceneID: scene.id, shotID: ltx.id,
                operation: .span, frames: 0 ..< 8, change: "Hold still."
            )
        }
    }
}
