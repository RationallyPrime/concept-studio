import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Production shot plans and immutable requests")
struct ShotPlanTests {
    private func shot(seconds: Double) -> Shot {
        var shot = PrevisScene.make(
            id: "scene",
            name: "Test",
            takeID: "block",
            shotID: "shot",
            cameraMarkID: "camera"
        ).shots[0]
        shot.frameCount = ShotPlan.frameCount(seconds: seconds)
        shot.prompt = ShotPrompt(text: "The light moves slowly.", sceneRevision: 0, writtenBy: "test")
        return shot
    }

    @Test(arguments: [14.99, 15.0, 15.01, 24, 40, 60])
    func durationSelectsRecipeBeforeSnapAndCompilesOneContinuousTake(seconds: Double) throws {
        let shot = shot(seconds: seconds), graph = try ShotPlan.graph()
        var plan = ShotPlan()
        plan.requestedSeconds = seconds
        let clip = seconds <= 15
        let prompts = clip ? nil : try plan.promptTiming(for: shot).beatFrames.indices.map { "Beat \($0 + 1)." }
        let request = try plan.request(
            for: shot,
            id: UUID(),
            seed: 999,
            inputs: [],
            graph: graph,
            writtenPrompts: prompts
        )
        #expect(request.recipeID == (seconds <= 15 ? .clip : .longTake))
        #expect(request.expectedFrameCount == shot.frameCount)
        #expect(request.requestedSeconds == seconds)
        #expect(request.seedPolicy == .independentRandom)
        #expect(request.controls["27.continuity"]?.stringValue == "one take")
        let count = try #require(request.controls["27.shot_count"]?.intValue)
        #expect(request.branches.contains(.manualPrompts))
        #expect(request.graph["127"] == nil)
        #expect(request.beats.map(\.text) == (prompts ?? [shot.prompt?.text ?? ""]))
        let raw = try #require(request.controls["35.shots_json"]?.stringValue)
        let windows = try #require(JSONValue(parsing: raw).arrayValue)
        let lengths = try windows.map { try #require($0.objectValue?["seconds"]?.doubleValue) }
        #expect(Int((lengths.reduce(0, +) * 24).rounded()) == request.expectedFrameCount)
        #expect(windows.count == count)
        #expect(request.automaticVRAMProfile)
        #expect(request.graph["86"] == nil)
        if clip { #expect(count == 1) }
        if seconds == 24 { #expect(count == 2) }
        if seconds == 40 { #expect(count == 4) }
        #expect(request.controls["27.continuity.max_window_seconds"]?.doubleValue == (clip ? 33 : 15))
        #expect(request.controls["27.continuity.overlap_seconds"]?.doubleValue == 3)
        #expect(request.controls["27.continuity.refine_window_seconds"]?.doubleValue == 15.5)
        #expect(request.controls["27.continuity.stagger"]?.boolValue == true)
        #expect(request.controls["27.continuity.freenoise"]?.boolValue == true)
    }

    @Test func manualBoxCarriesReviewedAlignmentThroughNativeFieldParsing() throws {
        var shot = shot(seconds: 10)
        let alignment = "How the reference pictures align with the target video."
        let text = alignment + "\n\nintegrated_multimodal_description: The reader turns.\n\noverall_soundscape: Rain."
        shot.prompt = ShotPrompt(text: text, sceneRevision: 0, writtenBy: "template")
        let plan = ShotPlan()
        let request = try plan.request(for: shot, id: UUID(), seed: 12, inputs: [], graph: .bundled())
        #expect(request.reviewedPrompt == text)
        #expect(request.beats.first?.text == alignment + "\nThe reader turns.\n\noverall_soundscape: Rain.")
    }

    @MainActor @Test func writtenShotSurvivesReopeningAndBlockoutChangesUntilTheDraftIsRestored() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "The hall")
        var plan = try project.plan(sceneID: scene.id, shot: scene.shots[0])
        scene.shots[0].prompt = ShotPrompt(
            text: "A figure waits.",
            sceneRevision: scene.revision,
            writtenBy: "template"
        )
        #expect(plan.shotText(for: scene.shots[0]) == "A figure waits.")
        let own = "The figure opens the window."
        plan.writtenShot = own
        try project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)
        plan = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: scene.shots[0])
        scene.shots[0].prompt?.text = "Light fills the hall."
        scene.revision += 1
        let shot = scene.shots[0]
        #expect(plan.shotText(for: shot) == own)
        let frozen = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(frozen.request.reviewedPrompt == own)
        #expect(frozen.request.beats.first?.text == own)

        plan.writtenShot = " \n"
        #expect(plan.shotText(for: shot) == " \n")
        await #expect {
            try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
                throw CancellationError()
            }
        } throws: { $0.localizedDescription == "The Shot field is empty." }

        plan.writtenShot = nil
        #expect(plan.shotText(for: shot) == "Light fills the hall.")
        let restored = try plan.request(for: shot, id: UUID(), seed: 1, inputs: [], graph: .bundled())
        #expect(restored.beats.first?.text == "Light fills the hall.")
    }

    @Test(arguments: ["", "Tinted archival film"])
    func openingAndSavingVersionOnePreservesItsNativeRenderFields(legacyStyle: String) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Rain")
        var shot = scene.shots[0]
        let text = "Picture 1 aligns with the opening.\n\nintegrated_multimodal_description: The rain stops."
        shot.prompt = ShotPrompt(text: text, sceneRevision: scene.revision, writtenBy: "template")
        let folder = root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let style = legacyStyle.isEmpty ? "" : #""35.style":"\#(legacyStyle)","#
        let legacy = """
        {"version":1,"recipeID":"clip","routes":[],"takeCount":3,"fixedSeed":41,"branches":["manualPrompts"],
        "controls":{\(style)"35.soundscape":"A last drop falls.","35.music":"Quiet cello."}}
        """
        let url = folder.appendingPathComponent("plan.json")
        try Data(legacy.utf8).write(to: url)

        let migrated = try project.plan(sceneID: scene.id, shot: shot)
        #expect(migrated.version == ShotPlan.currentVersion)
        #expect(migrated.shotText(for: shot) == text)
        try project.savePlan(migrated, sceneID: scene.id, shotID: shot.id)
        #expect(try JSONValue(parsing: Data(contentsOf: url)).objectValue?["version"]?.intValue == ShotPlan
            .currentVersion)
        let reopened = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: shot)
        let request = try reopened.request(for: shot, id: UUID(), seed: 41, inputs: [], graph: .bundled())
        #expect(request.reviewedPrompt == text)
        #expect(request.batchCount == 1 && request.seedPolicy == .fixed)
        #expect(request.controls["35.style"]?.stringValue == legacyStyle)
        #expect(request.controls["35.soundscape"]?.stringValue == "A last drop falls.")
        #expect(request.controls["35.music"]?.stringValue == "Quiet cello.")
        let raw = try #require(request.controls["35.shots_json"]?.stringValue)
        let box = try #require(JSONValue(parsing: raw).arrayValue?.first?.objectValue)
        #expect(box["text"]?.stringValue == "Picture 1 aligns with the opening.\nThe rain stops.")

        shot.prompt?.text = "Fresh blocking."
        #expect(reopened.shotText(for: shot) == "Fresh blocking.")
    }

    @MainActor @Test func versionTwoLongTakeAtFifteenSecondsUsesOneWindowAndQueuesOneTake() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Rain")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 15)
        scene.shots[0].canvas = ShotCanvas(width: 768, height: 1024)
        let shot = scene.shots[0]
        let folder = root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacy = """
        {"version":2,"writtenShot":"The rain stops.","recipeID":"longTake","takeCount":3,"requestedSeconds":15,
        "fixedSeed":41,"routes":[],"branches":["manualPrompts"],"controls":{"27.continuity.max_window_seconds":10,
        "27.continuity.overlap_seconds":2,"27.continuity.refine_window_seconds":9,"27.continuity.freenoise":false,
        "27.continuity.stagger":false,"18.aspect_ratio.megapixels":1.25}}
        """
        try Data(legacy.utf8).write(to: folder.appendingPathComponent("plan.json"))
        let plan = try project.plan(sceneID: scene.id, shot: shot)
        let id = try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        let request = try plan.request(for: shot, id: id, seed: 41, inputs: [], graph: .bundled())
        #expect(request.recipeID == .clip && request.beats.map(\.frameCount) == [362])
        #expect(request.controls["27.shot_count"] == .int(1))
        #expect(request.requiresContinuousMovie)
        // The saved 15 s plan now needs a single window big enough for its snapped frame count.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let graphDigest = try sha256(encoder.encode(request.graph))
        #expect(graphDigest ==
            "482f9f3235b286dfe2b4830acf3db164b361778f7c62afe8a971e99e931e0c3f")

        let frozen = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        let jobs = ComputeJobList()
        jobs.makeBookmark = { Data($0.path.utf8) }
        try jobs.enqueueTakes([frozen], sceneID: scene.id, in: project, budget: 1)
        #expect(jobs.records.map(\.id) == [frozen.id])
        #expect(frozen.request.batchCount == 1 && frozen.request.seed == 41)
    }

    @Test func aNewFifteenSecondTakeRequiresTheCompleteMovieAndFrozenClipsKeepTheirDeliveryRule() throws {
        let shot = shot(seconds: 15)
        let plan = ShotPlan(branches: [.manualPrompts])
        let id = UUID()
        let request = try plan.request(for: shot, id: id, seed: 7, inputs: [], graph: .bundled())
        var take = TakeRecord(takeID: id, shotID: shot.id, sceneRevision: 0, request: request, inputs: [])
        let truncated = TakeMedia(
            startSeconds: 0, frameCount: 1, frameRateNumerator: 24, frameRateDenominator: 1,
            durationSeconds: 1.0 / 24, presentationTimes: [0], width: 1024, height: 1024, audioTracks: 0
        )
        #expect(request.beats.count == 1 && !take.accepts(truncated))
        take.request.recipeVersion = 1
        #expect(take.accepts(truncated))
    }

    @MainActor @Test func removingBlockingOmitsItsMovieAndPreservesAnUneditedLegacyRequest() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Doorway")
        let shot = scene.shots[0]
        var plan = ShotPlan(writtenShot: "The door opens.")
        plan.branches.insert(.controlVideo)
        let record = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(!record.request.branches.contains(.controlVideo))
        #expect(record.inputs.isEmpty)
        plan.version = 4
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let migrated = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
        #expect(migrated.resolvingBlocking(for: shot, in: scene).branches.contains(.controlVideo))
        try project.savePlan(migrated, sceneID: scene.id, shotID: shot.id)
        var edited = migrated
        edited.setSource(.picture("inputs/frame.png"), for: .first)
        #expect(!edited.resolvingBlocking(for: shot, in: scene).branches.contains(.controlVideo))
        scene.revision += 1
        let reopened = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
        #expect(!reopened.resolvingBlocking(for: shot, in: scene).branches.contains(.controlVideo))
    }

    @MainActor @Test func editorPromptFreezesOneTakeAndInspectorSurvivesDraftEdits() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Rain")
        let catalog = try ContentCatalog.bundled()
        let store = ShotsStore(
            catalog: catalog,
            document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: project.shotsURL(for: scene.id)
        )
        let shotID = scene.shots[0].id
        let prompt = ShotPrompt(
            text: "integrated_multimodal_description: [Shot 1] Rain falls across the empty courtyard.",
            sceneRevision: scene.revision, writtenBy: "test-model"
        )
        try store.perform(.setPrompt(shotID, prompt))
        let reviewed = try #require(store.currentScene)
        let shot = try #require(store.currentShot)
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        for endpoint in ShotFrameEndpoint.allCases {
            #expect(plan.source(for: endpoint) == .blockout)
            plan.setSource(.none, for: endpoint)
        }
        plan.fixedSeed = 77
        plan.controls["300.sol_tau"] = .double(1.9)
        plan.controls["50.profile"] = .string("96 GB · RTX PRO 6000")
        plan.controls[ShotPlan.steps.fieldID] = .int(12)
        plan.controls["15.next_free"] = .bool(true)
        plan.branches.insert(.gptImage)
        let record = try await project.freezeTake(
            scene: reviewed,
            shot: shot,
            plan: plan,
            catalog: catalog,
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(!record.request.automaticVRAMProfile)
        #expect(record.request.graph["111"] == nil)
        #expect(record.request.controls["15.run_name"]?.stringValue == record.takeID.uuidString)
        #expect(record.request.controls["15.next_free"]?.boolValue == false)
        #expect(record.request.controls["27.shot_count"]?.intValue == 1)
        try project.saveTake(record, sceneID: scene.id)
        plan.fixedSeed = nil
        plan.controls["300.sol_tau"] = .double(0.7)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let reopened = try ProductionProject.open(at: root)
        #expect(try reopened.plan(sceneID: scene.id, shot: shot) == plan)
        for receipt in try reopened.takes(sceneID: scene.id, shotID: shot.id) {
            #expect(receipt.request.seed == 77)
            #expect(receipt.request.batchCount == 1)
            #expect(receipt.request.seedPolicy == .fixed)
            #expect(receipt.request.requestedSeconds == shot.duration)
            #expect(receipt.request.recipeID == .clip)
            #expect(receipt.request.controls["300.sol_tau"]?.doubleValue == 1.9)
            #expect(receipt.request.controls["49.preset.steps"]?.intValue == 12)
            #expect(receipt.request.labels["300.sol_tau"] == "Sol threshold")
            #expect(receipt.request.reviewedPrompt == prompt.text)
        }
        try store.perform(.setFrameCount(shotID, shot.frameCount + 17))
        let edited = try #require(store.currentScene), changedShot = try #require(store.currentShot)
        await #expect(throws: StudioError.self) {
            try await project.freezeTake(
                scene: edited,
                shot: changedShot,
                plan: ShotPlan(),
                catalog: catalog,
                adapterFolder: { _ in throw CancellationError() }
            )
        }
    }

    @Test func chosenRefPackBuildAndRetainedBundleSurviveAssetChanges() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var asset = project.newAsset(name: "Rain room", role: .location)
        asset.description = "Live caption for latest build."
        try project.storeAsset(asset)
        _ = try writeTestRefPackBuild(
            in: root, slug: asset.slug, name: asset.name, role: .location,
            buildID: "v1", description: "Tall leaded windows wet with rain.", seedByte: 1
        )
        _ = try writeTestRefPackBuild(
            in: root, slug: asset.slug, name: asset.name, role: .location,
            buildID: "v2", description: "Dry paneled hall.", seedByte: 2
        )
        let route = ShotRoute(slug: asset.slug, method: .refpack, buildID: "v1")
        let latestRoute = ShotRoute(slug: asset.slug, method: .refpack, buildID: "v2")
        let scene = try project.createScene(named: "Room")
        var bound = scene
        bound.shots[0].referenceAssetSlugs = [asset.slug]
        // Build selection pins media. Both builds get their description from the asset.
        let context = try project.renderContext(scene: bound, shot: bound.shots[0], plan: .init(routes: [route]))
        #expect(context.references?.groups.first?.description == "Live caption for latest build.")
        #expect(context.references?.groups.first?.tags == ["<Picture 1>"])
        let latestContext = try project.renderContext(
            scene: bound, shot: bound.shots[0], plan: .init(routes: [latestRoute])
        )
        #expect(latestContext.references?.groups.first?.description == "Live caption for latest build.")

        let inputs = try project.freezeRoutes([route], adapterFolder: { _ in throw CancellationError() })
        let shot = shot(seconds: 10)
        let original = try ShotPlan(routes: [route]).request(
            for: shot, id: UUID(), seed: 77, inputs: inputs, graph: .bundled(), referenceMap: context.references
        )
        let ref = try #require(inputs.first)
        #expect(ref.role == "refpack" && ref.sourceID == "\(asset.id)/v1")
        #expect(original.controls["192.item_1"]?.stringValue ==
            "refpack: " + URL(fileURLWithPath: ref.retainedPath).lastPathComponent)
        #expect(original.controls["35.reference_sections"]?.stringValue?.contains("Live caption for latest build.")
            == true)

        // Tampering with the source RefPack bytes refuses a fresh freeze while retained bundle bytes stay intact.
        let source = ReferenceAssetCatalog.folder(inProject: root)
            .appendingPathComponent(asset.slug).appendingPathComponent("v1/refpack/\(asset.slug).safetensors")
        try Data("replacement".utf8).write(to: source)
        #expect(throws: StudioError.self) { try project.freezeRoutes(
            [route],
            adapterFolder: { _ in throw CancellationError() }
        ) }
    }

    @Test func unbuiltRefPackBlocksUntilBuiltThenSuppliesAutomaticReferenceSections() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var actor = project.newAsset(name: "Reader", role: .character)
        actor.description = "Slender reader with dark hair in a low bun."
        try project.storeAsset(actor)
        let scene = try project.createScene(named: "Station")
        let route = ShotRoute(slug: actor.slug, method: .refpack)
        let plan = ShotPlan(routes: [route])
        #expect(project.routeIssues(
            scene: scene,
            shot: scene.shots[0],
            plan: plan,
            adapterFolder: { _ in throw CancellationError() }
        ).first?.contains("Build a RefPack") == true)

        _ = try writeTestRefPackBuild(
            in: root, slug: actor.slug, name: actor.name, role: .character,
            buildID: "v1", description: actor.description, seedByte: 4
        )
        let context = try project.renderContext(scene: scene, shot: scene.shots[0], plan: plan)
        let map = try #require(context.references)
        #expect(map.groups.first?.tags == ["<Picture 1>"])
        #expect(map.groups.first?.description == actor.description)
        let actionText = "<Subject 1> waits calmly on the platform."
        let text = (ShotPromptCompiler.sharedReferenceSections(for: map) + [
            "detailed_description:\n\(actionText)", "overall_soundscape:\nQuiet hum.", "non_diegetic_music:\nN/A",
        ]).joined(separator: "\n\n")
        let prompt = ShotPrompt(
            sections: ShotPromptCompiler.referenceSections(in: text), text: text,
            sceneRevision: context.scene.revision, writtenBy: "test-model"
        )
        var renderedShot = scene.shots[0]
        renderedShot.prompt = prompt
        let inputs = try project.freezeRoutes([route], adapterFolder: { _ in throw CancellationError() })
        let request = try plan.request(
            for: renderedShot, id: UUID(), seed: 2, inputs: inputs, graph: .bundled(), referenceMap: map
        )
        #expect(request.controls["35.reference_sections"]?.stringValue?.contains("subject_definitions:") == true)
        #expect(request.controls["35.reference_sections"]?.stringValue?.contains(actor.description) == true)
        #expect(request.reviewedPrompt == prompt.text)
        #expect(!request.beats[0].text.contains("subject_definitions:"))
        var editedPlan = plan
        let action = try #require(prompt.sections.first { $0.key == "detailed_description" }?.text)
        let edited = "The reader steps through the door."
        editedPlan.writtenShot = prompt.text.replacingOccurrences(of: action, with: edited)
        let changed = try editedPlan.request(
            for: renderedShot, id: UUID(), seed: 2, inputs: inputs, graph: .bundled(), referenceMap: map
        )
        #expect(changed.reviewedPrompt == editedPlan.writtenShot)
        #expect(changed.controls["35.reference_sections"] == request.controls["35.reference_sections"])
        #expect(changed.beats[0].text == request.beats[0].text.replacingOccurrences(of: action, with: edited))
    }
}

