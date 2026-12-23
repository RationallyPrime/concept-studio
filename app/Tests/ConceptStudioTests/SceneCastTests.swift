@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor struct SceneCastTests {
    /// Amara, dry or soaked, a cloak and a coat that belong to nobody, and the landing.
    @MainActor private struct Film {
        var project: ProductionProject
        let scene: PrevisScene
        let store: ShotsStore
        let dry: String
        let wet: String
        let cloak: String
        let coat: String
        let landing: String

        var shots: [Shot] {
            store.document.scenes[0].shots
        }

        func cast(_ index: Int) throws -> [SceneCastMember] {
            let scene = store.document.scenes[0]
            return try project.plan(sceneID: scene.id, shot: scene.shots[index], scene: scene).cast
        }

        /// What a fresh launch would read.
        func savedCast(_ index: Int) throws -> [SceneCastMember] {
            try store.flush()
            let opened = try ProductionProject.open(at: project.directory)
            let scene = try #require(opened.scenes.first)
            return try opened.plan(sceneID: scene.id, shot: scene.shots[index], scene: scene).cast
        }

        func change(_ cast: [SceneCastMember]) throws -> [String] {
            try project.changeSceneCast(cast, for: scene.id, in: store)
        }
    }

    private func film(at root: URL, shots count: Int = 1) throws -> Film {
        var project = try ProductionProject.create(at: root)
        func add(_ name: String, _ role: ReferenceAssetRole) throws -> ProductionAsset {
            let asset = project.newAsset(name: name, role: role)
            try project.storeAsset(asset)
            return asset
        }
        let dry = try add("Amara", .character)
        let cloak = try add("Cloak", .outfit), coat = try add("Coat", .outfit)
        let landing = try add("Landing", .location)
        let wet = try project.addAppearance(named: "Soaked", copying: dry.id)
        var scene = try project.createScene(named: "Bottom step")
        while scene.shots.count < count {
            var shot = scene.shots[0]
            shot.id = "shot-\(scene.shots.count + 1)"
            shot.name = "Shot \(scene.shots.count + 1)"
            scene.shots.append(shot)
        }
        let url = project.shotsURL(for: scene.id)
        let document = ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene])
        try ShotsDocumentFile.save(document, to: url)
        try project.reloadScenes()
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: url)
        store.settlePlans = project.settlePlans
        return Film(
            project: project, scene: scene, store: store, dry: dry.slug, wet: wet.slug, cloak: cloak.slug,
            coat: coat.slug, landing: landing.slug
        )
    }

    @Test func anOutfitGetsItsWearerInTheScene() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try film(at: root)
        let cast: [SceneCastMember] = [
            .init(slug: film.dry), .init(slug: film.cloak, wornBy: film.dry), .init(slug: film.landing),
        ]
        #expect(try film.change(cast) == [])
        #expect(try ProductionProject.open(at: root).sceneCast(film.scene.id) == cast)

        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = film.project
        session.openScene(film.scene.id)
        session.newProductionShot(in: film.scene.id)
        let scene = try #require(session.sceneShots?.currentScene),
            added = try #require(session.sceneShots?.currentShot)
        #expect(added.id != film.scene.shots[0].id)
        #expect(try film.project.plan(sceneID: scene.id, shot: added, scene: scene).cast == cast)

        // The outfit itself still belongs to nobody, and another scene can put it on somebody else.
        let other = try film.project.createScene(named: "Later")
        #expect(film.project.sceneCast(other.id).isEmpty)
    }

    @Test func theScenesShotsFollowAndOneUndoPutsThemAllBack() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try film(at: root, shots: 3)
        let start: [SceneCastMember] = [
            .init(slug: film.dry), .init(slug: film.cloak, wornBy: film.dry), .init(slug: film.landing),
        ]
        #expect(try film.change(start) == [])
        // The first shot uses all of it. The second has only Amara, in her coat. The third stays empty.
        try film.project.recast(film.shots[0], to: start, in: film.store)
        film.store.selectShot(film.shots[1].id)
        let own: [SceneCastMember] = [.init(slug: film.dry), .init(slug: film.coat, wornBy: film.dry)]
        try film.project.recast(film.shots[1], to: own, in: film.store)

        let soaked: [SceneCastMember] = [.init(slug: film.wet), .init(slug: film.landing)]
        #expect(try film.change(soaked) == [])
        #expect(try film.savedCast(0) == soaked)
        #expect(try film.savedCast(1) == [.init(slug: film.wet), .init(slug: film.coat, wornBy: film.wet)])
        #expect(try film.savedCast(2).isEmpty)

        film.store.undo()
        #expect(try film.savedCast(0) == start)
        #expect(try film.savedCast(1) == own)
        #expect(film.project.sceneCast(film.scene.id) == start)
        film.store.redo()
        #expect(try film.savedCast(0) == soaked)
        #expect(film.project.sceneCast(film.scene.id) == soaked)
        // An empty cast is a choice too, and undoing it brings the last one back.
        #expect(try film.change([]) == [])
        #expect(film.project.savedSceneCast(film.scene.id) == [])
        film.store.undo()
        #expect(film.project.sceneCast(film.scene.id) == soaked)
    }

    @Test func undoKeepsSettingsTheChangeDidNotTouch() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try film(at: root)
        let start: [SceneCastMember] = [
            .init(slug: film.dry), .init(slug: film.cloak, wornBy: film.dry), .init(slug: film.landing),
        ]
        try film.project.recast(film.shots[0], to: start, in: film.store)
        // Amara leaves and her cloak stays behind.
        let left: [SceneCastMember] = [.init(slug: film.cloak), .init(slug: film.landing)]
        try film.project.recast(film.shots[0], to: left, in: film.store)
        #expect(try film.savedCast(0) == left)

        let scene = film.store.document.scenes[0]
        var plan = try film.project.plan(sceneID: scene.id, shot: scene.shots[0], scene: scene)
        plan.routes[1].buildID = "from the water"
        try film.project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)
        film.store.undo()
        #expect(try film.savedCast(0) == start)
        let undone = try film.project.plan(sceneID: scene.id, shot: film.shots[0], scene: scene)
        #expect(undone.routes[2].buildID == "from the water")
    }

    @Test func aChangeThatCannotBeSavedLeavesTheShotAsItWas() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try film(at: root)
        let start: [SceneCastMember] = [.init(slug: film.dry), .init(slug: film.landing)]
        #expect(try film.change(start) == [])
        try film.project.recast(film.shots[0], to: start, in: film.store)
        try film.store.flush()
        // A folder where the scene's file should be can't be written over.
        let url = film.project.shotsURL(for: film.scene.id), aside = root.appendingPathComponent("aside.json")
        try FileManager.default.moveItem(at: url, to: aside)
        try FileManager.default.createDirectory(
            at: url.appendingPathComponent("blocked"), withIntermediateDirectories: true
        )
        #expect(throws: (any Error).self) { try film.change([.init(slug: film.wet), .init(slug: film.landing)]) }
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: aside, to: url)
        #expect(try film.savedCast(0) == start)
        #expect(film.project.sceneCast(film.scene.id) == start)
    }

    @Test func aChangeOfOutfitReachesOnlyTheShotsThatHadIt() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try film(at: root)
        let old: [SceneCastMember] = [
            .init(slug: film.dry), .init(slug: film.cloak, wornBy: film.dry), .init(slug: film.landing),
        ]
        let off: [SceneCastMember] = [.init(slug: film.dry), .init(slug: film.cloak), .init(slug: film.landing)]
        let close: [SceneCastMember] = [.init(slug: film.dry), .init(slug: film.cloak, wornBy: film.dry)]
        #expect(film.project.cast(close, following: off, from: old) == [.init(slug: film.dry), .init(slug: film.cloak)])
        // This shot had already taken it off, so putting it on in the scene changes nothing here.
        let lying: [SceneCastMember] = [.init(slug: film.cloak), .init(slug: film.landing), .init(slug: film.coat)]
        #expect(film.project.cast(lying, following: off, from: old) == lying)
        #expect(film.project.cast(close, bringingIn: off).first { $0.slug == film.cloak }?.wornBy == nil)
        // Changing her appearance and taking the cloak off in one go does both.
        let wetAndBare: [SceneCastMember] = [.init(slug: film.wet), .init(slug: film.cloak), .init(slug: film.landing)]
        #expect(film.project.cast(close, following: wetAndBare, from: old)
            == [.init(slug: film.wet), .init(slug: film.cloak)])
        // Bringing the scene in swaps the appearance in place, dresses it and keeps what only the shot has.
        let wet: [SceneCastMember] = [.init(slug: film.wet), .init(slug: film.cloak, wornBy: film.wet)]
        #expect(film.project.cast([.init(slug: film.landing), .init(slug: film.dry)], bringingIn: wet) == [
            .init(slug: film.landing), .init(slug: film.wet), .init(slug: film.cloak, wornBy: film.wet),
        ])
    }

    @Test func aShotThatDependsOnItsCastIsLeftAloneAndNamed() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try film(at: root)
        let dry: [SceneCastMember] = [.init(slug: film.dry), .init(slug: film.landing)]
        #expect(try film.change(dry) == [])
        try film.project.recast(film.shots[0], to: dry, in: film.store)
        var figure = ShotsSamples.twoPersonWalk().scenes[0].entities[0]
        figure.referenceAssetSlug = film.dry
        try film.store.perform(.addEntity(film.scene.id, figure))
        #expect(try film.change([.init(slug: film.wet), .init(slug: film.landing)]) == [film.shots[0].name])
        #expect(try film.savedCast(0) == dry)
        #expect(film.project.sceneCast(film.scene.id).first?.slug == film.wet)
    }

    @Test func aTagInTheSoundscapeHoldsTheShotToo() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try film(at: root)
        for (slug, name, role) in [
            (film.landing, "Landing", ReferenceAssetRole.location), (film.dry, "Amara", .character),
        ] {
            _ = try writeTestRefPackBuild(in: root, slug: slug, name: name, role: role)
        }
        let both: [SceneCastMember] = [.init(slug: film.landing), .init(slug: film.dry)]
        #expect(try film.change(both) == [])
        try film.project.recast(film.shots[0], to: both, in: film.store)
        let scene = film.store.document.scenes[0]
        var plan = try film.project.plan(sceneID: scene.id, shot: scene.shots[0], scene: scene)
        let map = try #require(film.project.renderContext(scene: scene, shot: scene.shots[0], plan: plan).references)
        // The landing's picture comes first, so Amara's gets a new number when the landing goes.
        let tag = try #require(map.groups.first { $0.slug == film.dry }?.tags.first)
        plan.controls[H3CockpitFieldAddress(node: "35", input: "soundscape").fieldID] = .string("\(tag) sighs.")
        try film.project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)

        #expect(try film.change([.init(slug: film.dry)]) == [scene.shots[0].name])
        #expect(try film.savedCast(0) == both)

        // A tag written after the landing went would point at its picture again if undo brought it back.
        plan.controls = [:]
        try film.project.savePlan(plan, sceneID: scene.id, shotID: scene.shots[0].id)
        try film.project.recast(scene.shots[0], to: [.init(slug: film.dry)], in: film.store)
        #expect(try film.savedCast(0) == [.init(slug: film.dry)])
        let now = film.store.document.scenes[0]
        var bare = try film.project.plan(sceneID: now.id, shot: now.shots[0], scene: now)
        let alone = try #require(film.project.renderContext(scene: now, shot: now.shots[0], plan: bare).references)
        bare.writtenShot = try "\(#require(alone.groups.first?.tags.first)) turns."
        try film.project.savePlan(bare, sceneID: now.id, shotID: now.shots[0].id)
        film.store.undo()
        #expect(try film.savedCast(0) == [.init(slug: film.dry)])
        bare.writtenShot = nil
        try film.project.savePlan(bare, sceneID: now.id, shotID: now.shots[0].id)
        film.store.undo()
        #expect(try film.savedCast(0) == both)
    }

    @Test func aShotMadeInBlockoutStartsWithTheScenesCast() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let film = try film(at: root)
        let id = try film.store.createShot(in: film.scene.id, using: [film.dry, film.landing])
        #expect(film.store.document.scenes[0].shots.first { $0.id == id }?.referenceAssetSlugs == [
            film.dry,
            film.landing,
        ])
    }
}
