import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import PrevisCore
import ShotsMedia
import Testing

extension LTXClipTests {
    @Test func ingredientsFreezes121FrameSheetInspectsReachableICGraphAndPreservesDigestAcrossReopen() async throws {
        let root = temporaryTestDirectory("f08-ingredients-freeze")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try makeApprovedIngredientsFixture(at: root)
        let prompt = LTXIngredients.TwoPartPrompt(
            sheetDescription: "The traveller is at left, the lantern at right.",
            actionPrompt: "The traveller steps into the archway carrying the lantern."
        )

        let take = try setup.project.freezeLTXIngredientsTake(
            scene: setup.scene, shot: setup.shot, plan: setup.plan, prompt: prompt, seed: 42
        )
        let recipe = try #require(take.ingredients)
        #expect(recipe.sheetID == setup.approved.id)
        #expect(recipe.sheetDigest == setup.approved.imageDigest)
        #expect(recipe.sheetWidth == setup.canvas.width && recipe.sheetHeight == setup.canvas.height)
        #expect(recipe.panels == setup.approved.panels)
        #expect(take.appearances?.map(\.slug) == setup.project.assets.map(\.slug))
        // The take was made from the sheet, so an asset only the shot lists is not part of it.
        let person = setup.approved.panels.filter { $0.role == .character }
        #expect(setup.project.appearances(in: person).map(\.title) == ["Traveller"])
        #expect(recipe.referenceFrames == 121)
        #expect(recipe.adapterRepo == LTXIngredientsRecipe.adapterRepo)
        #expect(recipe.adapterRevision == LTXIngredientsRecipe.adapterRevision)
        #expect(recipe.adapterFile == "ltx-2.5-22b-ic-lora-ingredients-0.9.safetensors")
        #expect(recipe.baseTransformerFile == "ltx-2.5-22b-distilled-transformer-bf16.safetensors")
        #expect(recipe.encoderFile == "gemma4-12b-with-proj-ltx-2.5-bf16.safetensors")
        #expect(take.displayRecipe == "LTX Ingredients · BF16")
        #expect(take.request.reviewedPrompt == prompt.combinedText)
        #expect(throws: StudioError.self) { _ = try take.serverlessVariant }
        await MainActor.run {
            let queue = ComputeJobList()
            #expect(throws: StudioError.self) {
                try queue.enqueueTakes([take], sceneID: setup.scene.id, in: setup.project, budget: 5.0)
            }
            #expect(queue.records.isEmpty)
        }

        // Inspect reachable reference encoding, 121-frame repeat, pinned 2.5 adapter, BF16 backbone, prompt, and
        // output.
        let graph = H3CockpitGraph.Draft(take.request.graph)
        #expect(graph.input("model", "unet_name") == .string(LTXIngredientsRecipe.Backbone.bf16.transformerFile))
        #expect(graph.input("encoder", "clip_name") == .string(LTXIngredientsRecipe.Backbone.bf16.encoderFile))
        #expect(take.request.graph["ic"]?.objectValue?["class_type"] == .string("LTXICLoRALoaderModelOnly"))
        #expect(graph.input("ic", "lora_name") == .string(LTXIngredientsRecipe.adapterFile))
        #expect(take.request.graph["sheetRepeat"]?.objectValue?["class_type"] == .string("RepeatImageBatch"))
        #expect(graph.input("sheetRepeat", "amount") == .int(121))
        #expect(graph.input("sheetRepeat", "image") == .array([.string("portrait"), .int(0)]))
        #expect(take.request.graph["baseReference"]?.objectValue?["class_type"] == .string("LTXAddVideoICLoRAGuide"))
        #expect(graph.input("baseReference", "image") == .array([.string("sheetRepeat"), .int(0)]))
        #expect(graph.input("baseReference", "frame_idx") == .int(0))
        #expect(graph.input("baseReference", "latent_downscale_factor") == .double(1.0))
        #expect(graph.input("av", "video_latent") == .array([.string("baseReference"), .int(2)]))
        #expect(graph.input("decodeVideo", "samples") == .array([.string("baseTrim"), .int(2)]))
        #expect(graph.input("prompt", "text") == .string(prompt.combinedText))
        #expect(graph.input("video", "width") == .int(setup.canvas.width))
        #expect(graph.input("video", "height") == .int(setup.canvas.height))
        #expect(graph.input("video", "length") == .int(121) && graph.input("audio", "frames_number") == .int(121))
        #expect(graph.input("movie", "fps") == .int(24))

