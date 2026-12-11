import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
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

    @Test func structuredPromptPreservesWardrobeReplacementAndAutoBundlesMultipleRefPacks() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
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
        let shot = scene.shots[0]
        var plan = ShotPlan(
            writtenShot: "The Keeper waits by the door.",
            routes: [
                ShotRoute(slug: keeper.slug, method: .refpack, buildID: "v1"),
                ShotRoute(slug: cloak.slug, method: .refpack, buildID: "v1"),
                ShotRoute(slug: hall.slug, method: .refpack, buildID: "v1"),
            ]
        )
        plan.assignOutfit(cloak.slug, to: keeper.slug, assets: project.assets)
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
