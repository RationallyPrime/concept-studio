import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// What the prompt writer is told about the film around a shot.
@MainActor struct ShotPromptFactsTests {
    /// Three shots. The middle one is written, has a scripted line, and lost a take.
    private struct Film {
        let root = temporaryTestDirectory()
        var project: ProductionProject
        let scene: PrevisScene

        @MainActor init() throws {
            var film = try ProductionProject.create(at: root)
            let mara = film.newAsset(name: "Mara", role: .character)
            var coat = film.newAsset(name: "Coat", role: .outfit)
            coat.description = "A long red wool coat."
            for asset in [mara, coat] {
                try film.storeAsset(asset)
            }
            var scene = try film.createScene(named: "Harbour")
            let first = scene.shots[0]
            scene.shots = ["Ladder", "Quay", "Door"].map { name in
                var shot = first
                shot.id = name.lowercased()
                shot.name = name
                return shot
            }
            try ShotsDocumentFile.save(
                ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: film.shotsURL(for: scene.id)
            )
            film = try ProductionProject.open(at: root)
            var before = ShotPlan(writtenShot: "<Subject 7> climbs the ladder, lamp in the left hand.")
            before.routes = [ShotRoute(slug: mara.slug), ShotRoute(slug: coat.slug, wornBy: mara.slug)]
            try film.savePlan(before, sceneID: scene.id, shotID: "ladder")
            try film.savePlan(ShotPlan(writtenShot: "The door blows shut."), sceneID: scene.id, shotID: "door")
            var lost = TakeRecord(
                takeID: UUID(), shotID: "quay", sceneRevision: 1,
                request: TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: 8, graph: [:]), inputs: []
            )
            lost.runName = "First try"
            try film.saveTake(lost, sceneID: scene.id)
            try film.addVerdict(.rejected, reason: "The lamp was missing.", sceneID: scene.id, take: lost)
            try film.addScreenplay(from: ScreenplayTests.fixture)
            let original = try #require(try film.screenplay())
            var linked = original
            let line = try #require(original.script.passages.firstIndex { $0.text.contains("That was you.") })
            linked.link(line, to: [.init(sceneID: scene.id, shotID: "quay")])
            try film.saveScreenplay(linked, replacing: original)
            project = film
            self.scene = scene
        }

        var place: FactPlace {
            FactPlace(scene: scene.id, shot: "quay")
        }
    }

    private static func expectFilm(in words: String) {
        for fact in [
            "That was you.", "The lamp was missing.", "lamp in the left hand", "The door blows shut.",
            "Mara wears Coat (A long red wool coat.)",
        ] {
            #expect(words.contains(fact), "\(fact)")
        }
    }

    @Test func aTakesPromptIsWrittenKnowingTheFilmAndKeepsToItsOwnLabels() async throws {
        let film = try Film()
        defer { try? FileManager.default.removeItem(at: film.root) }
        // The shot before names a reference this one doesn't have.
        let lab = StandInLab(reading: { request in
            let who = request.texts.contains { $0.contains("no such label") } ? "She" : "<Subject 7>"
            return #"{"opening":"","prompts":["integrated_multimodal_description: \#(who) crosses the quay."]}"#
        })
        let session = StudioSession.withLab(film: film.project)
        let write = try #require(session.shotPromptWriter(
            for: .clip, about: film.place, in: FilmFacts(project: film.project),
            waitForDeadline: ShotPromptWriter.neverExpires, transport: lab
        ))
        let words = "She crosses the quay with the lamp."
        let written = try await write(.init(scene: words, beatFrames: [120], windowSeconds: 5))
        #expect(written.prompts == ["integrated_multimodal_description: She crosses the quay."])
        #expect(written.leftOut.isEmpty)
        let asked = await lab.asked
        #expect(asked.count == 2)
        #expect(asked[0].texts.first?.hasSuffix(words) == true)
        Self.expectFilm(in: asked[0].words)
    }

    @Test(arguments: [ShotRenderModel.h3, .ltx25])
    func aPromptWrittenFromTheStagingKnowsTheFilmToo(model: ShotRenderModel) async throws {
        let film = try Film()
        defer { try? FileManager.default.removeItem(at: film.root) }
        let staged = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        var facts = try ShotPromptCompiler.facts(scene: staged, shotID: staged.shots[0].id, catalog: .bundled())
        facts.renderModel = model
        let lab = StandInLab { _ in
            model == .ltx25 ? #"{"prompt":"A man walks toward a woman on the quay."}"# : """
            {"integrated_multimodal_description":"[Shot 1] The man walks toward the woman.",
            "overall_soundscape":"Footsteps.","non_diegetic_music":"N/A"}
            """
        }
        let session = StudioSession.withLab(film: film.project)
        let around = try await session.shotPromptFacts(about: film.place, in: FilmFacts(project: film.project))
        let prompt = try await session.writeShotPrompt(
            facts, knowing: around, film: film.project, transport: lab
        )
        #expect(prompt.text.contains("walks toward"))
        let asked = try #require(await lab.asked.first)
        #expect(asked.texts.first?.contains("Its facts:") == true)
        Self.expectFilm(in: asked.words)
    }
}
