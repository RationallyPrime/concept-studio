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

    @Test(arguments: [15.0, 15.01, 60])
    func durationSelectsRecipeBeforeSnapAndCompilesOneContinuousTake(seconds: Double) throws {
        let shot = shot(seconds: seconds), graph = try ShotPlan.graph()
        var plan = ShotPlan(recipeID: .suggested(seconds: seconds))
        plan.requestedSeconds = seconds
        #expect(plan.recipeID == (seconds <= 15 ? .clip : .longTake))
        if seconds == 15 { #expect(ShotRecipe.longTake.accepts(seconds: seconds)) }
        let request = try plan.request(for: shot, id: UUID(), seed: 999, inputs: [], graph: graph)
        #expect(request.expectedFrameCount == shot.frameCount)
        #expect(request.requestedSeconds == seconds)
        #expect(request.seedPolicy == .independentRandom)
        #expect(request.controls["27.continuity"]?.stringValue == "one take")
        #expect(request.controls["27.shot_count"]?.intValue == request.beats.count)
        #expect(request.beats.map(\.frameCount).reduce(0, +) == shot.frameCount)
        #expect(request.beats.allSatisfy { $0.text == shot.prompt?.text })
        let raw = try #require(request.controls["35.shots_json"]?.stringValue)
        let windows = try #require(JSONValue(parsing: raw).arrayValue)
        let lengths = try windows.map { try #require($0.objectValue?["seconds"]?.doubleValue) }
        #expect(Int((lengths.reduce(0, +) * 24).rounded()) == request.expectedFrameCount)
        #expect(request.automaticVRAMProfile)
        #expect(request.graph["127"] == nil)
        #expect(request.graph["86"] == nil)
        if seconds == 60 { #expect(request.beats.count > 1) }
        if seconds > 15 {
            plan.recipeID = .clip
            #expect(throws: StudioError.self) { try plan.beatFrames(for: shot, graph: graph) }
        }
    }

    @Test func manualBoxCarriesReviewedAlignmentAndTextRouteThroughNativeFieldParsing() throws {
        var shot = shot(seconds: 10)
        let alignment = "How the reference pictures align with the target video."
        let text = alignment + "\n\nintegrated_multimodal_description: The reader turns.\n\noverall_soundscape: Rain."
        shot.prompt = ShotPrompt(text: text, sceneRevision: 0, writtenBy: "template")
        let plan = ShotPlan(recipeID: .clip, routes: [ShotRoute(slug: "reader", description: "Red coat.")])
        let request = try plan.request(for: shot, id: UUID(), seed: 12, inputs: [], graph: .bundled())
        #expect(request.reviewedPrompt == text)
        #expect(request.beats.first?.text == alignment + "\nRed coat.\nThe reader turns.\n\noverall_soundscape: Rain.")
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
        let frozen = try await project.freezeTakes(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(frozen.first?.request.reviewedPrompt == own)
        #expect(frozen.first?.request.beats.first?.text == own)

        plan.writtenShot = " \n"
        #expect(plan.shotText(for: shot) == " \n")
        await #expect {
            try await project.freezeTakes(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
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
        #expect(migrated.version == 2)
        #expect(migrated.shotText(for: shot) == text)
        try project.savePlan(migrated, sceneID: scene.id, shotID: shot.id)
        #expect(try JSONValue(parsing: Data(contentsOf: url)).objectValue?["version"]?.intValue == 2)
        let reopened = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: shot)
        let request = try reopened.request(for: shot, id: UUID(), seed: 41, inputs: [], graph: .bundled())
        #expect(request.reviewedPrompt == text)
        #expect(request.batchCount == 3 && request.seedPolicy == .fixed)
        #expect(request.controls["35.style"]?.stringValue == legacyStyle)
        #expect(request.controls["35.soundscape"]?.stringValue == "A last drop falls.")
        #expect(request.controls["35.music"]?.stringValue == "Quiet cello.")
        let raw = try #require(request.controls["35.shots_json"]?.stringValue)
        let box = try #require(JSONValue(parsing: raw).arrayValue?.first?.objectValue)
        #expect(box["text"]?.stringValue == "Picture 1 aligns with the opening.\nThe rain stops.")

        shot.prompt?.text = "Fresh blocking."
        #expect(reopened.shotText(for: shot) == "Fresh blocking.")
    }

    @Test func invalidOverlapStopsBeforeCompilingLongGraph() throws {
        var plan = ShotPlan(recipeID: .longTake)
        plan.controls["27.continuity.max_window_seconds"] = .double(5)
        plan.controls["27.continuity.overlap_seconds"] = .double(5)
        #expect(throws: StudioError.self) { try plan.beatFrames(for: shot(seconds: 60), graph: .bundled()) }
    }

    @Test func capAloneCannotApproveAWindowThatOwnsTheWrongBeat() throws {
        var shot = shot(seconds: 16.5)
        shot.frameCount = 396
        var plan = ShotPlan(recipeID: .longTake)
        plan.controls["27.continuity.max_window_seconds"] = .double(6)
        plan.controls["27.continuity.overlap_seconds"] = .double(3)
        #expect(throws: StudioError.self) { try plan.beatFrames(for: shot, graph: .bundled()) }
    }

    @MainActor @Test func editorPromptFreezesDistinctBatchAndInspectorSurvivesDraftEdits() async throws {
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
        let prompt = try ShotPromptCompiler.template(ShotPromptCompiler.facts(
            scene: scene,
            shotID: shotID,
            catalog: catalog
        ))
        try store.perform(.setPrompt(shotID, prompt))
        let reviewed = try #require(store.currentScene)
        let shot = try #require(store.currentShot)
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        #expect(plan.branches.isSuperset(of: [.startFrame, .endFrame]))
        plan.branches.subtract([.startFrame, .endFrame])
        plan.takeCount = 2
        plan.fixedSeed = 77
        plan.controls["300.sol_tau"] = .double(1.9)
        plan.controls["50.profile"] = .string("96 GB · RTX PRO 6000")
        plan.controls[ShotPlan.steps.fieldID] = .int(12)
        plan.controls["15.next_free"] = .bool(true)
        plan.branches.insert(.gptImage)
        let records = try await project.freezeTakes(
            scene: reviewed,
            shot: shot,
            plan: plan,
            catalog: catalog,
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(Set(records.map(\.takeID)).count == 2)
        for record in records {
            #expect(!record.request.automaticVRAMProfile)
            #expect(record.request.graph["111"] == nil)
            #expect(record.request.controls["15.run_name"]?.stringValue == record.takeID.uuidString)
            #expect(record.request.controls["15.next_free"]?.boolValue == false)
            #expect(record.request.controls["27.shot_count"]?.intValue == 1)
            try project.saveTake(record, sceneID: scene.id)
        }
        plan.takeCount = 5
        plan.fixedSeed = nil
        plan.controls["300.sol_tau"] = .double(0.7)
        plan.recipeID = .longTake
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let reopened = try ProductionProject.open(at: root)
        #expect(try reopened.plan(sceneID: scene.id, shot: shot) == plan)
        for receipt in try reopened.takes(sceneID: scene.id, shotID: shot.id) {
            #expect(receipt.request.seed == 77)
            #expect(receipt.request.batchCount == 2)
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
            try await project.freezeTakes(
                scene: edited,
                shot: changedShot,
                plan: ShotPlan(recipeID: .clip),
                catalog: catalog,
                adapterFolder: { _ in throw CancellationError() }
            )
        }
    }

    @Test func chosenReferenceBuildAndRetainedInputsSurviveAssetChanges() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let asset = project.newAsset(name: "Rain room", role: .location)
        try project.storeAsset(asset)
        let folder = ReferenceAssetCatalog.folder(inProject: root)
        for version in ["v1", "v2"] {
            let build = folder.appendingPathComponent(asset.slug).appendingPathComponent(version)
            try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
            let file = build.appendingPathComponent("room.safetensors")
            try Data(version.utf8).write(to: file)
            let receipt = try ReferenceAssetReceipt(
                slug: asset.slug, name: asset.name, role: asset.role, description: "Room at " + version,
                artifacts: [.init(kind: .refmod, path: file.lastPathComponent, sha256: RunArtifacts.sha256(of: file))]
            )
            try JSONEncoder().encode(receipt).write(to: build.appendingPathComponent("receipt.json"))
        }
        var route = ShotRoute(slug: asset.slug, method: .reference, strength: 0.5, buildID: "v1")
        let inputs = try project.freezeRoutes([route], adapterFolder: { _ in throw CancellationError() })
        let shot = shot(seconds: 10)
        let original = try ShotPlan(recipeID: .clip, routes: [route])
            .request(for: shot, id: UUID(), seed: 77, inputs: inputs, graph: .bundled())
        #expect(original.controls["192.item_1"]?.stringValue == "refmod: room.safetensors")
        #expect(original.controls["192.refmod_strength"]?.doubleValue == 0.5)
        let scene = try project.createScene(named: "Room")
        var bound = scene
        bound.shots[0].referenceAssetSlugs = [asset.slug]
        let context = try project.renderContext(scene: bound, shot: bound.shots[0], plan: .init(
            recipeID: .clip,
            routes: [route]
        ))
        #expect(context.scene.shots[0].notes.description.contains("Room at v1"))
        #expect(!context.scene.shots[0].notes.description.contains("Room at v2"))
        #expect(context.references == nil)
        let ref = try #require(inputs.first)
        #expect(ref.sourceID == "\(asset.id)/v1")
        #expect(try Data(contentsOf: root.appendingPathComponent(ref.retainedPath)) == Data("v1".utf8))
        route.method = .text
        route.description = "A room with rain against the windows."
        let textContext = try project.renderContext(scene: bound, shot: bound.shots[0], plan: .init(
            recipeID: .clip,
            routes: [route]
        ))
        #expect(textContext.scene.shots[0].referenceAssetSlugs.isEmpty)
        #expect(textContext.scene.shots[0].notes.description.contains(route.description))
        var stale = bound.shots[0]
        stale.prompt = ShotPrompt(text: "Find <Picture 1>.", sceneRevision: bound.revision, writtenBy: "test")
        #expect(project.routeIssues(
            scene: bound,
            shot: stale,
            plan: .init(recipeID: .clip, routes: [route]),
            adapterFolder: { _ in throw CancellationError() }
        )
        .contains { $0.contains("<Picture 1>") })
        let textInputs = try project.freezeRoutes([route], adapterFolder: { _ in throw CancellationError() })
        #expect(textInputs.isEmpty)
        let textRequest = try ShotPlan(recipeID: .clip, routes: [route])
            .request(for: shot, id: UUID(), seed: 77, inputs: textInputs, graph: .bundled())
        #expect(textRequest.controls["192.item_1"]?.stringValue == "(none)")
        #expect(textRequest.beats.allSatisfy { $0.text.contains(route.description) })
        let source = folder.appendingPathComponent(asset.slug).appendingPathComponent("v1/room.safetensors")
        try Data("replacement".utf8).write(to: source)
        route.method = .reference
        #expect(throws: StudioError.self) { try project.freezeRoutes(
            [route],
            adapterFolder: { _ in throw CancellationError() }
        ) }
    }

    @Test func unapprovedBackdropBlocksOnlyTheParticipantPicture() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var actor = project.newAsset(name: "Reader", role: .character)
        let picture = ProductionPicture(id: UUID(), name: "Bookshop", original: "original.jpg")
        actor.pictures = [picture]
        try project.storeAsset(actor)
        try Data("original".utf8).write(to: root.appendingPathComponent(picture.original))
        let scene = try project.createScene(named: "Station")
        let route = ShotRoute(slug: actor.slug, method: .reference, pictureID: picture.id)
        let plan = ShotPlan(recipeID: .clip, routes: [route])
        #expect(project.routeIssues(
            scene: scene,
            shot: scene.shots[0],
            plan: plan,
            adapterFolder: { _ in throw CancellationError() }
        ).first?
            .contains("backdrop") == true)
        actor.pictures[0].approvedCut = "cut.png"
        try Data("cut".utf8).write(to: root.appendingPathComponent("cut.png"))
        try project.storeAsset(actor)
        let context = try project.renderContext(scene: scene, shot: scene.shots[0], plan: plan)
        let map = try #require(context.references)
        #expect(map.groups.first?.tags == ["<Picture 1>"])
        let prompt = try ShotPromptCompiler.template(ShotPromptCompiler.facts(
            scene: context.scene,
            shotID: scene.shots[0].id,
            catalog: ContentCatalog.bundled(),
            referenceMap: map
        ))
        var renderedShot = scene.shots[0]
        renderedShot.prompt = prompt
        let inputs = try project.freezeRoutes([route], adapterFolder: { _ in throw CancellationError() })
        let request = try plan.request(for: renderedShot, id: UUID(), seed: 2, inputs: inputs, graph: .bundled())
        #expect(request.controls["35.reference_sections"]?.stringValue?.contains("subject_definitions:") == true)
        #expect(request.reviewedPrompt == prompt.text)
        #expect(!request.beats[0].text.contains("subject_definitions:"))
        var editedPlan = plan
        let action = try #require(prompt.sections.first { $0.key == "detailed_description" }?.text)
        let edited = "The reader steps through the door."
        editedPlan.writtenShot = prompt.text.replacingOccurrences(of: action, with: edited)
        let changed = try editedPlan.request(for: renderedShot, id: UUID(), seed: 2, inputs: inputs, graph: .bundled())
        #expect(changed.reviewedPrompt == editedPlan.writtenShot)
        #expect(changed.controls["35.reference_sections"] == request.controls["35.reference_sections"])
        #expect(changed.beats[0].text == request.beats[0].text.replacingOccurrences(of: action, with: edited))
        #expect(try Data(contentsOf: root.appendingPathComponent(inputs[0].retainedPath)) == Data("cut".utf8))
    }
}
