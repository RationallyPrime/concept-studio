import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

/// Draft on an ordinary LTX pod, choose it, enlarge it once on a pod that has the Pixel adapter, reopen both.
@MainActor
extension CockpitComfyClientTests {
    private final class PlanBox {
        var plan: ShotPlan
        init(_ plan: ShotPlan) {
            self.plan = plan
        }
    }

    private struct Rented {
        let root: URL
        let project: ProductionProject
        let scene: PrevisScene
        let shot: Shot
        let studio: StudioSession
    }

    private static let ordinary = [
        LTXPixelUpscale.transformerFile, LTXPixelUpscale.encoderFile,
        LTXIngredientsRecipe.videoVAEFile, LTXIngredientsRecipe.audioVAEFile,
    ]

    private func rented() async throws -> Rented {
        let f = try await OperationFixture()
        var project = f.project
        var scene = try project.createScene(named: "Draft")
        scene.shots[0].setRenderModel(.ltx25)
        scene.shots[0].canvas = ShotCanvas(width: 512, height: 960)
        scene.shots[0].resize(frames: 121)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let saved = try #require(project.scenes.first { $0.id == scene.id })
        return try Rented(
            root: project.directory, project: project, scene: saved, shot: #require(saved.shots.first), studio: f.studio
        )
    }

