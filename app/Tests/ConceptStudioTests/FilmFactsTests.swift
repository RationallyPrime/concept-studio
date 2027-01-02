import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor struct FilmFactsTests {
    @Test func aFilmWithNothingToTellGivesNoFacts() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Hall")
        let film = FilmFacts(project: project), place = FactPlace(scene: scene.id, shot: scene.shots[0].id)
        for kind in ModelFact.Kind.allCases {
            #expect(try await film.read(kind, about: place) == [], "\(kind)")
        }
    }

    @Test func aTakesFramesAndTheScriptBehindItsShot() async throws {
        let film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        let script = try film.script.script
        let line = try #require(script.passages.firstIndex { $0.text.contains("That was you.") })
        try film.link(line, to: [film.shot])
        let facts = FilmFacts(project: film.project)
        let place = FactPlace(scene: film.take.sceneID, shot: film.take.shotID, frames: [0, 2])
        let passage = try #require(try facts.script(place).first)
        #expect(passage.name == "Script · INT. LIGHTHOUSE KITCHEN - NIGHT")
        #expect(passage.text == "BRYNJA: That was you.")
        #expect(passage.source.hasPrefix("Which Knock"))
        // The other scene has the same name and no links.
        #expect(try facts.script(FactPlace(scene: film.twin.id, shot: film.twin.shots[0].id)) == [])

        // No take is named, so these are the chosen one's.
        let frames = try await facts.takeFrames(place)
        #expect(frames.map(\.media) == [.pictures, .pictures])
        #expect(frames.last?.name.hasSuffix("frame 2") == true)
    }

    @Test func onlyARejectionThatStandsIsTold() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Hall"), shot = scene.shots[0].id
        func take(_ name: String) throws -> TakeRecord {
            var take = TakeRecord(
                takeID: UUID(), shotID: shot, sceneRevision: 1,
                request: TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: 8, graph: [:]), inputs: []
            )
            take.runName = name
            try project.saveTake(take, sceneID: scene.id)
            return take
        }
        let wet = try take("Wet sleeve"), kept = try take("Dry sleeve")
        try project.addVerdict(.rejected, reason: "The sleeve is dry.", sceneID: scene.id, take: wet)
        try project.addVerdict(.rejected, reason: "Too dark.", sceneID: scene.id, take: kept)
        try project.addVerdict(.undecided, reason: "", sceneID: scene.id, take: kept)
        let facts = try FilmFacts(project: project).rejections(FactPlace(scene: scene.id, shot: shot))
        #expect(facts.map(\.name) == ["Take “Wet sleeve”"])
        #expect(facts.map(\.text) == ["The sleeve is dry."])
    }

    @Test func wardrobeAndWorldEntriesComeFromTheSceneBeingEdited() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let mara = project.newAsset(name: "Mara", role: .character)
        var coat = project.newAsset(name: "Coat", role: .outfit)
        coat.description = "A long red wool coat."
        for asset in [mara, coat] {
            try project.storeAsset(asset)
        }
        let scene = try project.createScene(named: "Harbour")
        var open = scene, next = scene.shots[0]
        next.id = "next"
        next.name = "On the quay"
        open.shots.append(next)
        // The window holds a shot and a cast that aren't in the file yet.
        var plan = ShotPlan(writtenShot: "She waits.")
        plan.routes = [ShotRoute(slug: mara.slug), ShotRoute(slug: coat.slug, wornBy: mara.slug)]
        let film = FilmFacts(project: project, openScene: open, openPlans: ["next": plan])
        let first = FactPlace(scene: scene.id, shot: scene.shots[0].id)
        let after = try #require(film.neighbour(.shotAfter, of: first).first)
        #expect(after.name == "On the quay")
        #expect(after.text == "She waits.\nMara wears Coat (A long red wool coat.).")
        let references = try film.references(FactPlace(scene: scene.id, shot: "next"))
        // Mara has no description to compare with.
        #expect(references.map(\.name) == ["Coat"])
        #expect(references.first?.source.contains("worn by Mara") == true)
    }

    @Test func aTrainingSetTellsTheCaptionsItHas() async throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let images = try StudioProject.create(at: folder).imagesDirectory
        for name in ["captioned.png", "bare.png"] {
            try FittingExamTests.writePNG(red: 1, green: 2, blue: 3, to: images.appendingPathComponent(name), side: 64)
        }
        try Data("A red door.".utf8).write(to: images.appendingPathComponent("captioned.txt"))
        let facts = try await SetFacts(project: StudioProject.open(at: folder)).captions()
        #expect(facts.map(\.name) == ["captioned.png"] && facts.map(\.text) == ["A red door."])
        #expect(facts.first?.source == "Imported caption")
    }

    @Test func aBrokenPictureNobodyAskedForDoesNotHideTheOthers() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let coat = project.newAsset(name: "Coat", role: .outfit)
        try project.storeAsset(coat)
        let files = ["front.png", "back.png"].map(root.appendingPathComponent)
        for file in files {
            try FittingExamTests.writePNG(red: 200, green: 20, blue: 20, to: file, side: 32)
        }
        try project.addPictures(files, cuts: [:], originals: Set(files), to: coat.id)
        let back = try #require(project.assets.first?.pictures.last)
        try Data("not a picture".utf8).write(to: back.source(in: root))
        let pictures = FilmPictures(project: project), address = FilmAddress.worldItem(coat.id)
        let seen = try await pictures.content(address, show: [0])
        #expect(seen.contains { if case .image = $0 { true } else { false } })
        await #expect(throws: (any Error).self) { try await pictures.content(address, show: [1]) }
    }
}
