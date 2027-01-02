@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

/// One search box for the film: what it finds, and where a result takes the director.
@MainActor struct FilmSearchTests {
    @Test func wordsAreFoundWhereTheyWereWrittenAndAResultGoesThere() async throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = try await ProductionMovieFixture.repeatedTake(at: folder)
        var project = film.project
        let scene = try #require(project.scenes.first)
        let shot = try #require(scene.shots.first)
        var plan = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
        plan.writtenShot = "Amára’s coat is soaked at the door."
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        try project.addVerdict(
            .rejected, reason: "The umbrella turns green.", sceneID: scene.id,
            take: project.take(sceneID: scene.id, shotID: shot.id, id: film.unused)
        )
        var coat = project.newAsset(name: "Raincoat", role: .outfit)
        coat.description = "Yellow oilskin with brass toggles."
        try project.storeAsset(coat)
        try project.addScreenplay(from: ScreenplayTests.fixture)
        let script = try #require(try project.screenplay()?.script)
        let heading = try #require(script.passages.firstIndex { $0.kind == .heading })

        let session = makeTestSession()
        session.production = project
        let corpus = await session.searchCorpus()
        #expect(corpus.unread == 0)
        let takes = SearchTarget.take(scene.id, shot.id, film.unused)

        // Case, accents, the shape of an apostrophe, parts of words and their order make no difference.
        #expect(corpus.find("SOAK amara's").map(\.target) == [.shot(scene.id, shot.id)])
        let rejected = try #require(corpus.find("brella gre").first)
        #expect(rejected.target == takes)
        #expect(rejected.excerpt == "Rejected: The umbrella turns green.")
        #expect(rejected.document.place == "\(scene.name) › \(shot.name) › Take 2")
        #expect(corpus.find("oilskin brass").map(\.target) == [.world(coat.id)])
        #expect(corpus.find(script.passages[heading].text).map(\.target).contains(
            .passage(script.passages[heading].id)
        ))
        // Every word has to be there.
        #expect(corpus.find("umbrella purple").isEmpty)

        session.go(to: takes)
        #expect(session.workspace == .sceneShots(project.id, scene.id))
        #expect(session.shotStep == .takes)
        #expect(session.shown.takeToShow == .init(scene: scene.id, shot: shot.id, take: film.unused))
        session.go(to: .world(coat.id))
        #expect(session.workspace == .castWorld(project.id))
        #expect(session.shown.castToShow == coat.id)
        session.go(to: .passage(script.passages[heading].id))
        #expect(session.workspace == .screenplay(project.id))
        #expect(session.screenplay.selection == heading ... heading)
        session.go(to: .blockout(scene.id, shot.id))
        #expect(session.editingBlockout)
    }

    @Test func captionsOfTheSetsAFilmUsesAreFound() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let adapter = root.appendingPathComponent("Nora", isDirectory: true)
        let set = try StudioProject.create(at: adapter)
        let picture = set.imagesDirectory.appendingPathComponent("porch.png")
        try Data([1]).write(to: picture)
        try "A woman waits on a wooden porch.".write(
            to: set.imagesDirectory.appendingPathComponent("porch.txt"), atomically: true, encoding: .utf8
        )
        let library = makeLocalAdapterLibrary(in: root)
        let entry = try library.register(adapter)
        var film = try ProductionProject.create(at: root.appendingPathComponent("Film", isDirectory: true))
        var person = film.newAsset(name: "Nora", role: .character)
        person.adapterID = entry.id
        try film.storeAsset(person)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults, secrets: MemorySecretStore(), adapterLibrary: library,
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.production = film

        let found = await session.searchCorpus().find("porch wood")

        #expect(found.map(\.target) == [.caption(adapter: entry.id, image: "porch.png")])
        #expect(found.first?.document.place == "Nora › porch.png")
    }
}