    private func movie(_ name: String) throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/\(name).mp4"))
    }

    private func delivery(_ name: String) throws -> [CockpitComfyTestProtocol.Reply] {
        try [
            .init(#"{"prompt_id":"job1"}"#),
            .init("""
            {"job1":{"status":{"completed":true},"outputs":{"71":{"images":[
            {"filename":"take.mp4","subfolder":"ConceptStudio","type":"output"}]}}}}
            """),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: movie(name)),
        ]
    }

    private func render(_ id: UUID, _ r: Rented, _ wire: URLSession) async throws -> TakeRecord {
        let rental = r.studio.compute.rental
        let jobs = r.studio.compute.jobs
        let job = try #require(jobs.records.first { $0.id == id })
        try jobs.dispatch(id, podID: "exact123", ceiling: #require(job.budget), spend: 0)
        try await TakeRenderer(
            project: r.project, sceneID: r.scene.id, endpoint: #require(rental.readyURL), jobs: jobs, session: wire
        ).submit(
            r.project.take(sceneID: r.scene.id, shotID: r.shot.id, id: id), rental: rental, approve: {}
        )
        return try ProductionProject.open(at: r.root).take(sceneID: r.scene.id, shotID: r.shot.id, id: id)
    }

    private func deliverDraft(_ r: Rented) async throws -> TakeRecord {
        var plan = ShotPlan(writtenShot: "A traveller steps through the archway.")
        plan.controls[ShotPlan.megapixels.fieldID] = .double(512.0 * 960 / 1_000_000)
        let box = PlanBox(plan)
        let controls = ShotControls(content: LTXDraftSwitch(
            shot: r.shot, plan: Binding(get: { box.plan }, set: { box.plan = $0 })
        ))
        defer { controls.close() }
        try await controls.press("Draft")
        #expect(box.plan.ltxDraftOnly == true && !box.plan.supportsLTXQueue)
        let take = try await r.project.freezeTake(
            scene: r.scene, shot: r.shot, plan: box.plan, catalog: ContentCatalog.bundled(),
            adapterFolder: { _ in r.root }
        )
        #expect(take.isLTXSingleStageDraft && take.operationTitle == nil)
        // Nothing beyond an ordinary LTX pod is needed.
        let info = try Self.installed(for: take.request.graph, files: Self.ordinary)
        #expect(info["LTXICLoRALoaderModelOnly"] == nil)
        try r.studio.compute.jobs.enqueueTakes([take], sceneID: r.scene.id, in: r.project, budget: 5)
        let wire = try CockpitComfyTestProtocol.session(
            replies: [.init(JSONValue.object(info).pythonDumps())] + delivery("clip-121")
        )
        defer { wire.invalidateAndCancel() }
        let draft = try await render(take.id, r, wire)
        #expect(draft.completedMovie?.media?.width == 512 && draft.isPromotableLTXDraft)
        return draft
    }

    @Test func pixelSheetEnlargesTheChosenDraftOnceAndReopensBoth() async throws {
        let r = try await rented()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let draft = try await deliverDraft(r)
        try await r.project.commitChoice(
            r.project.prepareChoice(sceneID: r.scene.id, shotID: r.shot.id, takeID: draft.id)
        )
        let graph = try LTXPixelUpscale.graph(
            id: UUID(), sourceFilename: "a.mp4", prompt: "A", seed: 1, frames: 121,
            sourceSize: ShotCanvas(width: 512, height: 960), reusesOriginalAudio: true
        )

        // An ordinary LTX pod can draft but not enlarge.
        var lacking = try Self.installed(for: graph, files: Self.ordinary)
        lacking["LTXAddVideoICLoRAGuide"] = nil
        var wire = CockpitComfyTestProtocol.session(replies: [.init(JSONValue.object(lacking).pythonDumps())])
        let refused = ShotControls(content: LTXPixelSheet(
            session: r.studio, project: r.project, sceneID: r.scene.id, draft: draft, transport: wire
        ))
        try await refused.requireText("• LTXAddVideoICLoRAGuide")
        #expect(refused.containsText("• " + LTXPixelPromotion.adapterFile))
        #expect(!refused.isEnabled("Enlarge 1 take"))
        refused.close()
        wire.invalidateAndCancel()

        let nodes = try JSONValue.object(
            Self.installed(for: graph, files: Self.ordinary + [LTXPixelPromotion.adapterFile])
        ).pythonDumps()
        wire = try CockpitComfyTestProtocol.session(
            replies: [.init(nodes), .init(nodes), .init(nodes)] + delivery("clip-121-2x")
        )
        defer { wire.invalidateAndCancel() }
        let sheet = ShotControls(content: LTXPixelSheet(
            session: r.studio, project: r.project, sceneID: r.scene.id, draft: draft, transport: wire
        ))
        defer { sheet.close() }
        let quote = try #require(ProductionOperationQuote(rental: r.studio.compute.rental))
        try await sheet.requireText("This pod has every node and model file for Pixel 2×.")
        #expect(sheet.containsText("512 × 960 → 1024 × 1920") && sheet.containsText(quote.description))
        try await sheet.press("Enlarge 1 take")
        let jobs = r.studio.compute.jobs
        try #require(await eventually(within: 10) { jobs.records.count == 2 })
        let job = try #require(jobs.records.first { $0.id != draft.id })

        let large = try await render(job.id, r, wire)
        #expect(large.completedMovie?.media?.width == 1024 && large.completedMovie?.media?.height == 1920)
        #expect(large.pixelPromotion?.sourceDigest == draft.completedMovie?.digest && large.parentTakeID == draft.id)
        #expect(large.cost.operationQuote == quote && !large.canReuseSettings && large.retryAdvice != nil)
        // The pod reads the draft's exact bytes, and the scene still uses the draft.
        let digest = try #require(draft.completedMovie?.digest)
        #expect(H3CockpitGraph.Draft(large.request.graph).input("source", "file")
            == .string("conceptstudio/" + digest + ".mp4"))
        #expect(try r.project.edit(for: r.scene.id).chosenTakeByShot[r.shot.id] == draft.id.uuidString)
    }

    @Test func aDraftWithALastFrameIsBlockedBeforeRender() async throws {
        let r = try await rented()
        defer { try? FileManager.default.removeItem(at: r.root) }
        var plan = ShotPlan(writtenShot: "A traveller steps through the archway.")
        plan.ltxDraftOnly = true
        plan.setSource(.picture("last.png"), for: .last)
        #expect(plan.keyframeIssue(for: r.shot) == LTXClip.draftHasNoLast)
        plan.ltxDraftOnly = nil
        #expect(plan.keyframeIssue(for: r.shot) == LTXClip.lastNeedsFirst)
    }
}
