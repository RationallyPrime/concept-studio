import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// The whole film from two scenes whose numbered frames say which take each one came from.
@MainActor struct FilmCutTests {
    private struct Film {
        var project: ProductionProject
        /// Plays 2 3 4 5 1 2 of the nine-frame take.
        let first: SceneID
        /// Plays 8 9 10 11, the whole four-frame take.
        let second: SceneID
    }

    private func film(at root: URL) async throws -> Film {
        let repeated = try await ProductionMovieFixture.repeatedTake(at: root)
        var project = repeated.project
        let scene = try project.createScene(named: "Morning")
        let shot = try #require(scene.shots.first)
        let take = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 4
        )
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: take.id))
        if try project.edit(for: scene.id).placements.isEmpty {
            try project.addToScene(shotID: shot.id, sceneID: scene.id)
        }
        return Film(project: project, first: repeated.sceneID, second: scene.id)
    }

    @Test func theFilmPlaysAndExportsEverySceneInStoryOrder() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await film(at: root)
        let out = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let command = ["export", root.path, "--out", out.path]
        let forwards = try await ProductionCommand.run(command)
        #expect(try await ProductionMovieFixture.frameNumbers(URL(fileURLWithPath: forwards))
            == [2, 3, 4, 5, 1, 2, 8, 9, 10, 11])

        try f.project.moveScene(f.second, before: f.first)
        let cut = try await f.project.resolveFilm()
        #expect(cut.sections.map(\.id) == [f.second, f.first] && cut.sections.map(\.number) == [1, 2])
        #expect(cut.sections.map(\.start) == [.zero, TakeReviewTiming.shotTime(4)])
        #expect(cut.section(at: TakeReviewTiming.shotTime(3))?.id == f.second)
        #expect(cut.section(at: TakeReviewTiming.shotTime(4))?.id == f.first)
        #expect(cut.cut.placements.first?.name.hasPrefix("Morning · ") == true && cut.missing.isEmpty)
        let backwards = try await f.project.export(cut, codec: .h264, subtitles: false, to: out)
        #expect(backwards.pathExtension == "mp4")
        #expect(try await ProductionMovieFixture.frameNumbers(backwards) == [8, 9, 10, 11, 2, 3, 4, 5, 1, 2])
        // Each scene keeps the lineage receipt it would have had on its own.
        for scene in [f.first, f.second] {
            let receipts = root.appendingPathComponent("scenes/\(scene)/exports")
            #expect(try !FileManager.default.contentsOfDirectory(atPath: receipts.path).isEmpty)
        }
    }

    @Test func unfinishedScenesAreNamedAndNeverDroppedSilently() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await film(at: root)
        _ = try f.project.createScene(named: "Station")
        let without = try await f.project.resolveFilm()
        #expect(without.leftOut.map(\.name) == ["Station"] && without.sections.count == 2)
        // Nobody reads a notice in Terminal, so the command stops instead.
        await #expect(throws: StudioError.self) {
            _ = try await ProductionCommand.run(["export", root.path, "--out", root.path])
        }

        let station = try #require(f.project.scenes.last)
        try f.project.addToScene(shotID: #require(station.shots.first?.id), sceneID: station.id)
        let planned = try await f.project.resolveFilm()
        #expect(planned.leftOut.isEmpty && planned.missing.count == 1)
        #expect(planned.missing.first?.hasPrefix("Station · ") == true)
        await #expect(throws: (any Error).self) {
            _ = try await f.project.export(planned, codec: .h264, subtitles: false, to: root)
        }
    }

    @Test func theFilmTakesTheShapeMostOfItsTimeHas() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var f = try await film(at: root)
        let plan = f.project.shotsURL(for: f.second)
        var document = try JSONDecoder().decode(ShotsDocument.self, from: Data(contentsOf: plan))
        document.scenes[0].shots[0].canvas = ShotCanvas(width: 1024, height: 576)
        try ShotsDocumentFile.save(document, to: plan)
        try f.project.reloadScenes()
        let film = try await f.project.resolveFilm()
        let long = try #require(film.sections.first { $0.id == f.first })
        let short = try #require(film.sections.first { $0.id == f.second })
        #expect(film.cut.size == long.cut.size && film.cut.size != short.cut.size)
        #expect(!long.barred && short.barred)
        #expect(film.cut.placements.contains { $0.frame == nil })
        #expect(film.cut.placements.contains { $0.frame == short.cut.size })
    }
}
