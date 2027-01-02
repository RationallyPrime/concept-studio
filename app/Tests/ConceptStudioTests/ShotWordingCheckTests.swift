import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor struct ShotWordingCheckTests {
    /// Four shots of one evening. Nothing is cast, so the shots have no references.
    private func film(at root: URL, _ words: [String]) throws -> (ProductionProject, PrevisScene) {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Harbour")
        let first = scene.shots[0]
        scene.shots = words.indices.map { index in
            var shot = first
            shot.id = "shot-\(index + 1)"
            shot.name = "Shot \(index + 1)"
            return shot
        }
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)
        for (shot, text) in zip(scene.shots, words) {
            try project.savePlan(ShotPlan(writtenShot: text), sceneID: scene.id, shotID: shot.id)
        }
        return (project, scene)
    }

    private func check(
        _ index: Int, of scene: PrevisScene, in project: ProductionProject, session: StudioSession
    ) async throws -> ShotWordingCheck? {
        let shot = scene.shots[index]
        return try await ShotWordingCheck(
            FilmFacts(project: project), place: FactPlace(scene: scene.id, shot: shot.id), name: shot.name,
            words: project.plan(sceneID: scene.id, shot: shot, scene: scene).shotText(for: shot), session: session
        )
    }

    private static let evening = [
        "MARA ties up the boat.", "MARA climbs the ladder.", "MARA crosses the quay in a long red wool coat.",
        "MARA opens the door. Her short blue coat is soaked.",
    ]

    @Test func aCoatThatChangesBetweenShotThreeAndFourIsCaught() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, scene) = try film(at: root, Self.evening)
        let session = StudioSession.withLab(film: project)
        // It finds the coat only if it was sent both shots, and it repeats the name Studio gave the other one.
        let lab = StandInLab { words in
            guard words.contains("short blue coat"), words.contains("long red wool coat"),
                  let name = words.firstMatch(of: /Fact: (.+)\nFrom: The shot before/)?.1 else {
                return #"{"conflicts":[]}"#
            }
            return #"{"conflicts":[{"words":"short blue coat","name":"\#(name)","detail":"long red wool coat"}]}"#
        }
        let check = try #require(try await check(3, of: scene, in: project, session: session))
        let found = try await check.conflicts(using: session, transport: lab)
        #expect(found == [.init(words: "short blue coat", name: "Shot 3", detail: "long red wool coat")])
        #expect(ShotWordingCheck.fact(of: found[0], in: check.facts)?.source == "The shot before")
        #expect(await lab.requests.count == 1)
    }

    @Test func aMisquoteIsAskedForOnceMoreAndThenRefused() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, scene) = try film(at: root, Self.evening)
        let session = StudioSession.withLab(film: project)
        // The quote is real, but it is shot 3's and not shot 2's, which isn't next to shot 4.
        let lab = StandInLab { _ in
            #"{"conflicts":[{"words":"short blue coat","name":"Shot 2","detail":"long red wool coat"}]}"#
        }
        let check = try #require(try await check(3, of: scene, in: project, session: session))
        do {
            _ = try await check.conflicts(using: session, transport: lab)
            Issue.record("A misquote was accepted.")
        } catch {
            let text = StudioSession.describePromptError(error)
            #expect(FailureExplanation.of(text)?.what.contains("not in the form Studio needs") == true)
        }
        #expect(await lab.requests.count == 2)
        let saved = try ProductionProject.open(at: root).plan(sceneID: scene.id, shot: scene.shots[3], scene: scene)
        #expect(saved.writtenShot == Self.evening[3])
    }

    @Test func aShotWithNothingAroundItHasNoCheck() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, scene) = try film(at: root, ["MARA ties up the boat."])
        #expect(try await check(0, of: scene, in: project, session: .withLab(film: project)) == nil)
    }

    @Test func theButtonSaysWhatItComparesAndWhyItCannotRun() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, scene) = try film(at: root, Self.evening)
        let session = StudioSession.withLab(.ownServer, film: project)
        session.customBaseURL = ""
        let view = ShotWordingCheckView(
            session: session, film: FilmFacts(project: project),
            place: FactPlace(scene: scene.id, shot: scene.shots[1].id), name: "Shot 2", words: Self.evening[1]
        )
        let controls = ShotControls(content: view)
        defer { controls.close() }
        try await controls.requireText("Check shot wording")
        try await controls.requireText(#require(session.promptModelUnavailableReason(for: .checkWording)))
        session.choosePromptModel(.anthropic)
        try await controls.requireText("Compares this shot with Shot 1 and Shot 3. Sends their text to the model "
            + "chosen under Models. Charges may apply.")
    }
}
