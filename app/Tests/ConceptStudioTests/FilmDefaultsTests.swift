@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor struct FilmDefaultsTests {
    private func plan(of scene: PrevisScene, in project: ProductionProject) throws -> ShotPlan {
        try project.plan(sceneID: scene.id, shot: scene.shots[0], scene: scene)
    }

    /// A shot lists what it uses by name, whatever order the scene has it in.
    private func byName(_ cast: [SceneCastMember]) -> [SceneCastMember] {
        cast.sorted { $0.slug < $1.slug }
    }

    @Test(arguments: ShotAspect.choices)
    func everyNewShotStartsInTheFilmsShape(shape: ShotAspect) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaults(shape: shape)
        let scene = try project.createScene(named: "Pier")
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = try ProductionProject.open(at: root)
        session.openScene(scene.id)
        session.newProductionShot(in: scene.id)
        let store = try #require(session.sceneShots)
        try store.createShot(in: scene.id)

        let shots = try #require(store.currentScene).shots
        #expect(shots.count == 3)
        for shot in shots {
            var plan = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
            plan.writtenShot = "Waves."
            #expect(ShotFrame(shot: shot, plan: plan).aspect == shape)
            // The render gets the named shape, not a custom size.
            let request = try plan.request(for: shot, id: UUID(), seed: 7, inputs: [], graph: .bundled())
            #expect(request.controls["18.aspect_ratio"]?.stringValue == shape.rawValue)
        }
    }

    @Test func aScenesStyleBeatsTheFilmsAndAShotKeepsItsOwn() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let first = try project.createScene(named: "Pier"), second = try project.createScene(named: "Dream")
        #expect(try plan(of: first, in: project).stylePreset == .photorealistic)
        var own = try plan(of: first, in: project)
        own.writtenShot = "Waves."
        try project.savePlan(own, sceneID: first.id, shotID: first.shots[0].id)

        try project.saveDefaults(style: .threeDCG)
        try project.saveSceneStyle(.cinematicCG, for: second.id)
        project = try ProductionProject.open(at: root)
        #expect(try plan(of: first, in: project).stylePreset == .photorealistic)
        #expect(try plan(of: second, in: project).stylePreset == .cinematicCG)
        #expect(try plan(of: project.createScene(named: "Harbour"), in: project).stylePreset == .threeDCG)

        // Choosing the film's style lets the scene follow the film again.
        try project.saveSceneStyle(.threeDCG, for: second.id)
        try project.saveDefaults(style: .eastAsianRealism)
        #expect(try plan(of: second, in: project).stylePreset == .eastAsianRealism)
    }

    @Test func aNewSceneTakesOverAnotherScenesCastAndLeavesThatSceneAlone() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let woman = project.newAsset(name: "Woman", role: .character)
        try project.storeAsset(woman)
        let coat = project.newAsset(name: "Coat", role: .outfit), hat = project.newAsset(name: "Cape", role: .outfit)
        try project.storeAsset(coat)
        try project.storeAsset(hat)
        let cast: [SceneCastMember] = [.init(slug: woman.slug), .init(slug: coat.slug, wornBy: woman.slug)]
        let first = try project.createScene(named: "Pier", cast: cast)
        let start = SceneStart(castFrom: first.id)
        let next = try project.createScene(named: "Later", start: start, asFilm: false)
        #expect(project.sceneCast(next.id) == cast)
        #expect(try byName(plan(of: next, in: project).cast) == byName(cast))

        // Nobody chose a cast here, so the shots say who is in the scene. One person can't wear two outfits.
        try FileManager.default.removeItem(
            at: project.shotsURL(for: first.id).deletingLastPathComponent().appendingPathComponent("cast.json")
        )
        var scene = first
        var second = scene.shots[0]
        second.id = "shot-2"
        second.referenceAssetSlugs = [woman.slug, hat.slug]
        scene.shots.append(second)
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        for (shot, outfit) in [(scene.shots[0], coat), (second, hat)] {
            var plan = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
            plan.assignOutfit(outfit.slug, to: woman.slug, assets: project.assets)
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }
        let last = try project.createScene(named: "Last", start: start, asFilm: false)
        #expect(byName(project.sceneCast(last.id)) == byName(cast + [.init(slug: hat.slug)]))
        #expect(project.savedSceneCast(first.id) == nil)
    }

    @Test func anOutfitStaysOnSomeoneWhoLooksDifferentInTheShotThatHasIt() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let dry = project.newAsset(name: "Woman", role: .character)
        try project.storeAsset(dry)
        let coat = project.newAsset(name: "Coat", role: .outfit)
        try project.storeAsset(coat)
        let wet = try project.addAppearance(named: "Soaked", copying: dry.id)
        var scene = try project.createScene(named: "Pier", cast: [.init(slug: dry.slug)])
        try FileManager.default.removeItem(
            at: project.shotsURL(for: scene.id).deletingLastPathComponent().appendingPathComponent("cast.json")
        )
        var second = scene.shots[0]
        second.id = "shot-2"
        second.referenceAssetSlugs = [coat.slug, wet.slug]
        scene.shots.append(second)
        var plan = try project.plan(sceneID: scene.id, shot: second, scene: scene)
        plan.assignOutfit(coat.slug, to: wet.slug, assets: project.assets)
        try project.savePlan(plan, sceneID: scene.id, shotID: second.id)
        #expect(byName(project.castToReuse(from: scene)) == byName([
            .init(slug: dry.slug), .init(slug: coat.slug, wornBy: dry.slug),
        ]))
    }

    @Test func aWorldHandsItsStyleToFilmsThatHaveNotChosenOne() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        func film(_ name: String) throws -> ProductionProject {
            try ProductionProject.create(at: root.appendingPathComponent(name))
        }
        var first = try film("First")
        try first.storeAsset(first.newAsset(name: "Woman", role: .character))
        try first.saveToWorld(Set(first.entries.map(\.id)), note: "Start", named: "City", in: library)
        let plain = first.world
        var second = try film("Second"), third = try film("Third")
        try third.saveDefaults(style: .cinematicCG)
        try second.useWorld(plain.worldID, version: plain.version, in: library)
        try third.useWorld(plain.worldID, version: plain.version, in: library)
        #expect(second.chosenStyle == nil && !second.styleDiffersFromWorld)

        try first.saveDefaults(style: .threeDCG)
        #expect(first.styleDiffersFromWorld)
        try first.saveToWorld([], style: true, note: "Style", in: library)
        #expect(!first.styleDiffersFromWorld && first.world.version != plain.version)
        #expect(try library.open(first.world.version, of: plain.worldID).contentID() == first.world.version)

        #expect(try second.updateFromWorld(in: library) == [])
        #expect(try ProductionProject.open(at: second.directory).chosenStyle == .threeDCG)
        #expect(try third.updateFromWorld(in: library) == ["The style"])
        #expect(third.chosenStyle == .cinematicCG)

        // A film that follows its World goes back with it, and follows another World's style after moving.
        try second.useWorldVersion(plain.version, in: library)
        #expect(second.chosenStyle == nil && !second.styleDiffersFromWorld)
        try second.updateFromWorld(in: library)
        #expect(second.chosenStyle == .threeDCG)
        var fourth = try film("Fourth")
        try fourth.saveDefaults(style: .eastAsianRealism)
        try fourth.saveToWorld([], style: true, note: "Style", named: "Coast", in: library)
        try second.useWorld(fourth.world.worldID, version: fourth.world.version, in: library)
        #expect(second.chosenStyle == .eastAsianRealism && !second.styleDiffersFromWorld)

        // A World with nothing but a style can be kept on a Mac that has never had it.
        let elsewhere = WorldLibrary(root: root.appendingPathComponent("Another Mac"))
        try fourth.restoreWorld(in: elsewhere)
        let kept = try elsewhere.open(fourth.world.version, of: fourth.world.worldID)
        #expect(kept.manifest.style == .eastAsianRealism)

        // Saving something else must not send this film's style along unasked, or lose the World's.
        try third.storeAsset(third.newAsset(name: "Harbour", role: .location))
        let harbour = try #require(third.entries.first { $0.name == "Harbour" })
        try third.saveToWorld([harbour.id], note: "Harbour", in: library)
        #expect(try library.open(third.world.version, of: plain.worldID).manifest.style == .threeDCG)
    }
}
