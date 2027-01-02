import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

@MainActor
@Suite("Wardrobe in submitted production prompts")
struct ShotWardrobePromptTests {
    @Test(arguments: [ShotRoute.Method.refpack, .adapter])
    func submittedBeatBindsTheRefPackOutfitToItsWearerAndReusesRefPackText(
        characterMethod: ShotRoute.Method
    ) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        let keeper = try participant(
            "The Keeper", role: .character, description: "Broad-shouldered man with grey-streaked hair.",
            seedByte: 3, project: &project
        )
        let cloak = try participant(
            "Travelling cloak", role: .outfit, description: "Dark wool cloak with a silver clasp.",
            seedByte: 9, project: &project
        )
        let actor = try characterRoute(keeper, method: characterMethod, project: project)
        let outfit = ShotRoute(slug: cloak.slug, method: .refpack, buildID: "v1")
        scene.shots[0].referenceAssetSlugs = [keeper.slug, cloak.slug]
        var plan = ShotPlan(writtenShot: "A door opens.", routes: [actor, outfit])
        plan.assignOutfit(cloak.slug, to: keeper.slug, assets: project.assets)
        let frozen = try await project
            .freezeTake(scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled()) { _ in root }

        let picture = characterMethod == .adapter ? "<Picture 1>" : "<Picture 2>"
        let wearer = characterMethod == .adapter ? keeper.name : "<Subject 1>"
        let wardrobe = "\(wearer) wears the outfit in \(picture)."
        let beat = try #require(frozen.request.beats.first?.text)
        #expect(beat.contains(wardrobe))
        #expect(beat.contains("A door opens."))
        #expect(!beat.contains("Wardrobe follows"))

