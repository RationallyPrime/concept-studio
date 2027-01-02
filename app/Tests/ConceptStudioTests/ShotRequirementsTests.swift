import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor struct ShotRequirementsTests {
    @Test func switchingModelsShowsAllFixesAndPreservesTheOriginalCut() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Kitchen")
        let coat = project.newAsset(name: "Coat", role: .outfit)
        let actor = project.newAsset(name: "Actor", role: .character)
        for asset in [coat, actor] {
            try project.storeAsset(asset)
        }
        var shot = scene.shots[0]
        shot.resize(frames: 362)
        shot.guideFrames = [12, 360]
        shot.editFrameCount = 361
        shot.referenceAssetSlugs = [coat.slug, actor.slug]
        scene.shots[0] = shot
        var plan = ShotPlan(writtenShot: "She stops stirring.", routes: [
            ShotRoute(slug: coat.slug, method: .refpack),
            ShotRoute(slug: actor.slug, method: .adapter, importedAdapterID: UUID()),
        ], requestedSeconds: 15.1)
        plan.setSource(.blockout, for: .last)
        let original = plan
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        let store = try project.sceneStore(for: scene)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        try store.perform(.setRenderModel(shot.id, .ltx25))
        let ltx = try #require(store.currentShot)
        func check(_ draft: ShotPlan, _ target: Shot) -> ShotRequirements {
            project.shotRequirements(scene: scene, shot: target, plan: draft, edit: SceneEdit()) { _ in
                throw CancellationError()
            }
        }
        let result = check(plan, ltx)
        #expect(result.setup.isEmpty)
        #expect(result.staging == [LTXClip.lastNeedsFirst])
        #expect(result.cast.count == 2)
        #expect(result.cast.contains { $0.contains("RefPacks require H3") })
        #expect(result.cast.contains { $0.contains("Text only") })
        #expect(ltx.guideFrames == shot.guideFrames && ltx.editFrameCount == shot.editFrameCount)

        try store.perform(.setRenderModel(shot.id, .h3))
        try store.flush()
        let opened = try ProductionProject.open(at: root)
        let restored = try #require(opened.scenes.first?.shots.first)
        #expect(restored == shot)
        #expect(opened.defaultRenderModel == .h3)
        let saved = try opened.plan(sceneID: scene.id, shot: restored)
        #expect(saved == original)
        #expect(saved.recipe(for: restored) == .longTake)
        #expect(saved.h3Variant == .ref2va)

        var fixed = ltx
        fixed.resize(frames: 121)
        for index in plan.routes.indices {
            plan.routes[index].method = .textOnly
        }
        #expect(check(plan, fixed).problems == [LTXClip.lastNeedsFirst])
        plan.setSource(.blockout, for: .first)
        #expect(check(plan, fixed).problems.isEmpty)
        #expect(plan.recipeDescription(for: fixed).contains("First and last"))
        plan.setSource(.picture("missing.png"), for: .first)
        #expect(check(plan, fixed).staging.count == 1)
    }

    @Test func invalidPictureAndPromptAreReportedTogether() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Kitchen")
        var shot = scene.shots[0]
        shot.setRenderModel(.ltx25)
        shot.canvas = .init(width: 0, height: 0)
        var plan = ShotPlan(writtenShot: "<Subject 1> stops stirring.")
        plan.setSource(.previousShot, for: .first)
        let result = project.shotRequirements(scene: scene, shot: shot, plan: plan, edit: SceneEdit()) { _ in
            throw CancellationError()
        }
        #expect(result.setup.contains { $0.contains("canvas") })
        #expect(result.setup.contains { $0.contains("H3 reference") })
        #expect(result.staging == ["This is the first shot in the scene."])
    }
}
