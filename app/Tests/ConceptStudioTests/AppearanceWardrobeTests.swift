@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

struct AppearanceWardrobeTests {
    private struct Film {
        var project: ProductionProject
        let person: ProductionAsset
        let cloak: ProductionAsset
        let slippers: ProductionAsset
        let scene: PrevisScene
        var shot: Shot

        init(at root: URL) throws {
            project = try ProductionProject.create(at: root)
            person = project.newAsset(name: "Keeper", role: .character)
            cloak = project.newAsset(name: "Cloak", role: .outfit)
            slippers = project.newAsset(name: "Slippers", role: .outfit)
            for asset in [person, cloak, slippers] {
                try project.storeAsset(asset)
            }
            scene = try project.createScene(named: "Hall")
            shot = scene.shots[0]
            shot.referenceAssetSlugs = [person.slug]
        }

        mutating func wear(_ outfits: [String]?, _ person: ProductionAsset) throws {
            var changed = try #require(project.assets.first { $0.id == person.id })
            changed.wears = outfits
            try project.storeAsset(changed)
        }

        func plan() throws -> ShotPlan {
            try project.plan(sceneID: scene.id, shot: shot)
        }

        func save(_ plan: ShotPlan) throws {
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }
    }

    @Test func theShotWearsWhatTheAppearanceSaysAndNothingElse() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try Film(at: root)
        try film.wear([film.cloak.slug, film.slippers.slug], film.person)
        var plan = try film.plan()
        #expect(plan.routes.map(\.slug) == [film.person.slug, film.cloak.slug, film.slippers.slug])
        #expect(plan.routes.dropFirst().allSatisfy { $0.wornBy == film.person.slug })
        // The shot's own choice of how the cloak renders survives reopening.
        plan.routes[1].strength = 0.7
        try film.save(plan)
        #expect(try film.plan() == plan)

        // Barefoot: nothing saved in the shot may put them back on.
        try film.wear([film.cloak.slug], film.person)
        plan = try film.plan()
        #expect(plan.routes.map(\.slug) == [film.person.slug, film.cloak.slug])
        #expect(plan.routes[1].strength == 0.7)

        // Slippers left on the floor are the shot's own reference, and nobody wears them.
        film.shot.referenceAssetSlugs.append(film.slippers.slug)
        try film.wear([], film.person)
        plan = try film.plan()
        #expect(plan.routes.map(\.slug) == [film.person.slug, film.slippers.slug])
        #expect(plan.routes.allSatisfy { $0.wornBy == nil })
        let words = film.project.wardrobe(for: plan, prompt: ShotPrompt(
            sections: [], text: "She waits.", sceneRevision: 0, writtenBy: "user"
        ), references: nil)
        #expect(words.isEmpty)
    }

    @Test func anotherAppearanceBringsItsOwnOutfit() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try Film(at: root)
        try film.wear([film.cloak.slug], film.person)
        try film.save(film.plan())
        let barefoot = try film.project.addAppearance(named: "Barefoot", copying: film.person.id)
        #expect(barefoot.wears == [film.cloak.slug])
        try film.wear([], barefoot)
        film.shot.referenceAssetSlugs = [barefoot.slug]
        var plan = try film.plan()
        plan.routes.removeAll { $0.slug == film.person.slug }
        film.project.dress(&plan, for: film.shot, in: film.scene)
        #expect(plan.routes.map(\.slug) == [barefoot.slug])
    }

    @Test func aShotFromBeforeAppearancesKeepsItsOutfitUntilTheAppearanceSpeaks() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try Film(at: root)
        film.shot.referenceAssetSlugs.append(film.cloak.slug)
        var plan = try film.plan()
        plan.assignOutfit(film.cloak.slug, to: film.person.slug, assets: film.project.assets)
        try film.save(plan)
        #expect(try film.plan() == plan)
        try film.wear([film.slippers.slug], film.person)
        #expect(try film.plan().routes.filter { $0.wornBy != nil }.map(\.slug) == [film.slippers.slug])
    }

    @Test func twoPeopleCannotWearTheSameOutfitInOneShot() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try Film(at: root)
        let guest = film.project.newAsset(name: "Guest", role: .character)
        try film.project.storeAsset(guest)
        try film.wear([film.cloak.slug], film.person)
        try film.wear([film.cloak.slug], guest)
        film.shot.referenceAssetSlugs.append(guest.slug)
        let plan = try film.plan()
        #expect(plan.routes.count { $0.slug == film.cloak.slug } == 1)
        let issues = film.project.castIssues(scene: film.scene, shot: film.shot, plan: plan) { _ in root }
        #expect(issues.contains { $0.contains("Keeper and Guest both wear Cloak") })
    }
}