extension ShotPlanTests {
    /// Frozen POSTs from 69931f8 with the retired RefMod and strict inputs removed.
    @Test(arguments: [
        (0.01, "fd1eca1d6a6a2fbe16546dc4179dc76a1642501f14103d43108b448c5ea0215a"),
        (1, "68a64d5f1125f027edf1d6605a67015a1a28a4dd8bb8a4499aec8397ba6a20ec"),
        (5, "1e0780bf2ecfef7ba89fbf5a692677234ffbe43263ab1316d167b7cb23dd943b"),
        (10, "65d86fbe0299d93d9233a1c15bea7aed7b39957d99f8915024e5b2d998297ba7"),
        (14.99, "5e5c7ace36f7880947e62a34d4cf567732262a7ccc482d2ee854ac2957b4b6af"),
        (15, "5e5c7ace36f7880947e62a34d4cf567732262a7ccc482d2ee854ac2957b4b6af"),
    ])
    func shortClipKeepsItsFrozenPostBytes(seconds: Double, expectedDigest: String) throws {
        let shot = shot(seconds: seconds)
        let id = try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        var plan = ShotPlan(writtenShot: "The rain stops.", requestedSeconds: seconds)
        plan.controls["35.soundscape"] = .string("A last drop falls.")
        plan.controls["35.music"] = .string("Quiet cello.")
        plan.controls["15.notes"] = .string("Keep the wide shot.")
        let request = try plan.request(for: shot, id: id, seed: 41, inputs: [], graph: .bundled())
        #expect(sha256(CockpitComfyClient.body(graph: request.graph, clientID: id)) == expectedDigest)
    }

