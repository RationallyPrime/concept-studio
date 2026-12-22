@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor struct TakeVerdictTests {
    @Test func verdictsAddUpAndTheLastOneStands() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Landing")
        let take = TakeRecord(
            takeID: UUID(), shotID: scene.shots[0].id, sceneRevision: 1,
            request: TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: 8, graph: [:]), inputs: []
        )
        try project.saveTake(take, sceneID: scene.id)
        #expect(try project.verdict(sceneID: scene.id, take: take) == nil)
        #expect(throws: StudioError.self) {
            try project.addVerdict(.rejected, reason: "  ", sceneID: scene.id, take: take)
        }
        try project.addVerdict(.rejected, reason: " Her left hand melts. ", sceneID: scene.id, take: take)
        try project.addVerdict(.undecided, reason: "", sceneID: scene.id, take: take)
        #expect(try project.verdict(sceneID: scene.id, take: take) == nil)
        try project.addVerdict(.approved, reason: "", sceneID: scene.id, take: take)

        // The take's own receipt is saved again while it is collected. Its verdicts are not part of it.
        try project.saveTake(take, sceneID: scene.id)
        let reopened = try ProductionProject.open(at: root)
        let history = try reopened.verdicts(sceneID: scene.id, take: take)
        #expect(history.map(\.decision) == [.rejected, .undecided, .approved])
        #expect(history.first?.reason == "Her left hand melts.")
        #expect(try reopened.verdict(sceneID: scene.id, take: take)?.decision == .approved)
        #expect(reopened.changedAppearances(since: take) == nil)
    }

    @Test func aTakeSaysWhichAppearanceChangedAfterItWasMade() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var coat = project.newAsset(name: "Coat", role: .outfit)
        coat.description = "A long dark wool coat."
        let hall = project.newAsset(name: "Hall", role: .location)
        for asset in [coat, hall] {
            try project.storeAsset(asset)
            _ = try writeTestRefPackBuild(in: root, slug: asset.slug, name: asset.name, role: asset.role)
        }
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].referenceAssetSlugs = [coat.slug, hall.slug]
        let shot = scene.shots[0]
        var plan = try project.plan(sceneID: scene.id, shot: shot)
        plan.writtenShot = "The keeper waits."
        let take = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        #expect(Set(take.appearances?.map(\.slug) ?? []) == [coat.slug, hall.slug])
        #expect(take.appearances?.allSatisfy { $0.buildID == "build-1" } == true)
        #expect(project.changedAppearances(since: take) == [])

        #expect(take.appearances?.allSatisfy { $0.worldVersion == nil } == true)

        // A route that names no build sends the newest one, and the take says which that was.
        var open = plan
        for index in open.routes.indices {
            open.routes[index].buildID = nil
        }
        #expect(project.appearances(for: open.routes).allSatisfy { $0.buildID == "build-1" })

        // The label is not something a render sees.
        coat.appearance = "Dry"
        try project.storeAsset(coat)
        #expect(project.changedAppearances(since: take) == [])
        coat.description = "A long dark wool coat, soaked through."
        try project.storeAsset(coat)
        #expect(project.changedAppearances(since: take) == ["Coat · Dry has changed."])
        #expect(try project.replay(take).appearances == take.appearances)

        try project.saveToWorld(
            Set(project.entries.map(\.id)), note: "", in: WorldLibrary(root: root.appendingPathComponent("Worlds"))
        )
        let shared = project.appearances(for: plan.routes)
        #expect(shared.count == 2 && shared.allSatisfy { $0.worldVersion == project.world.version })
    }
}