        // Persist and reopen: sheet digest, panel order, and frozen retained input stay identical.
        _ = try setup.project.publishNewTake(take, sceneID: setup.scene.id)
        let reopenedProject = try ProductionProject.open(at: root)
        let reopenedTake = try reopenedProject.take(sceneID: setup.scene.id, shotID: setup.shot.id, id: take.id)
        #expect(reopenedTake.ingredients?.sheetDigest == setup.approved.imageDigest)
        #expect(reopenedTake.ingredients?.panels.map(\.title) == ["Traveller", "Lantern"])
        #expect(reopenedTake.inputs.first?.digest == setup.approved.imageDigest)
        #expect(reopenedTake.inputs.first?.socket == .init(node: "portrait", input: "image"))

        // Baseline LTX graph remains available untouched alongside Ingredients.
        let baseline = try LTXClip.graph(
            id: UUID(), prompt: "The traveller steps into the archway.", seed: 42,
            frames: 121, canvas: setup.canvas, inputs: []
        )
        #expect(baseline["ic"] == nil && baseline["baseReference"] == nil && baseline["upscale"] != nil)
    }

    @Test func ingredientsRefuses23WeightsSub121FramesModelOnlyLoRAStaleSheetsAndAbsentICNodes() throws {
        let root = temporaryTestDirectory("f08-ingredients-guards")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try makeApprovedIngredientsFixture(at: root)
        let prompt = LTXIngredients.TwoPartPrompt(
            sheetDescription: "The traveller is at left, the lantern at right.",
            actionPrompt: "The traveller steps into the archway carrying the lantern."
        )

        // 1. Explicit 2.3 weight filename refusal (some upstream 2.5 examples name 2.3 weights).
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: setup.shot, plan: setup.plan, prompt: prompt, seed: 42,
                adapterFile: "ltx-2.3-22b-ic-lora-ingredients-0.9.safetensors"
            )
        }

        // 2. Validated minimum 121-frame reference rule rejects 49-frame shots.
        var shortShot = setup.shot
        shortShot.frameCount = 49
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: shortShot, plan: setup.plan, prompt: prompt, seed: 42
            )
        }

        // 3. A model-only LoRA load without reachable IC reference encoding cannot count as success.
        let modelOnlyGraph = try LTXClip.graph(
            id: UUID(), prompt: prompt.combinedText, seed: 42, frames: 121, canvas: setup.canvas,
            inputs: [TakeInput(
                role: "adapter", slot: "ingredients", strength: 1.0,
                socket: .init(node: "adapter0", input: "lora_name"),
                digest: "fixture", retainedPath: LTXIngredientsRecipe.adapterFile
            )]
        )
        #expect(throws: StudioError.self) { try LTXIngredients.validateReachableGraph(modelOnlyGraph, backbone: .bf16) }

        // 3b. Swapping in INT8 weights under a take approved with BF16 is rejected.
        let frozenForSub = try setup.project.freezeLTXIngredientsTake(
            scene: setup.scene, shot: setup.shot, plan: setup.plan, prompt: prompt, seed: 42
        )
        var substitutedGraph = H3CockpitGraph.Draft(frozenForSub.request.graph)
        substitutedGraph.set("model", "unet_name", .string(LTXIngredientsRecipe.Backbone.int8.transformerFile))
        #expect(throws: StudioError.self) {
            try LTXIngredients.validateReachableGraph(substitutedGraph.nodes, backbone: .bf16)
        }

        // 4. Absent IC node on pod fails preflight before upload.
        let validTake = try setup.project.freezeLTXIngredientsTake(
            scene: setup.scene, shot: setup.shot, plan: setup.plan, prompt: prompt, seed: 42
        )
        let missingICInfo: JSONObject = [
            "LTXICLoRALoaderModelOnly": .object(["input": .object(["required": .object([:])])]),
            "RepeatImageBatch": .object(["input": .object(["required": .object([:])])]),
            // Intentionally omitting LTXAddVideoICLoRAGuide and LTXVCropGuides.
        ]
        #expect(throws: StudioError.self) { try ProductionGraphCapabilities.validate(validTake, info: missingICInfo) }

        // 5. Stale approval (source image modified on disk) fails before upload.
        let panelSource = try #require(setup.approved.panels.first?.sourcePath)
        let sourceURL = root.appendingPathComponent(panelSource)
        try makeSolidPNG(red: 20, green: 200, blue: 40, width: 64, height: 64).write(to: sourceURL)
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: setup.shot, plan: setup.plan, prompt: prompt, seed: 42
            )
        }

        // 6. Missing approved sheet on a fresh shot fails cleanly.
        let emptyRoot = temporaryTestDirectory("f08-no-sheet")
        defer { try? FileManager.default.removeItem(at: emptyRoot) }
        var emptyProject = try ProductionProject.create(at: emptyRoot)
        try emptyProject.saveDefaultRenderModel(.ltx25)
        let emptyScene = try emptyProject.createScene(named: "No Sheet")
        let emptyShot = try #require(emptyScene.shots.first)
        #expect(throws: StudioError.self) {
            _ = try emptyProject.freezeLTXIngredientsTake(
                scene: emptyScene, shot: emptyShot, plan: ShotPlan(), prompt: prompt, seed: 42
            )
        }
    }

    @Test func freezeRejectsIncompatibleKeysDraftAdaptersAndSceneMismatchBeforeRetainingSheet() throws {
        let root = temporaryTestDirectory("f08-incompatible-plan")
        defer { try? FileManager.default.removeItem(at: root) }
        let setup = try makeApprovedIngredientsFixture(at: root)
        let prompt = LTXIngredients.TwoPartPrompt(
            sheetDescription: "Left panel shows the traveller; right panel shows the brass lantern.",
            actionPrompt: "The traveller steps into the archway carrying the lantern."
        )
        let inputsDir = root.appendingPathComponent("inputs")
        let initialEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: inputsDir.path)) ?? [])
        func assertNoRetainedSheet() {
            let entries = Set((try? FileManager.default.contentsOfDirectory(atPath: inputsDir.path)) ?? [])
            #expect(entries == initialEntries)
        }

        // 1. First or last keyframe source rejected before retaining.
        var withFirst = setup.plan
        withFirst.setSource(.blockout, for: .first)
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: setup.shot, plan: withFirst, prompt: prompt, seed: 7
            )
        }
        assertNoRetainedSheet()

        var withLast = setup.plan
        withLast.setSource(.blockout, for: .last)
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: setup.shot, plan: withLast, prompt: prompt, seed: 7
            )
        }
        assertNoRetainedSheet()

        // 2. Single-stage draft flag rejected before retaining.
        var draftPlan = setup.plan
        draftPlan.ltxDraftOnly = true
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: setup.shot, plan: draftPlan, prompt: prompt, seed: 7
            )
        }
        assertNoRetainedSheet()

        // 3. Identity adapter route rejected before retaining.
        var adapterPlan = setup.plan
        adapterPlan.routes[0] = ShotRoute(
            slug: adapterPlan.routes[0].slug, method: .adapter, strength: 0.9, importedAdapterID: UUID()
        )
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: setup.shot, plan: adapterPlan, prompt: prompt, seed: 7
            )
        }
        assertNoRetainedSheet()

        // 4. Negative seed and foreign scene membership rejected before retaining.
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: setup.scene, shot: setup.shot, plan: setup.plan, prompt: prompt, seed: -1
            )
        }
        var foreignScene = setup.scene
        foreignScene.shots = []
        #expect(throws: StudioError.self) {
            _ = try setup.project.freezeLTXIngredientsTake(
                scene: foreignScene, shot: setup.shot, plan: setup.plan, prompt: prompt, seed: 7
            )
        }
        assertNoRetainedSheet()
    }

    struct ApprovedIngredientsFixture {
        var project: ProductionProject
        let scene: PrevisScene
        let shot: Shot
        var plan: ShotPlan
        let canvas: ShotCanvas
        let approved: ShotReferenceSheet.Approved
    }

    /// The editor leaves the sheet's size to the shot. `sizedByShot` does the same.
    func makeApprovedIngredientsFixture(
        at root: URL, canvas: ShotCanvas = ShotCanvas(width: 768, height: 448), sizedByShot: Bool = false
    ) throws -> ApprovedIngredientsFixture {
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        var scene = try project.createScene(named: "Lanternfall")
        scene.shots[0].canvas = canvas
        scene.shots[0].frameCount = 121
        scene.shots[0].setRenderModel(.ltx25)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)
        let shot = try #require(project.scenes.first?.shots.first)

        var traveller = project.newAsset(name: "Traveller", role: .character)
        let travellerRel = "assets/\(traveller.slug)/hero-cut.png"
        let travellerURL = root.appendingPathComponent(travellerRel)
        try FileManager.default.createDirectory(
            at: travellerURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try makeSolidPNG(red: 210, green: 60, blue: 40, width: 64, height: 64).write(to: travellerURL)
        let travellerPic = ProductionPicture(
            id: UUID(), name: "hero.png", original: travellerRel, approvedCut: travellerRel
        )
        traveller.pictures = [travellerPic]
        try project.storeAsset(traveller)

        var lantern = project.newAsset(name: "Lantern", role: .item)
        let lanternRel = "assets/\(lantern.slug)/lantern-cut.png"
        let lanternURL = root.appendingPathComponent(lanternRel)
        try FileManager.default.createDirectory(
            at: lanternURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try makeSolidPNG(red: 230, green: 185, blue: 45, width: 64, height: 64).write(to: lanternURL)
        let lanternPic = ProductionPicture(
            id: UUID(), name: "lantern.png", original: lanternRel, approvedCut: lanternRel
        )
        lantern.pictures = [lanternPic]
        try project.storeAsset(lantern)

        var plan = ShotPlan(writtenShot: "The traveller steps into the archway carrying the lantern.")
        plan.controls[ShotPlan.megapixels.fieldID] = .double(Double(canvas.width * canvas.height) / 1_000_000)
        plan.routes = [
            project.defaultRoute(for: traveller.slug, model: .ltx25),
            project.defaultRoute(for: lantern.slug, model: .ltx25),
        ]
        let draft = ShotReferenceSheet.Draft(
            panels: [
                .init(
                    source: .assetPicture(assetSlug: traveller.slug, pictureID: travellerPic.id),
                    priority: .priority
                ),
                .init(source: .assetPicture(assetSlug: lantern.slug, pictureID: lanternPic.id), priority: .supporting),
            ],
            canvasWidth: sizedByShot ? nil : canvas.width,
            canvasHeight: sizedByShot ? nil : canvas.height
        )
        let sheet = try project.approveReferenceSheet(scene: scene, shot: shot, plan: plan, draft: draft)
        let approved = try #require(sheet.approved)
        return ApprovedIngredientsFixture(
            project: project, scene: scene, shot: shot, plan: plan, canvas: canvas, approved: approved
        )
    }

    func makeSolidPNG(red: UInt8, green: UInt8, blue: UInt8, width: Int, height: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for offset in stride(from: 0, to: bytes.count, by: 4) {
            bytes[offset] = red; bytes[offset + 1] = green; bytes[offset + 2] = blue; bytes[offset + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw StudioError.message("Could not create test PNG.")
        }
        return try MediaEditor.png(image)
    }
}