        let sections = try #require(frozen.request.controls["35.reference_sections"]?.stringValue)
        #expect(sections.contains("Dark wool cloak with a silver clasp."))
        if characterMethod == .refpack {
            #expect(sections.contains("Broad-shouldered man with grey-streaked hair."))
        }
        let raw = try #require(frozen.request.controls["35.shots_json"]?.stringValue)
        #expect(try JSONValue(parsing: raw).arrayValue?.first?.objectValue?["text"]?.stringValue == beat)
        // All RefPack routes auto-bundle into a single refpack input.
        #expect(frozen.inputs.map(\.role) == (characterMethod == .adapter ? ["adapter", "refpack"] : ["refpack"]))
    }

    private func wardrobe(in root: URL) throws -> (ProductionProject, PrevisScene, ShotPlan) {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        let keeper = try participant(
            "The Keeper", role: .character, description: "Grey-haired man in his fifties.", seedByte: 5,
            project: &project
        )
        let cloak = try participant(
            "Travelling cloak", role: .outfit, description: "Heavy dark wool travelling cloak.", seedByte: 13,
            imageCount: 2, project: &project
        )
        let hall = try participant(
            "Hall", role: .location, description: "Stone vaulted hall with iron sconces.", seedByte: 21,
            project: &project
        )
        scene.shots[0].referenceAssetSlugs = [keeper.slug, cloak.slug, hall.slug]
        var plan = ShotPlan(
            writtenShot: "The Keeper waits by the door.",
            routes: [
                ShotRoute(slug: keeper.slug, method: .refpack, buildID: "v1"),
                ShotRoute(slug: cloak.slug, method: .refpack, buildID: "v1"),
                ShotRoute(slug: hall.slug, method: .refpack, buildID: "v1"),
            ]
        )
        plan.assignOutfit(cloak.slug, to: keeper.slug, assets: project.assets)
        return (project, scene, plan)
    }

    @Test func textOnlyCastRendersFromItsDescription() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, scene, plan) = try wardrobe(in: root)
        for index in plan.routes.indices {
            plan.routes[index] = ShotRoute(slug: plan.routes[index].slug, method: .textOnly)
        }
        try project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)
        let take = try await project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled()
        ) { _ in throw CancellationError() }
        let words = try #require(take.request.beats.first?.text)
        #expect(words.contains("The Keeper: Grey-haired man in his fifties."))
        #expect(words.contains("Hall: Stone vaulted hall with iron sconces."))
        #expect(words.contains("The Keeper waits by the door."))
        #expect(take.inputs.allSatisfy { $0.role != "adapter" })
    }

    @Test(arguments: [true, false], [true, false])
    func screenTestUsesTheSameWardrobeWithoutTouchingTheLongTakeOrQueue(inherit: Bool, smaller: Bool) async throws {
        let root = temporaryTestDirectory()
        let defaults = IsolatedDefaults()
        defer {
            defaults.remove()
            try? FileManager.default.removeItem(at: root)
        }
        var (project, scene, plan) = try wardrobe(in: root)
        scene.shots[0].resize(frames: ShotPlan.frameCount(seconds: 36))
        scene.shots[0].canvas = ShotCanvas(width: 1024, height: 576)
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.6)
        plan.namedAspect = .landscape
        if inherit {
            let text = try #require(plan.writtenShot)
            scene.shots[0].prompt = ShotPrompt(text: text, sceneRevision: scene.revision, writtenBy: "model")
            plan.writtenShot = nil
        }
        let original = scene.shots[0]
        plan.requestedSeconds = 36
        plan.h3BeatStarts = [270, 601]
        plan.controls["27.frozen_steps"] = .int(-1)
        plan.setSource(.previousShot, for: .first)
        plan.setSource(.blockout, for: .last)
        plan.fixedSeed = 72
        plan.restyle = RestyleSource(shotID: original.id, takeID: UUID(), digest: "restyle")
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.savePlan(plan, sceneID: scene.id, shotID: original.id)
        try project.reloadScenes()
        let edit = try project.edit(for: scene.id)
        let session = StudioSession(
            preferences: defaults.defaults, secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.production = project
        session.openScene(scene.id)
        let store = try #require(session.sceneShots)
        if !inherit { _ = try store.copyShot(original.id) }
        let before = try #require(store.currentScene?.shots)
        if inherit {
            session.advancedUser = smaller
            let controls = ShotControls(content: ShotSetupStep(
                session: session, project: project, store: store, scene: scene, shot: original, takes: [],
                plan: .constant(plan), savePlan: { _ in }, requirements: ShotRequirements(), changeFrame: { _, _ in }
            ))
            defer { controls.close() }
            let small = "Make a 5s test at 512 × 288"
            try await controls.press(smaller ? small : "Make a 5s screen test draft")
            if !smaller { #expect(!controls.containsText(small)) }
        } else {
            let option = ShotFrame(shot: original, plan: plan).smallerScreenTest
            session.makeScreenTest(for: original.id, plan: plan, frame: smaller ? option?.choice : nil)
        }
        #expect(session.errorMessage == nil)
        try #require(session.flushShots())
        let saved = try ProductionProject.open(at: root)
        let current = try #require(saved.scenes.first)
        let draft = try #require(current.shots.last)
        #expect(draft.id == store.currentShotID && !before.contains { $0.id == draft.id })
        #expect(Array(current.shots.dropLast()) == before)
        #expect(try saved.edit(for: scene.id) == edit)
        #expect(try saved.plan(sceneID: scene.id, shot: original) == plan)
        let test = try saved.plan(sceneID: scene.id, shot: draft)
        #expect(test.recipe(for: draft) == .clip && test.duration(for: draft) == 5)
        #expect(test.source(for: .first) == .none && test.source(for: .last) == .none)
        #expect(test.routes == plan.routes && test.fixedSeed == plan.fixedSeed)
        #expect(test.h3BeatStarts == nil && test.controls["27.frozen_steps"] == nil)
        #expect(test.writtenShot == plan.shotText(for: original) && test.restyle == nil)
        let take = try await saved.freezeTake(scene: current, shot: draft, plan: test, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        let size = smaller ? ShotCanvas(width: 512, height: 288) : original.canvas
        #expect(draft.canvas == size && ShotFrame.resolution(for: take.request) == size)
        #expect(take.request.expectedFrameCount == ShotPlan.frameCount(seconds: 5))
        #expect(take.inputs.map(\.role) == ["refpack"])
        #expect(take.request.routes == plan.routes)
        #expect(session.compute.jobs.records.isEmpty && !session.busy)
        #expect(try saved.takes(sceneID: scene.id, shotID: draft.id).isEmpty)
        store.undo()
        #expect(store.currentScene?.shots == before)
    }

    @Test func structuredPromptPreservesWardrobeReplacementAndAutoBundlesMultipleRefPacks() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, scene, plan) = try wardrobe(in: root)
        let shot = scene.shots[0]
        let frozen = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        let beat = try #require(frozen.request.beats.first?.text)
        #expect(beat.contains("<Subject 1> wears the outfit in <Picture 2> and <Picture 3>."))
        #expect(!beat.contains("<Picture 4>"))
        let sections = try #require(frozen.request.controls["35.reference_sections"]?.stringValue)
        #expect(sections.contains("Grey-haired man in his fifties."))
        #expect(sections.contains("Heavy dark wool travelling cloak."))
        #expect(sections.contains("Stone vaulted hall with iron sconces."))
        #expect(frozen.inputs.map(\.role) == ["refpack"])
    }

    private func participant(
        _ name: String,
        role: ReferenceAssetRole,
        description: String,
        seedByte: UInt8,
        imageCount: Int = 1,
        project: inout ProductionProject
    ) throws -> ProductionAsset {
        var asset = project.newAsset(name: name, role: role)
        asset.description = description
        if role == .character { asset.adapterID = UUID() }
        try project.storeAsset(asset)
        _ = try writeTestRefPackBuild(
            in: project.directory, slug: asset.slug, name: asset.name, role: role,
            buildID: "v1", description: description, imageCount: imageCount, seedByte: seedByte
        )
        return asset
    }

    private func characterRoute(
        _ asset: ProductionAsset,
        method: ShotRoute.Method,
        project: ProductionProject
    ) throws -> ShotRoute {
        if method == .refpack {
            return ShotRoute(slug: asset.slug, method: .refpack, buildID: "v1")
        }
        let run = "keeper-run", checkpoint = "keeper.safetensors"
        let folder = project.directory.appendingPathComponent("results/" + run)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("adapter fixture".utf8).write(to: folder.appendingPathComponent(checkpoint))
        var history = ProjectTrainingRecord()
        history.runs = [TrainingRun(
            runID: run, trainer: "aitoolkit", datasetRepo: "fixture", datasetContainsVideo: false,
            paramsJSON: JSONValue.object(["base_model": .string(GPUWorkspace.h3BaseModel)]).pythonDumpsData(),
            volumeID: "fixture", startedAt: Date(), updatedAt: Date(), localFolder: folder.path, podSpendAtStart: 0
        )]
        try history.save(to: project.directory)
        return ShotRoute(slug: asset.slug, method: .adapter, runID: run, checkpoint: checkpoint)
    }
}
