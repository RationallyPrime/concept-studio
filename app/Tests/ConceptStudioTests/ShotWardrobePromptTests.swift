import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
@Suite("Wardrobe in submitted production prompts")
struct ShotWardrobePromptTests {
    @Test(arguments: [ShotRoute.Method.reference, .adapter], [ShotRoute.Method.reference, .text])
    func submittedBeatBindsTheOutfitToItsWearer(
        characterMethod: ShotRoute.Method,
        outfitMethod: ShotRoute.Method
    ) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        let keeper = try participant("The Keeper", role: .character, project: &project)
        let cloak = try participant("Travelling cloak", role: .outfit, project: &project)
        let actor = try characterRoute(keeper, method: characterMethod, project: project)
        let description = "Dark wool with a silver clasp."
        let outfit = ShotRoute(
            slug: cloak.slug,
            method: outfitMethod,
            description: description,
            pictureID: cloak.pictures.first?.id
        )
        scene.shots[0].referenceAssetSlugs = [keeper.slug, cloak.slug]
        var plan = ShotPlan(writtenShot: "A door opens.", routes: [actor, outfit])
        plan.assignOutfit(cloak.slug, to: keeper.slug, assets: project.assets)
        let frozen = try await project
            .freezeTake(scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled()) { _ in root }

