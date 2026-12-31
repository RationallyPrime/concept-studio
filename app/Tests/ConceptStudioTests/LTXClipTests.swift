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
        try project.storeAsset(asset)
        let opened = try ProductionProject.open(at: root)
        #expect(opened.defaultRenderModel == .ltx25)
        #expect(opened.scenes.first { $0.name == "Before" }?.shots.first?.model == .h3)
        let shot = try #require(opened.scenes.first { $0.id == scene.id }?.shots.first)
        #expect(shot.model == .ltx25 && shot.frameCount == 121)
        let manual = "A matte blue cube slides across the pale tabletop and stops with a single knock "
            + "as a quiet piano plays."
        var plan = ShotPlan(writtenShot: manual)
        plan.controls["35.soundscape"] = .string("Ignored H3 node 35 soundscape.")
        plan.controls["35.music"] = .string("Ignored H3 node 35 music.")
        plan.routes = [opened.defaultRoute(for: asset.slug, model: shot.model)]
        let take = try await opened.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(take.request.renderModel == .ltx25)
        #expect(try take.serverlessVariant == .ltx25)
        #expect(try take.ltxPayload(in: root)["graph"] == .object(take.request.graph))
        let route = try take.serverlessVariant
        #expect(try route.image() == ServerlessRenderRoute.ltxImage)
        #expect(try route.image() != H3VideoVariant.renderImage)
        #expect(throws: StudioError.self) { try route.image(ltxImage: nil) }
        var extra = take
        extra.request.branches.insert(.startFrame)
        #expect(throws: StudioError.self) { try extra.ltxPayload(in: root) }
        extra = take
        extra.request.graph["unexpected"] = .object([:])
        #expect(throws: StudioError.self) { try extra.ltxPayload(in: root) }
        extra = take
        extra.execution.modelRevisions = [:]
        #expect(throws: StudioError.self) { try extra.ltxPayload(in: root) }
        #expect(take.request.recipeID == .clip)
        #expect(take.request.reviewedPrompt == manual)
        #expect(take.request.beats.map(\.text) == [manual])
        #expect(take.request.controls["prompt.text"] == .string(manual))
        #expect(!take.request.reviewedPrompt.contains(ShotStyle.photorealistic.tag))
        #expect(!take.request.reviewedPrompt.contains("Ignored H3 node 35"))
        #expect(!take.request.reviewedPrompt.contains("Cube. A matte blue cube."))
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
        try project.storeAsset(asset)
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
        for length in [265, 481, 721, 993] {
            shot.resize(frames: length)
            #expect(plan.hasValidDuration(for: shot))
        }
        shot.resize(frames: 1001)
        #expect(!plan.hasValidDuration(for: shot))
        shot.resize(frames: 481)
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
        #expect(try editListXML(in: list).nodes(forXPath: "//spine/asset-clip").count == 2)
        await #expect(throws: StudioError.self) {
            try await reopened.freezeRepair(
                parentID: second.id, sceneID: scene.id, shotID: ltx.id,
                operation: .span, frames: 0 ..< 8, change: "Hold still."
            )
        }
    }

    private struct PairedKeyTwoPersonFixture {
        let project: ProductionProject
        let scene: PrevisScene
        let shot: Shot
        let womanID: EntityID
        let manID: EntityID
        let spokenLine: String
    }

    private func makePairedKeyTwoPersonFixture(at root: URL) throws -> PairedKeyTwoPersonFixture {
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let elenaImage = root.appendingPathComponent("elena-ref.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: elenaImage)
        var elena = ProductionAsset(assetID: UUID(), slug: "elena", name: "Elena", role: .character)
        elena.description = "Woman in her thirties with dark braided hair."
        elena.pictures = [ProductionPicture(id: UUID(), name: "elena-ref", original: "elena-ref.png")]
        var marcus = ProductionAsset(assetID: UUID(), slug: "marcus", name: "Marcus", role: .character)
        marcus.description = "Tall man with weathered hands and a charcoal linen shirt."
        var coat = ProductionAsset(assetID: UUID(), slug: "red-coat", name: "Red Wool Coat", role: .outfit)
        coat.description = "Knee-length red wool coat with brass buttons."
        for asset in [elena, marcus, coat] {
            try project.storeAsset(asset)
        }

        let created = try project.createScene(named: "Kitchen F06")
        let baseDoc = ShotsSamples.twoPersonWalk(small: true)
        var scene = try #require(baseDoc.scenes.first)
        scene.id = created.id
        scene.name = created.name
        let womanIndex = try #require(scene.entities.firstIndex { $0.assetID == "person.woman" })
        let manIndex = try #require(scene.entities.firstIndex { $0.assetID == "person.man" })
        scene.entities[womanIndex].referenceAssetSlug = "elena"
        scene.entities[manIndex].referenceAssetSlug = "marcus"
        let womanID = scene.entities[womanIndex].id
        let manID = scene.entities[manIndex].id

        var shot = scene.shots[0]
        shot.setRenderModel(.ltx25)
        shot.frameCount = 121
        shot.notes.description = "A quiet stone kitchen at dusk beside an oak table."
        shot.notes.sound = "Soft footsteps on flagstones and a distant wall clock."
        shot.notes.music = "Low solitary cello."
        let spokenLine = "Bíddu aðeins. Ég kem strax."
        shot.dialogue = [DialogueLine(id: "d-elena", speakerID: womanID, startFrame: 24, text: spokenLine)]
        scene.shots = [shot]
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()

        var plan = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
        plan.setSource(.blockout, for: .first)
        plan.setSource(.blockout, for: .last)
        plan.routes = [
            ShotRoute(slug: "elena", method: .textOnly),
            ShotRoute(slug: "marcus", method: .textOnly),
            ShotRoute(slug: "red-coat", method: .textOnly),
        ]
        plan.assignOutfit("red-coat", to: "elena", assets: project.assets)
        plan.controls["35.style"] = .string("Photorealistic live-action, cinematic")
        plan.controls["35.soundscape"] = .string("Distant rain tapping the windowpanes.")
        plan.controls["35.music"] = .string("Faint strings swell at the close.")
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        return PairedKeyTwoPersonFixture(
            project: project, scene: scene, shot: shot, womanID: womanID, manID: manID, spokenLine: spokenLine
        )
    }

    private func decodeCapturedLTXFacts(from requests: [URLRequest], expectedSkill: String) throws -> [PromptFacts] {
        try requests.map { request in
            let bodyData = try #require(request.httpBody)
            let bodyText = try #require(String(data: bodyData, encoding: .utf8))
            #expect(!bodyText.contains("input_image"))
            #expect(!bodyText.contains("image_url"))
            #expect(!bodyText.contains("elena-ref.png"))
            let json = try JSONValue(parsing: bodyData)
            #expect(json.objectValue?["instructions"]?.stringValue == expectedSkill)
            let inputItems = try #require(json.objectValue?["input"]?.arrayValue)
            let userTexts = inputItems.flatMap { item -> [String] in
                (item.objectValue?["content"]?.arrayValue ?? []).compactMap { part in
                    part.objectValue?["text"]?.stringValue
                }
            }
            let combinedUser = userTexts.joined(separator: "\n")
            let start = try #require(combinedUser.range(of: "Its facts:\n\n")?.upperBound)
            return try JSONDecoder().decode(PromptFacts.self, from: Data(combinedUser[start...].utf8))
        }
    }

    @Test func ltxPairedKeyTwoPersonQuotedSpeechSurvivesReviewFreezeReopenAndReplayByteForByte() async throws {
        let root = temporaryTestDirectory("ltx-f06-e2e")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let f = try makePairedKeyTwoPersonFixture(at: root)

        let recordedProse = "In warm interior lighting across a quiet stone kitchen at dusk, Elena, a woman in her "
            + "thirties with dark braided hair wearing a knee-length red wool coat with brass buttons, slows beside an "
            + "oak table across from Marcus, a tall man with weathered hands in a charcoal linen shirt. The camera "
            + "pushes in gently as Elena pauses and says, \"\(f.spokenLine)\" Soft footsteps on flagstones and a "
            + "distant wall clock blend with a low solitary cello as both settle into the closing frame."
        let replyJSON = try String(bytes: JSONEncoder().encode(["prompt": recordedProse]), encoding: .utf8) ?? "{}"
        let transport = LTXRecordingTransport([
            LTXRecordingTransport.openAIReply(replyJSON),
            LTXRecordingTransport.openAIReply(replyJSON),
        ])

        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "ltx-fixture-key"])
        )
        session.endpointKind = ""
        session.modelName = ""
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "gpt-6.2-sol"
        session.production = f.project
        let store = try ShotsStore(
            catalog: .bundled(),
            document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [f.scene]),
            saveURL: f.project.shotsURL(for: f.scene.id)
        )
        session.sceneShots = store

        // 1. Inspector writes using the shared bundled skill and production LTX facts.
        #expect(await ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        #expect(store.currentShot?.prompt?.text == recordedProse)
        #expect(store.currentShot?.prompt?.sections.isEmpty == true)

        // 2. Production Setup writes using the exact same bundled skill and LTX facts.
        let catalog = try ContentCatalog.bundled()
        var editablePlan = try f.project.plan(sceneID: f.scene.id, shot: f.shot, scene: f.scene)
        #expect(await ShotSetupStep.writeLTXPrompt(
            project: f.project, scene: f.scene, shot: f.shot, plan: &editablePlan,
            catalog: catalog, session: session, transport: transport,
            waitForDeadline: ShotPromptWriter.neverExpires,
            persist: { try f.project.savePlan($0, sceneID: f.scene.id, shotID: f.shot.id) }
        ))
        #expect(editablePlan.writtenShot == recordedProse)

        let requests = await transport.requests
        #expect(requests.count == 2)
        let decodedPayloads = try decodeCapturedLTXFacts(from: requests, expectedSkill: LTXPromptSkill.instructions())
        #expect(decodedPayloads[0] == decodedPayloads[1])
        let facts = decodedPayloads[0]
        #expect(facts.renderModel == .ltx25 && facts.keys == .firstAndLast)
        #expect(facts.pictureTimes == [0, f.shot.duration] && facts.frameCount == 121)
        #expect(!facts.cameraLegs.isEmpty && facts.references.isEmpty)
        #expect(facts.cast?.map(\.name) == ["Elena", "Marcus", "Red Wool Coat"])
        #expect(facts.cast?.first(where: { $0.slug == "elena" })?.entityIDs == [f.womanID])
        #expect(facts.cast?.first(where: { $0.slug == "marcus" })?.entityIDs == [f.manID])
        #expect(facts.cast?.first(where: { $0.slug == "red-coat" })?.wornBy == "Elena")
        #expect(facts.dialogue == [.init(startFrame: 24, speaker: "Elena", text: f.spokenLine)])
        #expect(facts.style == "Photorealistic live-action, cinematic")
        #expect(
            facts.sound == "Soft footsteps on flagstones and a distant wall clock.\n"
                + "Distant rain tapping the windowpanes."
        )
        #expect(facts.music == "Low solitary cello.\nFaint strings swell at the close.")

        // 3. Reopen, freeze with paired Blockout keys, save, reopen, and replay byte-for-byte.
        try await verifyPairedKeyFreezeReopenReplay(at: root, fixture: f, expectedPrompt: recordedProse)
    }

    private func verifyPairedKeyFreezeReopenReplay(
        at root: URL,
        fixture f: PairedKeyTwoPersonFixture,
        expectedPrompt: String
    ) async throws {
        let reopenedBeforeFreeze = try ProductionProject.open(at: root)
        let reopenedScene = try #require(reopenedBeforeFreeze.scenes.first { $0.id == f.scene.id })
        let reopenedShot = try #require(reopenedScene.shots.first { $0.id == f.shot.id })
        let reopenedPlan = try reopenedBeforeFreeze.plan(
            sceneID: f.scene.id, shot: reopenedShot, scene: reopenedScene
        )
        #expect(reopenedPlan.writtenShot == expectedPrompt)

        let frozen = try await reopenedBeforeFreeze.freezeTake(
            scene: reopenedScene, shot: reopenedShot, plan: reopenedPlan, catalog: .bundled()
        ) { _ in throw CancellationError() }
        #expect(frozen.request.reviewedPrompt == expectedPrompt)
        #expect(frozen.request.beats.map(\.text) == [expectedPrompt])
        #expect(frozen.request.controls["prompt.text"] == .string(expectedPrompt))
        #expect(frozen.inputs.contains { $0.role == "startFrame" })
        #expect(frozen.inputs.contains { $0.role == "endFrame" })
        #expect(ShotPromptCompiler.nativeTags(in: frozen.request.reviewedPrompt).isEmpty)
        #expect(ShotPromptCompiler.aliasTags(in: frozen.request.reviewedPrompt).isEmpty)
        #expect(!frozen.request.reviewedPrompt.contains("Distant rain tapping"))
        #expect(!frozen.request.reviewedPrompt.contains("Faint strings swell"))
        #expect(!frozen.request.reviewedPrompt.contains("Photorealistic live-action"))

        try reopenedBeforeFreeze.saveTake(frozen, sceneID: f.scene.id)
        let reopenedAfterFreeze = try ProductionProject.open(at: root)
        let persistedTake = try #require(reopenedAfterFreeze.takes(sceneID: f.scene.id, shotID: f.shot.id).first)
        #expect(persistedTake.request.reviewedPrompt == expectedPrompt)
        #expect(persistedTake.request.controls["prompt.text"] == .string(expectedPrompt))

        let replayed = try reopenedAfterFreeze.replay(persistedTake)
        #expect(replayed.request.reviewedPrompt == expectedPrompt)
        #expect(replayed.request.controls["prompt.text"] == .string(expectedPrompt))
        #expect(replayed.request.beats.map(\.text) == [expectedPrompt])
    }

    @Test func ltxUnavailableProviderMalformedReplyAndH3TagsPreservePriorPromptAndBlockFreeze() async throws {
        let root = temporaryTestDirectory("ltx-f06-errors")
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        var scene = try project.createScene(named: "Fallback")
        let priorPrompt = "Existing director-approved LTX passage."
        scene.shots[0].prompt = ShotPrompt(
            sections: [],
            text: priorPrompt,
            sceneRevision: scene.revision,
            writtenBy: "user"
        )
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let shot = scene.shots[0]

        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "ltx-fixture-key"])
        )
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "gpt-6.2-sol"
        session.production = project
        let catalog = try ContentCatalog.bundled()
        let store = ShotsStore(
            catalog: catalog,
            document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: project.shotsURL(for: scene.id)
        )
        session.sceneShots = store
        var inspectorError: String?
        store.onError = { inspectorError = $0 }

        var plan = ShotPlan(writtenShot: priorPrompt)
        let offline = LTXRecordingTransport([], failure: URLError(.notConnectedToInternet))
        #expect(await !ShotsShotInspector.writePrompt(store: store, session: session, transport: offline))
        #expect(store.currentShot?.prompt?.text == priorPrompt)
        #expect(inspectorError != nil)

        session.errorMessage = nil
        #expect(await !ShotSetupStep.writeLTXPrompt(
            project: project, scene: scene, shot: shot, plan: &plan,
            catalog: catalog, session: session, transport: offline,
            waitForDeadline: ShotPromptWriter.neverExpires
        ))
        #expect(plan.writtenShot == priorPrompt)
        #expect(session.errorMessage != nil)

        // Malformed H3-tagged reply leaves both Inspector and Production prompts untouched.
        let badJSON = #"{"prompt":"[Shot 1] <Subject 1> crosses the hall."}"#
        let malformed = LTXRecordingTransport([
            LTXRecordingTransport.openAIReply(badJSON),
            LTXRecordingTransport.openAIReply(badJSON),
            LTXRecordingTransport.openAIReply(badJSON),
            LTXRecordingTransport.openAIReply(badJSON),
        ])
        #expect(await !ShotsShotInspector.writePrompt(store: store, session: session, transport: malformed))
        #expect(store.currentShot?.prompt?.text == priorPrompt)

        session.errorMessage = nil
        #expect(await !ShotSetupStep.writeLTXPrompt(
            project: project, scene: scene, shot: shot, plan: &plan,
            catalog: catalog, session: session, transport: malformed,
            waitForDeadline: ShotPromptWriter.neverExpires
        ))
        #expect(plan.writtenShot == priorPrompt)
        #expect(session.errorMessage != nil)

        // Freezing an H3-formatted prompt on an LTX shot fails before graph construction.
        for bad in [
            "<Subject 1> crosses the room.",
            "[Shot 1] A woman turns toward the door.",
            "integrated_multimodal_description: A woman turns toward the door.",
            "Elena says: <d>[English] Wait here.</d>",
        ] {
            let badPlan = ShotPlan(writtenShot: bad)
            #expect(throws: StudioError.self) {
                _ = try badPlan.ltxRequest(for: shot, id: UUID(), seed: 7, inputs: [])
            }
        }
    }
}

private actor LTXRecordingTransport: HTTPStreamingTransport {
    private(set) var requests: [URLRequest] = []
    private var replies: [HTTPResponse]
    private let failure: (any Error)?

    init(_ replies: [HTTPResponse], failure: (any Error)? = nil) {
        self.replies = replies
        self.failure = failure
    }

    static func openAIReply(_ text: String) -> HTTPResponse {
        let escaped = JSONValue.string(text).pythonDumps()
        let body = #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","#
            + #""content":[{"type":"output_text","text":\#(escaped)}]}]}"#
        return HTTPResponse(status: 200, body: Data(body.utf8))
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        if let failure { throw failure }
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        return replies.removeFirst()
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamResponse {
        let reply = try await send(request)
        return HTTPStreamResponse(status: reply.status, body: AsyncThrowingStream {
            $0.yield(reply.body)
            $0.finish()
        })
    }
}
