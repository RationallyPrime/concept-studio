import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

/// Previously queued drafts and promotions can still be delivered. New requests go through serverless review.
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
            .init("""
            {"job1":{"status":{"completed":true},"outputs":{"71":{"images":[
            {"filename":"take.mp4","subfolder":"ConceptStudio","type":"output"}]}}}}
            """),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: movie(name)),
        ]
    }

    private func render(_ id: UUID, _ r: Rented, _ wire: URLSession) async throws -> TakeRecord {
        let jobs = r.studio.compute.jobs
        let job = try #require(jobs.records.first { $0.id == id })
        let endpoint = try #require(URL(string: "https://exact123-8188.proxy.runpod.net"))
        try jobs.dispatch(id, podID: "exact123", ceiling: #require(job.budget), spend: 0)
        let take = try jobs.recordSubmission(
            of: r.project.take(sceneID: r.scene.id, shotID: r.shot.id, id: id), as: "job1", at: endpoint,
            in: r.project, sceneID: r.scene.id
        )
        try await TakeRenderer(
            project: r.project, sceneID: r.scene.id, endpoint: endpoint, jobs: jobs, session: wire
        ).resume(take)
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
        #expect(box.plan.ltxDraftOnly == true && box.plan.supportsLTXQueue)
        let take = try await r.project.freezeTake(
            scene: r.scene, shot: r.shot, plan: box.plan, catalog: ContentCatalog.bundled(),
            adapterFolder: { _ in r.root }
        )
        #expect(take.isLTXSingleStageDraft && take.operationTitle == nil)
        #expect(!take.request.graph.pairs.contains {
            $0.value.objectValue?["class_type"]?.stringValue == "LTXICLoRALoaderModelOnly"
        })
        try r.studio.compute.jobs.enqueueTakes([take], sceneID: r.scene.id, in: r.project, budget: 5)
        let wire = try CockpitComfyTestProtocol.session(replies: delivery("clip-121"))
        defer { wire.invalidateAndCancel() }
        let draft = try await render(take.id, r, wire)
        #expect(draft.completedMovie?.media?.width == 512 && draft.isPromotableLTXDraft)
        return draft
    }

    @Test func existingManagedPixelJobReopensBothAndNewEnlargementsOfferServerless() async throws {
        let r = try await rented()
        defer { try? FileManager.default.removeItem(at: r.root) }
        let draft = try await deliverDraft(r)
        try await r.project.commitChoice(
            r.project.prepareChoice(sceneID: r.scene.id, shotID: r.shot.id, takeID: draft.id)
        )
        let sheet = ShotControls(content: LTXPixelSheet(
            session: r.studio, project: r.project, sceneID: r.scene.id, draft: draft
        ))
        defer { sheet.close() }
        try await sheet.requireText("512 × 960 → 1024 × 1920")
        #expect(sheet.find("Review Pixel 2× on RunPod…", control: true) != nil)
        #expect(sheet.find("Enlarge 1 take", control: true) == nil)
        let wire = try CockpitComfyTestProtocol.session(replies: delivery("clip-121-2x"))
        defer { wire.invalidateAndCancel() }
        let quote = ProductionOperationQuote(podID: "exact123", lease: UUID(), hourlyRate: 2, budget: 5)
        let queued = try await r.project.freezeLTXPixelPromotion(
            sceneID: r.scene.id, shotID: draft.shotID, takeID: draft.id, quote: quote
        )
        let jobs = r.studio.compute.jobs
        try jobs.enqueueTakes([queued], sceneID: r.scene.id, in: r.project, budget: quote.budget)
        let job = try #require(jobs.records.first { $0.id != draft.id })

        let large = try await render(job.id, r, wire)
        #expect(large.completedMovie?.media?.width == 1024 && large.completedMovie?.media?.height == 1920)
        #expect(large.pixelPromotion?.sourceDigest == draft.completedMovie?.digest && large.parentTakeID == draft.id)
        #expect(large.cost.operationQuote == quote && !large.canReuseSettings && large.retryAdvice != nil)
        // The pod reads the draft's exact bytes, and the scene still uses the draft.
        #expect(large.inputs.map(\.digest) == [draft.completedMovie?.digest])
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