        let picture = characterMethod == .adapter ? "<Picture 1>" : "<Picture 2>"
        let wardrobe = outfitMethod == .reference
            ? "\(keeper.name) wears the outfit in \(picture)."
            : "\(keeper.name) wears \(cloak.name): \(description)"
        let beat = try #require(frozen.request.beats.first?.text)
        #expect(beat.contains(wardrobe))
        #expect(beat.contains("A door opens."))
        #expect(!beat.contains("Wardrobe follows"))
        if outfitMethod == .text {
            #expect(beat.components(separatedBy: description).count == 2)
        }
        let raw = try #require(frozen.request.controls["35.shots_json"]?.stringValue)
        #expect(try JSONValue(parsing: raw).arrayValue?.first?.objectValue?["text"]?.stringValue == beat)
        #expect(frozen.inputs.map(\.role) == [characterMethod == .adapter ? "adapter" : "reference"]
            + (outfitMethod == .reference ? ["reference"] : []))
    }

    @Test func versionThreeRetainsItsSubmittedWardrobeAndTextUntilTheOwnerAssignsAWearer() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        let keeper = try participant("The Keeper", role: .character, project: &project)
        let cloak = try participant("Travelling cloak", role: .outfit, project: &project)
        let hat = project.newAsset(name: "Hat", role: .outfit)
        try project.storeAsset(hat)
        scene.shots[0].referenceAssetSlugs = [keeper.slug, cloak.slug, hat.slug]
        let shot = scene.shots[0]
        let intro = "subject_definitions: <Subject 1> is the Keeper in <Picture 1>."
        let action = "Wardrobe follows the outfit in <Picture 2>. The Keeper waits."
        let legacyText = intro + "\n\ndetailed_description: " + action
        let folder = root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let actorPicture = try #require(keeper.pictures.first?.id)
        let outfitPicture = try #require(cloak.pictures.first?.id)
        let oldPlan = """
        {"version":3,"branches":["manualPrompts"],"controls":{},"routes":[
        {"slug":"\(keeper.slug)","method":"reference","description":"","strength":1,"pictureID":"\(actorPicture)"},
        {"slug":"\(cloak.slug)","method":"reference","description":"","strength":1,"pictureID":"\(outfitPicture)"},
        {"slug":"\(hat.slug)","method":"text","description":"A felt hat.","strength":1}],
        "writtenShot":"\(intro)\\n\\ndetailed_description: \(action)"}
        """
        try Data(oldPlan.utf8).write(to: folder.appendingPathComponent("plan.json"))
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        func submitted(_ plan: ShotPlan) async throws -> TakeRequest {
            try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
                throw CancellationError()
            }.request
        }

        let legacy = try await submitted(plan)
        let expected = "integrated_multimodal_description: A felt hat.\n" + action
        #expect(legacy.reviewedPrompt == legacyText)
        #expect(legacy.beats.map(\.text) == [expected])
        #expect(legacy.controls["35.reference_sections"]?.stringValue ==
            intro + "\n<Picture 1> depicts \(keeper.slug).\n<Picture 2> depicts \(cloak.slug).")

        plan.assignOutfit(cloak.slug, to: keeper.slug, assets: project.assets)
        let assigned = try await submitted(plan)
        let text = try #require(assigned.beats.first?.text)
        #expect(text.contains("<Subject 1> wears the outfit in <Picture 2>."))
        #expect(!text.contains("Wardrobe follows"))
        #expect(text.contains("A felt hat."))
        #expect(text.contains("The Keeper waits."))

        plan.assignOutfit(nil, to: keeper.slug, assets: project.assets)
        let cleared = try await submitted(plan)
        #expect(cleared.beats == legacy.beats)
        #expect(cleared.controls["35.reference_sections"] == legacy.controls["35.reference_sections"])
    }

    @Test func wornRefPackUsesOnlyTheOutfitGroupAndARefModUsesTheOutfitName() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Hall")
        let shot = scene.shots[0]
        let keeper = try participant("The Keeper", role: .character, project: &project)
        let cloak = try participant("Travelling cloak", role: .outfit, project: &project)
        let library = ReferenceAssetCatalog.folder(inProject: root)
        let folder = library.appendingPathComponent("bundles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pack = folder.appendingPathComponent("keeper.references.safetensors")
        let metadata = """
        {"format":"bexplains.references","name":"keeper","references":{"target":"h3_video","groups":[
          {"name":"Hall","role":"location","role_id":1,"entries":[{"kind":"image"}]},
          {"name":"Cloak","role":"outfit","role_id":1,"entries":[{"kind":"image"},{"kind":"image"}]}]}}
        """
        let tensor = SafetensorsTensor(dtype: "U8", shape: [1], data: Data([1]))
        try SafetensorsFile(metadata: ["bexplains_references": metadata], tensors: ["image": tensor])
            .serialized().write(to: pack)
        let route = try ShotRoute(
            slug: cloak.slug,
            method: .reference,
            setPath: ComputeJobRequest.relative(pack, within: root)
        )
        var plan = ShotPlan(
            writtenShot: "The door opens.",
            routes: [route, ShotRoute(slug: keeper.slug, description: "A grey-haired man.")]
        )
        plan.assignOutfit(cloak.slug, to: keeper.slug, assets: project.assets)
        func submitted(_ plan: ShotPlan) async throws -> String {
            let record = try await project
                .freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
                    throw CancellationError()
                }
            return try #require(record.request.beats.first?.text)
        }
        let packed = try await submitted(plan)
        #expect(packed.contains("The Keeper wears the outfit in <Picture 2> and <Picture 3>."))
        #expect(!packed.contains("<Picture 1>"))

        let build = library.appendingPathComponent(cloak.slug).appendingPathComponent("woven")
        try FileManager.default.createDirectory(at: build, withIntermediateDirectories: true)
        let file = build.appendingPathComponent("cloak.safetensors")
        try Data("coat".utf8).write(to: file)
        let receipt = try ShotsMedia.ReferenceAssetReceipt(
            slug: cloak.slug,
            name: cloak.name,
            role: .outfit,
            artifacts: [
                .init(kind: .refmod, path: file.lastPathComponent, sha256: RunArtifacts.sha256(of: file)),
            ]
        )
        try JSONEncoder().encode(receipt).write(to: build.appendingPathComponent("receipt.json"))
        plan.routes[0].setPath = nil
        plan.routes[0].buildID = "woven"
        let patched = try await submitted(plan)
        #expect(patched.contains("The Keeper wears Travelling cloak."))
        #expect(!patched.contains("<Picture"))
    }

    private func participant(
        _ name: String,
        role: ReferenceAssetRole,
        project: inout ProductionProject
    ) throws -> ProductionAsset {
        var asset = project.newAsset(name: name, role: role)
        let file = asset.slug + ".png"
        try Data(name.utf8).write(to: project.directory.appendingPathComponent(file))
        asset.pictures = [ProductionPicture(id: UUID(), name: name, original: file, approvedCut: file)]
        if role == .character { asset.adapterID = UUID() }
        try project.storeAsset(asset)
        return asset
    }

    private func characterRoute(
        _ asset: ProductionAsset,
        method: ShotRoute.Method,
        project: ProductionProject
    ) throws -> ShotRoute {
        if method == .reference {
            return ShotRoute(slug: asset.slug, method: method, pictureID: asset.pictures.first?.id)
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
        return ShotRoute(slug: asset.slug, method: method, runID: run, checkpoint: checkpoint)
    }
}
