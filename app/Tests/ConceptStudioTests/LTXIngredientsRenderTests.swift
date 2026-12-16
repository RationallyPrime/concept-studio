import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

/// The director's route: approved sheet, review, one quoted take on the rented pod, reopen.
@MainActor
extension CockpitComfyClientTests {
    private struct Setup {
        let root: URL
        let studio: StudioSession
        let f: LTXClipTests.ApprovedIngredientsFixture
    }

    private final class PlanBox {
        var plan: ShotPlan
        init(_ plan: ShotPlan) {
            self.plan = plan
        }
    }

    private func setup(rented: Bool = true) async throws -> Setup {
        let root = temporaryTestDirectory("ingredients-render")
        var f = try LTXClipTests().makeApprovedIngredientsFixture(
            at: root, canvas: ShotCanvas(width: 512, height: 960)
        )
        f.plan.fixedSeed = 77
        f.plan.ingredients = .init(
            sheetDigest: f.approved.imageDigest, description: "The traveller is on top, the lantern below."
        )
        let (preferences, _) = try temporaryPreferences()
        let studio = makeTestSession(preferences: preferences)
        let rental = CockpitPodRentalTests.model(preferences, wire: CockpitRentalWire())
        studio.compute.rental = rental
        studio.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        studio.compute.jobs.resolveBookmark = { _ in root }
        studio.compute.jobs.permitsDispatch = { id, external in id == "exact123" && external == nil }
        studio.compute.jobs.ready = {}
        await rental.refreshOffers()
        if rented { try await rental.rent(rental.quote(#require(rental.inventory?.offers.first))) }
        return Setup(root: root, studio: studio, f: f)
    }

    private func inventory(_ f: LTXClipTests.ApprovedIngredientsFixture, files: [String]) throws -> JSONObject {
        try Self.installed(for: LTXIngredients.graph(
            id: UUID(), sheetFilename: "sheet.png",
            prompt: .init(sheetDescription: "A sheet.", actionPrompt: "A shot."), seed: 1, frames: 121, canvas: f.canvas
        ), files: files)
    }

    /// What ComfyUI would list on a pod with this workflow's nodes and only these model files.
    static func installed(for graph: JSONObject, files: [String]) throws -> JSONObject {
        var info: JSONObject = [:]
        for (_, entry) in graph.pairs {
            let node = try #require(entry.objectValue)
            let kind = try #require(node["class_type"]?.stringValue)
            var fields: JSONObject = [:]
            for (name, value) in try #require(node["inputs"]?.objectValue).pairs where !name.contains(".") {
                let isFile = value.stringValue?.hasSuffix(".safetensors") == true
                fields[name] = .array([isFile ? .array(files.map(JSONValue.string)) : .string("STRING")])
            }
            if kind == "SaveVideo" {
                fields["format"] = try JSONValue(parsing: """
                ["COMFY_DYNAMICCOMBO_V3",{"options":[{"key":"mp4","inputs":{"required":{"codec":[["auto"]]}}}]}]
                """)
            }
            info[kind] = .object(["input": .object(["required": .object(fields)])])
        }
        return info
    }

    private func files(_ backbone: LTXIngredientsRecipe.Backbone, adapter: Bool = true) -> [String] {
        [
            backbone.transformerFile,
            backbone.encoderFile,
            LTXIngredientsRecipe.videoVAEFile,
            LTXIngredientsRecipe.audioVAEFile,
        ] + (adapter ? [LTXIngredientsRecipe.adapterFile] : [])
    }

    private func controls(_ s: Setup, _ box: PlanBox, _ wire: URLSession) -> ShotControls {
        ShotControls(content: LTXIngredientsSheet(
            session: s.studio, project: s.f.project, scene: s.f.scene, shot: s.f.shot,
            plan: Binding(get: { box.plan }, set: { box.plan = $0 }), takes: [], unrentedPrice: "Not rented",
            transport: wire
        ))
    }

    @Test func ingredientsSheetQueuesOneQuotedTakeThatRendersAndReopens() async throws {
        let s = try await setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let f = s.f
        let nodes = try JSONValue.object(inventory(f, files: files(.bf16))).pythonDumps()
        let movie = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/clip-121.mp4")
        let wire = try CockpitComfyTestProtocol.session(replies: [
            .init(nodes), .init(nodes), .init(nodes),
            .init(#"{"name":"\#(f.approved.imageDigest).png","subfolder":"","type":"input"}"#),
            .init(#"{"prompt_id":"sheet1"}"#),
            .init("""
            {"sheet1":{"status":{"completed":true},"outputs":{"71":{"images":[
            {"filename":"take.mp4","subfolder":"ConceptStudio","type":"output"}]}}}}
            """),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(contentsOf: movie)),
        ])
        defer { wire.invalidateAndCancel() }
        let quote = try #require(ProductionOperationQuote(rental: s.studio.compute.rental))
        let sheet = controls(s, PlanBox(f.plan), wire)
        defer { sheet.close() }
        try await sheet.requireText("This pod has every node and model file for Ingredients with the BF16 files.")
        #expect(sheet.containsText("1. Traveller · Person · \(f.approved.panels[0].position)"))
        #expect(sheet.containsText(quote.description))
        try await sheet.press("Render 1 take")
        let jobs = s.studio.compute.jobs
        try #require(await eventually(within: 10) { jobs.records.count == 1 })
        let job = try #require(jobs.records.first)
        #expect(job.operationTitle == "Render with Ingredients" && job.budget == quote.budget)

        let queued = try f.project.take(sceneID: f.scene.id, shotID: f.shot.id, id: job.id)
        #expect(queued.cost.operationQuote == quote && queued.request.seed == 77)
        let rental = s.studio.compute.rental
        try jobs.dispatch(job.id, podID: quote.podID, ceiling: quote.budget, spend: 0)
        try await TakeRenderer(
            project: f.project, sceneID: f.scene.id, endpoint: #require(rental.readyURL), jobs: jobs, session: wire
        ).submit(queued, rental: rental, approve: {})

        let saved = try ProductionProject.open(at: s.root).take(
            sceneID: f.scene.id, shotID: f.shot.id, id: job.id
        )
        #expect(saved.completedMovie?.media?.frameCount == 121)
        #expect(saved.ingredients?.sheetDigest == f.approved.imageDigest)
        #expect(saved.ingredients?.panels.map(\.title) == ["Traveller", "Lantern"])
        #expect(saved.request.reviewedPrompt == """
        Reference sheet: The traveller is on top, the lantern below.
        Generated video: The traveller steps into the archway carrying the lantern.
        """)
        let sent = H3CockpitGraph.Draft(saved.request.graph)
        #expect(sent.input("portrait", "image") == .string(f.approved.imageDigest + ".png"))
        #expect(sent.input("model", "unet_name") == .string(LTXIngredientsRecipe.Backbone.bf16.transformerFile))
        let posts = CockpitComfyTestProtocol.script.withLock { $0.requests.filter { $0.httpMethod == "POST" } }
        #expect(posts.map { $0.url?.lastPathComponent } == ["image", "prompt"])
        // Its settings can be used again, and say what the new shot still needs.
        let draft = try f.project.draft(from: saved, named: "Again", in: f.scene) { _ in s.root }
        #expect(draft.plan.ingredients == f.plan.ingredients)
        #expect(draft.missing.contains { $0.hasPrefix("Reference sheet:") })
    }

    /// An ordinary LTX pod has the INT8 files. It is named as such, and never stands in for BF16 by itself.
    @Test func ingredientsSheetNamesWhatThePodLacksAndWaitsForTheDirectorToChooseINT8() async throws {
        let s = try await setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let box = PlanBox(s.f.plan)
        let bare = try JSONValue.object(inventory(s.f, files: files(.int8, adapter: false))).pythonDumps()
        var wire = CockpitComfyTestProtocol.session(replies: [.init(bare)])
        let first = controls(s, box, wire)
        for file in [
            LTXIngredientsRecipe.Backbone.bf16.transformerFile, LTXIngredientsRecipe.Backbone.bf16.encoderFile,
            LTXIngredientsRecipe.adapterFile,
        ] {
            try await first.requireText("• " + file)
        }
        #expect(!first.isEnabled("Render 1 take"))
        first.close()
        wire.invalidateAndCancel()

        let ready = try inventory(s.f, files: files(.int8))
        #expect(LTXIngredients.missing(in: ready, for: .int8).isEmpty)
        box.plan.ingredients?.backbone = .int8
        let nodes = JSONValue.object(ready).pythonDumps()
        wire = CockpitComfyTestProtocol.session(replies: [.init(nodes), .init(nodes)])
        defer { wire.invalidateAndCancel() }
        let second = controls(s, box, wire)
        defer { second.close() }
        try await second.requireText("This pod has every node and model file for Ingredients with the INT8 files.")
        try await second.press("Render 1 take")
        try #require(await eventually(within: 10) { s.studio.compute.jobs.records.count == 1 })
        let take = try #require(s.f.project.takes(sceneID: s.f.scene.id, shotID: s.f.shot.id).first)
        #expect(take.ingredients?.backbone == .int8 && take.displayRecipe == "LTX Ingredients · INT8")
        #expect(H3CockpitGraph.Draft(take.request.graph).input("encoder", "clip_name")
            == .string(LTXIngredientsRecipe.Backbone.int8.encoderFile))
        // The same take is refused by a pod that has only the other files.
        let other = try inventory(s.f, files: files(.bf16))
        #expect(throws: StudioError.self) { try ProductionGraphCapabilities.validate(take, info: other) }
    }

    @Test func ingredientsSheetRefusesADescriptionOfAnotherSheetAndNeedsARentedPod() async throws {
        let s = try await setup(rented: false)
        defer { try? FileManager.default.removeItem(at: s.root) }
        let box = PlanBox(s.f.plan)
        box.plan.ingredients?.sheetDigest = "an earlier sheet"
        let wire = CockpitComfyTestProtocol.session(replies: [])
        defer { wire.invalidateAndCancel() }
        let sheet = controls(s, box, wire)
        defer { sheet.close() }
        try await sheet.requireText("The sheet has changed since you described it. Check the description.")
        #expect(sheet.find("Open Compute", control: true) != nil)
        #expect(sheet.find("Render 1 take", control: true) == nil)
        try await sheet.press("Description still fits")
        #expect(box.plan.ingredients?.sheetDigest == s.f.approved.imageDigest)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.isEmpty })
    }
}

extension LTXClipTests {
    /// LTX renders a 960 × 544 shot at 960 × 576. The sheet has to be that size or no approval is ever accepted.
    @Test func aSheetTakesTheSizeLTXWillRender() throws {
        let root = temporaryTestDirectory("ingredients-size")
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try makeApprovedIngredientsFixture(
            at: root, canvas: ShotCanvas(width: 960, height: 544), sizedByShot: true
        )
        let rendered = try ShotFrame(shot: f.shot, plan: f.plan).resolution()
        #expect(rendered != f.shot.canvas)
        let approved = try f.project.ingredientsSheet(scene: f.scene, shot: f.shot, plan: f.plan)
        #expect(approved.pixelWidth == rendered.width && approved.pixelHeight == rendered.height)
    }
}