    @Test func longTakeUsesTheWindowCapAndOverlapEvenWithSavedTimingControls() throws {
        var plan = ShotPlan(requestedSeconds: 40)
        plan.controls["27.continuity.max_window_seconds"] = .double(5)
        plan.controls["27.continuity.overlap_seconds"] = .double(5)
        let request = try plan.request(
            for: shot(seconds: 40), id: UUID(), seed: 7, inputs: [], graph: .bundled(),
            writtenPrompts: ["First", "Second", "Third", "Fourth"]
        )
        #expect(request.controls["27.continuity.max_window_seconds"] == .double(15))
        #expect(request.controls["27.continuity.overlap_seconds"] == .double(3))
        #expect(request.controls["27.shot_count"] == .int(4))
    }

    @MainActor @Test(arguments: [5.0, 24.0])
    func writerSceneCarriesRefPackWardrobeAndReferenceSections(seconds: Double) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: seconds)
        let shot = scene.shots[0]
        var reader = project.newAsset(name: "The reader", role: .character)
        reader.description = "Tall reader in a worn red wool coat."
        var scarf = project.newAsset(name: "a grey scarf", role: .outfit)
        scarf.description = "Hand-knitted grey wool scarf."
        try project.storeAsset(reader)
        try project.storeAsset(scarf)
        _ = try writeTestRefPackBuild(
            in: root, slug: reader.slug, name: reader.name, role: .character,
            buildID: "v1", description: reader.description, seedByte: 1
        )
        _ = try writeTestRefPackBuild(
            in: root, slug: scarf.slug, name: scarf.name, role: .outfit,
            buildID: "v1", description: scarf.description, seedByte: 2
        )
        var plan = ShotPlan(writtenShot: "The reader turns.", routes: [
            ShotRoute(slug: reader.slug, method: .refpack, buildID: "v1"),
            ShotRoute(slug: scarf.slug, method: .refpack, buildID: "v1"),
        ], requestedSeconds: seconds)
        plan.assignOutfit(scarf.slug, to: reader.slug, assets: project.assets)
        let model = ShotPromptModelStub(seconds == 5
            ? ["integrated_multimodal_description: <Subject 1> turns to the window."]
            : ["Turns to the window.", "The reader sits."])
        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(),
            writePrompts: { input in try await ShotPromptWriter.write(
                input, using: { .init(client: model) }, waitForDeadline: ShotPromptWriter.neverExpires
            ) },
            adapterFolder: { _ in throw CancellationError() }
        )
        let message = try #require(await model.scene)
        #expect(message.contains("The reader: <Subject 1> <Character 1> <Picture 1>"))
        #expect(message.contains("a grey scarf: <Outfit 1> <Picture 2>"))
        #expect(!message.contains(reader.description))
        #expect(!message.contains(scarf.description))
        #expect(message.hasSuffix("Scene:\n<Subject 1> wears the outfit in <Picture 2>.\nThe reader turns."))
        #expect(take.request.reviewedPrompt == "The reader turns.")
        let sections = try #require(take.request.controls["35.reference_sections"]?.stringValue)
        #expect(sections.contains(reader.description))
        #expect(sections.contains(scarf.description))
    }

    @Test func handOverCoversTheStaggeredReachOfTheWindowBefore() {
        // 1,161 frames in five 90-latent windows: a staggered fourth window can end at frame 1,008, while the
        // fifth beat starts at frame 927, so the window before owns at least 3.375 s of that beat.
        let beats = (0 ..< 5).map { (1161 * ($0 + 1)) / 5 - (1161 * $0) / 5 }
        #expect(ShotPlan.windowsCoverBeats(beats, latents: 342, window: 90, overlap: 21))
        let handOver = ShotPlan.handOverSeconds(beats, latents: 342, window: 90, overlap: 21)
        #expect(handOver >= 3.375)
        #expect(handOver > ShotPlan.windowOverlap)
    }

    @Test func capAloneCannotApproveAWindowThatOwnsTheWrongBeat() {
        #expect(!ShotPlan.windowsCoverBeats(Array(repeating: 66, count: 6), latents: 117, window: 40, overlap: 21))
    }

    @MainActor @Test func queuedTakesKeepTheirTypedNameAndPerShotRunNumber() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Hall")
        let shot = scene.shots[0]
        let jobs = ComputeJobList()
        jobs.makeBookmark = { Data($0.path.utf8) }
        var plan = ShotPlan(writtenShot: "The lamps go out.")
        let catalog = try ContentCatalog.bundled()
        func queue(_ plan: ShotPlan) async throws -> TakeRecord {
            let take = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: catalog) { _ in
                throw CancellationError()
            }
            try jobs.enqueueTakes([take], sceneID: scene.id, in: project, budget: 1)
            return try project.take(sceneID: scene.id, shotID: shot.id, id: take.id)
        }

        let first = try await queue(plan)
        #expect(first.runName == "" && first.runNumber == 1)
        let name = "  Lamps · corridor  "
        plan.runName = name
        let second = try await queue(plan)
        #expect(second.runName == name && second.runNumber == 2)
        #expect(second.request.controls["15.run_name"] == .string(second.id.uuidString))
        #expect(second.request.controls["15.run_number"] == first.request.controls["15.run_number"])

        let takes = try project.takes(sceneID: scene.id, shotID: shot.id)
        plan.setRunNumber(7, after: takes)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let reopened = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: shot)
        let third = try await queue(reopened)
        let fourth = try await queue(reopened)
        #expect(third.runNumber == 7 && fourth.runNumber == 8)
        #expect(fourth.runName == name)
        #expect(try project.plan(sceneID: scene.id, shot: shot) == reopened)
    }
}

