@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Links between a script and a film whose two scenes have the same name. One shot is used twice in the cut.
@MainActor struct ScreenplayLinkTests {
    struct Film {
        let folder = temporaryTestDirectory()
        let take: ProductionMovieFixture.RepeatedTake
        let twin: PrevisScene
        var project: ProductionProject

        @MainActor init() async throws {
            take = try await ProductionMovieFixture.repeatedTake(at: folder)
            project = try ProductionProject.open(at: folder)
            twin = try project.createScene(named: "Repeated take")
            try project.addScreenplay(from: ScreenplayTests.fixture)
        }

        var script: ProductionScreenplay {
            get throws { try #require(try project.screenplay()) }
        }

        var shot: ScreenplayLinks.Target {
            .init(sceneID: take.sceneID, shotID: take.shotID)
        }

        func link(_ index: Int, to targets: [ScreenplayLinks.Target]) throws {
            let original = try script
            var updated = original
            updated.link(index, to: targets)
            try project.saveScreenplay(updated, replacing: original)
        }

        func rewrite(_ change: (String) -> String) throws {
            let url = folder.appendingPathComponent("Screenplay/Which Knock.fountain")
            try change(String(contentsOf: url, encoding: .utf8)).write(to: url, atomically: true, encoding: .utf8)
        }

        func ask(_ options: String...) async throws -> [String: Any] {
            let json = try await ProductionCommand.run(["script", folder.path] + options)
            return try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        }

        func passages(_ options: String...) async throws -> [[String: Any]] {
            let json = try await ProductionCommand.run(["script", folder.path] + options)
            let answer = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
            return try #require(answer?["passages"] as? [[String: Any]])
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// Every file of the film with its bytes, apart from its Undo, so a test can say that nothing else changed.
    private func files(_ folder: URL) throws -> [String: Data] {
        let all = FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []
        return try all.filter { !$0.hasPrefix(ProjectAppState.folderName) }.reduce(into: [:]) { result, path in
            let url = folder.appendingPathComponent(path)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return }
            result[path] = try Data(contentsOf: url)
        }
    }

    @Test func linkingTheMiddleKnockLeavesTheOthersAndTheFilmAlone() async throws {
        let film = try await Film()
        defer { film.remove() }
        let before = try files(film.folder)
        #expect(try before["Screenplay/Which Knock.fountain"] == Data(contentsOf: ScreenplayTests.fixture))
        let knocks = try film.script.script.search("KNOCK")
        try film.link(knocks[1], to: [film.shot])

        let reopened = try #require(try ProductionProject.open(at: film.folder).screenplay())
        #expect(knocks.map { reopened.targets(at: $0) } == [[], [film.shot], []])
        #expect(reopened.passages(for: film.take.sceneID, shot: film.take.shotID) == [knocks[1]])
        #expect(reopened.passages(for: film.twin.id).isEmpty)
        var after = try files(film.folder)
        after["screenplay.json"] = before["screenplay.json"]
        #expect(after == before)
    }

    @Test func terminalGivesBothPlacementsOfTheLinkedShotAndTheGaps() async throws {
        let film = try await Film()
        defer { film.remove() }
        let knocks = try film.script.script.search("KNOCK")
        try film.link(knocks[1], to: [film.shot])
        let found = try await film.passages("--find", "knock")
        #expect(found.map { $0["coverage"] as? String } == [nil, "in_cut", nil])
        #expect(found.map { $0["line"] as? Int } == [9, 23, 39])
        let link = try #require((found[1]["links"] as? [[String: Any]])?.first)
        #expect(link["chosenTakeID"] as? String == film.take.chosen.uuidString)
        let cut = try film.project.edit(for: film.take.sceneID).revision()
        #expect(link["cutRevision"] as? String == cut)
        let placements = try #require(link["placements"] as? [[String: Any]])
        #expect(placements.map { $0["id"] as? String } == [film.take.first, film.take.second].map(\.uuidString))
        #expect(placements.map { $0["timelineStartFrame"] as? Int } == [0, 4])
        #expect((found[1]["before"] as? [[String: Any]])?.last?["text"] as? String == "BLACK.")

        let id = try #require(found[1]["id"] as? String)
        #expect(try await film.passages("--passage", id, "--nearby", "0").first?["line"] as? Int == 23)
        let shown = try await film.passages("--scene", film.take.sceneID, "--shot", film.take.shotID)
        #expect(shown.map { $0["id"] as? String } == [id])
        #expect(try await film.passages("--scene", film.twin.id).isEmpty)
    }

    @Test func aHeadingGivesItsScenesToTheWordsUnderItAndNoFurther() async throws {
        let film = try await Film()
        defer { film.remove() }
        let script = try film.script.script
        let headings = script.passages.indices.filter { script.passages[$0].kind == .heading }
        try film.link(headings[2], to: [.init(sceneID: film.twin.id)])
        let under = try await film.passages("--scene", film.twin.id)
        // The first heading has the same words and stays out of it.
        #expect(under.compactMap { $0["line"] as? Int }.min() == script.passages[headings[2]].line)
        #expect(under.count == script.passages(under: headings[2]).count)
        #expect(under.allSatisfy { $0["coverage"] as? String == "scene_only" })
        let outline = try #require(try await film.ask()["headings"] as? [[String: Any]])
        #expect(outline.map { ($0["scenes"] as? [[String: Any]])?.first?["id"] as? String } == [nil, nil, film.twin.id])
    }

    @Test func aDoubtfulLinkPointsNowhereAndTheOldScriptBringsItBack() async throws {
        let film = try await Film()
        defer { film.remove() }
        let knocks = try film.script.script.search("KNOCK")
        try film.link(knocks[1], to: [film.shot])
        let old = film.folder.appendingPathComponent("Screenplay/Which Knock.fountain")
        let original = try Data(contentsOf: old)
        let id = try film.script.script.passages[knocks[1]].id
        let edit = try film.project.edit(for: film.take.sceneID)

        try film.rewrite { $0.replacing("Rain on the window.", with: "KNOCK.\n\nRain on the window.")
            .replacing("BLACK.\n\nKNOCK.", with: "BLACK.\n\nKNOCK.\n\nKNOCK.")
        }
        let found = try await film.passages("--find", "KNOCK")
        #expect(found.count == 5)
        #expect(found.allSatisfy { $0["coverage"] == nil })
        let review = try #require(try await film.ask()["linksToReview"] as? [[String: Any]])
        #expect(review.map { $0["text"] as? String } == ["KNOCK."])
        #expect(review.first?["heading"] as? String == "INT. LIGHTHOUSE STAIRS - NIGHT")
        await #expect(throws: (any Error).self) { try await film.passages("--passage", id) }

        // A new link doesn't disturb the old one, and the old script brings the old one back.
        try film.link(2, to: [.init(sceneID: film.twin.id)])
        #expect(try film.script.needingReview.count == 1)
        try original.write(to: old)
        #expect(try film.script.targets(at: knocks[1]) == [film.shot])
        #expect(try film.project.edit(for: film.take.sceneID) == edit)
    }

    @Test func changingSeveralPassagesTogetherKeepsWhatWasDifferent() async throws {
        let film = try await Film()
        defer { film.remove() }
        let twin = ScreenplayLinks.Target(sceneID: film.twin.id, shotID: film.twin.shots[0].id)
        let whole = ScreenplayLinks.Target(sceneID: film.twin.id)
        var script = try film.script
        script.link(1, to: [film.shot])
        script.link(2, to: [twin])
        script.change(1 ... 3, adding: [whole], removing: [twin])
        #expect((1 ... 3).map { script.targets(at: $0) } == [[film.shot, whole], [whole], [whole]])
        script.change(1 ... 3, adding: [], removing: [whole])
        #expect(script.record.links.count == 1)
    }

    @Test func savingOverSomebodyElsesLinksIsRefused() async throws {
        let film = try await Film()
        defer { film.remove() }
        let stale = try film.script
        try film.link(4, to: [film.shot])
        var updated = stale
        updated.link(5, to: [film.shot])
        #expect(throws: (any Error).self) { try film.project.saveScreenplay(updated, replacing: stale) }
        #expect(try film.script.record.links.count == 1)
    }

    @Test func playingALinkedShotLeavesOutTheRestOfTheCut() async throws {
        let film = try await Film()
        defer { film.remove() }
        // Another shot between the two uses of the linked one, with a movie of its own.
        var scene = try #require(film.project.scenes.first { $0.id == film.take.sceneID })
        var other = scene.shots[0]
        other.id = UUID().uuidString
        scene.shots.append(other)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: film.project.shotsURL(for: scene.id)
        )
        let project = try ProductionProject.open(at: film.folder)
        let take = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: other.id, frames: 4
        )
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: other.id, takeID: take.id))
        let edit = try project.edit(for: scene.id)
        var placements = edit.placements.filter { $0.shotID == film.take.shotID }
        placements.insert(.init(placementID: UUID(), shotID: other.id), at: 1)
        try project.updatePlacements(for: scene.id, edit: edit, placements: placements)

        let read = try await ScreenplayCoverage(project, scenes: [scene.id]).scenes[scene.id]
        let section = try #require(read?.section(of: [film.take.shotID]))
        let movie = try await SceneExport.write(
            section, mode: .movie, codec: .proRes, gainDB: 0, allowGaps: false, to: film.folder
        )
        #expect(try await ProductionMovieFixture.frameNumbers(movie) == [2, 3, 4, 5, 1, 2])
        #expect(read?.section(of: ["gone"]) == nil)
        // Until a scene has been read, a good link must not look like a missing one.
        #expect(ScreenplayCoverage().state(for: [film.shot]) == nil)
    }

    @Test func whatIsPlannedIsCountedApartFromWhatTheCutPlays() async throws {
        let film = try await Film()
        defer { film.remove() }
        let script = try film.script.script
        let stairs = script.search("LIGHTHOUSE STAIRS")[0]
        try film.link(stairs, to: [.init(sceneID: film.take.sceneID)])
        try film.link(script.search("KNOCK")[1], to: [film.shot])
        // A shot of another scene with no place in any cut, for a line under the same heading.
        let twin = ScreenplayLinks.Target(sceneID: film.twin.id, shotID: film.twin.shots[0].id)
        try film.link(script.search("candle")[0], to: [twin])
        let headings = try #require(try await film.ask()["headings"] as? [[String: Any]])
        let counts = ["passagesInCut", "passagesPlanned", "passagesWithoutShot"].map { headings[1][$0] as? Int }
        #expect(counts == [1, 1, 4])
        #expect(headings[0]["passagesWithoutShot"] as? Int == 4)

        // Review shows one scene, and a shot elsewhere covers nothing in it.
        let coverage = try await ScreenplayCoverage(film.project, scenes: [film.take.sceneID, film.twin.id])
        let under = script.passages(under: stairs)
        let tally = try ScreenplayTally(under, in: film.script, coverage: coverage, scene: film.take.sceneID)
        #expect((tally.inCut.count, tally.planned.count, tally.withoutShot.count) == (1, 0, 5))
    }

    @Test func aPassagePlaysFromTheFirstPlacementThatHasAMovie() async throws {
        let film = try await Film()
        defer { film.remove() }
        func first() async throws -> Int? {
            try await ScreenplayCoverage(film.project, scenes: [film.take.sceneID]).row(for: film.shot)?
                .firstPlayingFrame
        }
        #expect(try await first() == 0)
        // A trim past the end of the take leaves the first placement with nothing to play.
        let edit = try film.project.edit(for: film.take.sceneID)
        var placements = edit.placements
        placements[0].inFrame = 900
        placements[0].outFrameExclusive = 910
        try film.project.updatePlacements(for: film.take.sceneID, edit: edit, placements: placements)
        #expect(try #require(try await first()) > 0)
    }

    @Test func aNewTrimChangesWhatThePlayerIsShowing() async throws {
        let film = try await Film()
        defer { film.remove() }
        func content() async throws -> [String]? {
            let scene = film.take.sceneID
            return try await ScreenplayCoverage(film.project, scenes: [scene]).scenes[scene]?
                .content(of: [film.take.shotID])
        }
        let before = try await content()
        #expect(try await content() == before)
        let edit = try film.project.edit(for: film.take.sceneID)
        var placements = edit.placements
        placements[0].inFrame = (placements[0].inFrame ?? 0) + 1
        try film.project.updatePlacements(for: film.take.sceneID, edit: edit, placements: placements)
        #expect(try await content() != before)
    }

    @Test func aRemovedShotIsReportedAndItsWordsAreNotCovered() async throws {
        let film = try await Film()
        defer { film.remove() }
        try film.link(3, to: [.init(sceneID: film.take.sceneID, shotID: "gone"), .init(sceneID: "gone")])
        let passage = try #require(try await film.passages("--all").first { $0["linkID"] != nil })
        #expect(passage["coverage"] as? String == "missing")
        #expect((passage["links"] as? [[String: Any]])?.allSatisfy { $0["problem"] is String } == true)

        // Only the missing ones are offered for removal, and removing one leaves a good link beside it.
        let gone = ScreenplayLinks.Target(sceneID: film.take.sceneID, shotID: "gone")
        try film.link(3, to: [film.shot, .init(sceneID: film.take.sceneID), gone])
        var script = try film.script
        #expect(script.missing(from: film.project.scenes, in: 3 ... 3) == [gone])
        script.change(3 ... 3, adding: [], removing: [gone])
        #expect(script.targets(at: 3) == [film.shot, .init(sceneID: film.take.sceneID)])
    }

    @Test func aFilmWithoutAScriptIsAsItWasAndTwoScriptsAreAChoice() async throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try ProductionProject.create(at: folder, name: "Silent")
        _ = try project.createScene(named: "One")
        let before = try files(folder)
        let desk = ScreenplayDesk()
        desk.open(project)
        #expect(!desk.isPresent)
        await #expect(throws: (any Error).self) { try await ProductionCommand.run(["script", folder.path]) }
        #expect(try files(folder) == before)

        try project.addScreenplay(from: ScreenplayTests.fixture)
        let second = folder.appendingPathComponent("Screenplay/Draft two.fountain")
        try Data("INT. ELSEWHERE - DAY".utf8).write(to: second)
        #expect(try project.screenplay()?.name == "Which Knock.fountain")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("screenplay.json"))
        desk.reload(project)
        #expect(desk.screenplay == nil && desk.problem != nil && desk.files.count == 2)
        try project.useScreenplay("Screenplay/Draft two.fountain")
        #expect(try project.screenplay()?.script.passages.count == 1)
        // A different file with a name already in use is never written over.
        let other = folder.appendingPathComponent("Which Knock.fountain")
        try Data("Different.".utf8).write(to: other)
        #expect(throws: (any Error).self) { try project.addScreenplay(from: other) }
    }

    @Test func theWindowGoesFromTheShotToItsWordsAndBackToTheSamePlacement() async throws {
        let film = try await Film()
        defer { film.remove() }
        let knock = try film.script.script.search("KNOCK")[1]
        try film.link(knock, to: [film.shot])
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = try ProductionProject.open(at: film.folder)
        session.openScene(film.twin.id)
        #expect(session.passagesForOpenShot.isEmpty)
        session.openScene(film.take.sceneID, shotID: film.take.shotID)
        session.showInScript()
        #expect(session.workspace == .screenplay(film.project.id))
        #expect(session.screenplay.selection == knock ... knock)

        session.openCut(film.take.sceneID, on: film.take.second)
        #expect(session.workspace == .sceneEdit(film.project.id, film.take.sceneID))
        #expect(session.screenplay.takePlacement() == film.take.second)
        #expect(session.screenplay.takePlacement() == nil)
        session.selectScreenplay()
        #expect(session.screenplay.selection == knock ... knock)
    }
}
