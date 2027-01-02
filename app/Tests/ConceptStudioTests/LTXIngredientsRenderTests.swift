import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

/// Serverless review for new takes. Retained pod jobs still need to finish and reopen.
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

    private func setup() async throws -> Setup {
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
        return Setup(root: root, studio: studio, f: f)
    }

    private func controls(_ s: Setup, _ box: PlanBox) -> ShotControls {
        ShotControls(content: LTXIngredientsSheet(
            session: s.studio, project: s.f.project, scene: s.f.scene, shot: s.f.shot,
            plan: Binding(get: { box.plan }, set: { box.plan = $0 })
        ))
    }

    @Test func existingManagedIngredientsJobStillRendersAndReopens() async throws {
        let s = try await setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let f = s.f
        let movie = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/clip-121.mp4")
        let wire = try CockpitComfyTestProtocol.session(replies: [
            .init("""
            {"sheet1":{"status":{"completed":true},"outputs":{"71":{"images":[
            {"filename":"take.mp4","subfolder":"ConceptStudio","type":"output"}]}}}}
            """),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(contentsOf: movie)),
        ])
        defer { wire.invalidateAndCancel() }
        let quote = ProductionOperationQuote(podID: "exact123", lease: UUID(), hourlyRate: 2, budget: 5)
        var take = try f.project.freezeLTXIngredientsTake(
            scene: f.scene, shot: f.shot, plan: f.plan, prompt: f.plan.ingredientsPrompt(
                for: f.shot,
                sheet: f.approved
            ),
            seed: 77
        )
        take.cost.operationQuote = quote
        let jobs = s.studio.compute.jobs
        try jobs.enqueueTakes([take], sceneID: f.scene.id, in: f.project, budget: quote.budget)
        let job = try #require(jobs.records.first)
        #expect(job.operationTitle == "Render with Ingredients" && job.budget == quote.budget)

        let queued = try f.project.take(sceneID: f.scene.id, shotID: f.shot.id, id: job.id)
        #expect(queued.cost.operationQuote == quote && queued.request.seed == 77)
        let endpoint = try #require(URL(string: "https://exact123-8188.proxy.runpod.net"))
        try jobs.dispatch(job.id, podID: quote.podID, ceiling: quote.budget, spend: 0)
        let sent = try jobs.recordSubmission(
            of: queued, as: "sheet1", at: endpoint, in: f.project, sceneID: f.scene.id
        )
        try await TakeRenderer(
            project: f.project, sceneID: f.scene.id, endpoint: endpoint, jobs: jobs, session: wire
        ).resume(sent)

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
        #expect(H3CockpitGraph.Draft(saved.request.graph).input("model", "unet_name")
            == .string(LTXIngredientsRecipe.Backbone.bf16.transformerFile))
        // Its settings can be used again, and say what the new shot still needs.
        let draft = try f.project.draft(from: saved, named: "Again", in: f.scene) { _ in s.root }
        #expect(draft.plan.ingredients == f.plan.ingredients)
        #expect(draft.missing.contains { $0.hasPrefix("Reference sheet:") })
    }

    @Test func ingredientsSheetOffersServerlessWithTheChosenBackbone() async throws {
        let s = try await setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let box = PlanBox(s.f.plan)
        for backbone in LTXIngredientsRecipe.Backbone.allCases {
            box.plan.ingredients?.backbone = backbone
            let sheet = controls(s, box)
            defer { sheet.close() }
            try await sheet.requireText("1. Traveller · Person · \(s.f.approved.panels[0].position)")
            #expect(sheet.containsText(backbone.note))
            #expect(sheet.isEnabled("Review Ingredients on RunPod…"))
            #expect(sheet.find("Open Compute", control: true) == nil)
            let take = try s.f.project.freezeLTXIngredientsTake(
                scene: s.f.scene, shot: s.f.shot, plan: box.plan,
                prompt: box.plan.ingredientsPrompt(for: s.f.shot, sheet: s.f.approved), seed: 77,
                backbone: backbone
            )
            #expect(take.ingredients?.backbone == backbone)
        }
    }

    @Test func ingredientsSheetRefusesADescriptionOfAnotherSheetBeforeServerlessReview() async throws {
        let s = try await setup()
        defer { try? FileManager.default.removeItem(at: s.root) }
        let box = PlanBox(s.f.plan)
        box.plan.ingredients?.sheetDigest = "an earlier sheet"
        let sheet = controls(s, box)
        defer { sheet.close() }
        try await sheet.requireText("The sheet has changed since you described it. Check the description.")
        #expect(!sheet.isEnabled("Review Ingredients on RunPod…"))
        try await sheet.press("Description still fits")
        #expect(box.plan.ingredients?.sheetDigest == s.f.approved.imageDigest)
        #expect(s.studio.compute.jobs.records.isEmpty)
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