@Suite("Reference choice in the shot route editor")
struct ShotRouteReferenceChoiceTests {
    @Test func choosingARefPackBuildResetsAnyAdapterStrengthToOne() {
        var route = ShotRoute(slug: "mara", method: .adapter)
        route.strength = 1.4
        let chosen = route.choosingRefPack("mara-refpack-2")
        #expect(chosen.method == .refpack)
        #expect(chosen.buildID == "mara-refpack-2")
        #expect(chosen.strength == 1)
    }

    @Test func switchingRefPackBuildsUpdatesBuildIDAndKeepsNativeStrength() {
        var route = ShotRoute(slug: "mara", method: .refpack)
        route.buildID = "mara-refpack-1"
        route.strength = 0.7
        let chosen = route.choosingRefPack("mara-refpack-2")
        #expect(chosen.buildID == "mara-refpack-2")
        #expect(chosen.strength == 1)
    }

    @Test func switchingBackToRefPackMethodResetsAdapterStrengthWhileKeepingBuildID() {
        var route = ShotRoute(slug: "mara", method: .refpack, buildID: "mara-refpack-1")
        route = route.selectingMethod(.adapter)
        route.strength = 0.65
        let back = route.selectingMethod(.refpack)
        #expect(back.method == .refpack)
        #expect(back.buildID == "mara-refpack-1")
        #expect(back.strength == 1)
    }

    @Test func legacyReferenceAndTextRoutesDecodeCleanlyAsRefPack() throws {
        let json = """
        {"version":5,"writtenShot":"Hallway.","branches":["manualPrompts"],"controls":{},"routes":[
          {"slug":"mara","method":"reference","strength":0.7,"buildID":"v1","setPath":"old.safetensors"},
          {"slug":"cloak","method":"text","description":"Wool cloak.","strength":0.4,"buildID":"stale"},
          {"slug":"tairn","method":"adapter","strength":0.8,"runID":"run-1","checkpoint":"s.safetensors"}
        ]}
        """
        let decoded = try JSONDecoder().decode(ShotPlan.self, from: Data(json.utf8))
        #expect(decoded.routes.count == 3)
        #expect(decoded.routes[0].method == .refpack && decoded.routes[0].strength == 1)
        #expect(decoded.routes[0].buildID == "v1")
        #expect(decoded.routes[1].method == .refpack && decoded.routes[1].strength == 1)
        #expect(decoded.routes[1].buildID == nil)
        #expect(decoded.routes[2].method == .adapter && decoded.routes[2].strength == 0.8)
    }
}
