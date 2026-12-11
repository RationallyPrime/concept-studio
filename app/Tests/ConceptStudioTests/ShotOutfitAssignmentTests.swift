@testable import ConceptStudio
import Foundation
import Testing

struct ShotOutfitAssignmentTests {
    @Test func onlyBoundCharactersAndOutfitsCanBePairedAndReassigned() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let keeper = project.newAsset(name: "Keeper", role: .character)
        let guest = project.newAsset(name: "Guest", role: .character)
        let cloak = project.newAsset(name: "Cloak", role: .outfit)
        let coat = project.newAsset(name: "Coat", role: .outfit)
        let hat = project.newAsset(name: "Hat", role: .outfit)
        let key = project.newAsset(name: "Key", role: .item)
        let stranger = project.newAsset(name: "Stranger", role: .character)
        for asset in [keeper, guest, cloak, coat, hat, key, stranger] {
            try project.storeAsset(asset)
        }
        let scene = try project.createScene(named: "Hall")
        var shot = scene.shots[0]
        shot.referenceAssetSlugs = [keeper.slug, guest.slug, cloak.slug, coat.slug, key.slug]
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        let keeperIndex = try #require(plan.routes.firstIndex { $0.slug == keeper.slug })
        let cloakIndex = try #require(plan.routes.firstIndex { $0.slug == cloak.slug })
        plan.routes[keeperIndex].method = .adapter
        plan.routes[cloakIndex].method = .refpack
        plan.assignOutfit(cloak.slug, to: keeper.slug, assets: project.assets)
        #expect(plan.outfit(wornBy: keeper.slug) == cloak.slug)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let reopened = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: shot)
        #expect(reopened == plan)
        #expect(reopened.routes[cloakIndex].method == .refpack && reopened.routes[keeperIndex].method == .adapter)

        plan.assignOutfit(hat.slug, to: keeper.slug, assets: project.assets)
        plan.assignOutfit(key.slug, to: keeper.slug, assets: project.assets)
        plan.assignOutfit(cloak.slug, to: stranger.slug, assets: project.assets)
        plan.assignOutfit(cloak.slug, to: key.slug, assets: project.assets)
        #expect(plan == reopened)

        plan.assignOutfit(coat.slug, to: guest.slug, assets: project.assets)
        plan.assignOutfit(cloak.slug, to: guest.slug, assets: project.assets)
        #expect(plan.outfit(wornBy: guest.slug) == cloak.slug)
        #expect(plan.outfit(wornBy: keeper.slug) == nil)
        #expect(plan.routes.filter { $0.wornBy != nil }.map(\.slug) == [cloak.slug])
        plan.assignOutfit(nil, to: guest.slug, assets: project.assets)
        #expect(plan.routes.allSatisfy { $0.wornBy == nil })
    }

    @MainActor @Test func refPackOutfitAutoBundlesAndReusesRefPackDescriptionWithoutUserAction() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var coat = project.newAsset(name: "Coat", role: .outfit)
        coat.description = "A long dark wool coat with brass buttons."
        try project.storeAsset(coat)
        let build = try writeTestRefPackBuild(
            in: root, slug: coat.slug, name: coat.name, role: .outfit, description: coat.description
        )
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].referenceAssetSlugs = [coat.slug]
        let shot = scene.shots[0]
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        plan.writtenShot = "The keeper waits."
        plan.branches.insert(.manualPrompts)
        #expect(plan.routes.first?.method == .refpack
            && plan.routes.first?.buildID == build.buildDirectory.lastPathComponent)
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let reopened = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: shot)
        let take = try await project.freezeTake(scene: scene, shot: shot, plan: reopened, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(take.request.reviewedPrompt == "The keeper waits.")
        #expect(take.request.beats.map(\.text) == ["The keeper waits."])
        #expect(take.request.controls["35.reference_sections"]?.stringValue?
            .contains("A long dark wool coat with brass buttons.") == true)
    }
}
