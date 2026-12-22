@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Which words a cut's subtitles use when the shot, the take and a repair disagree.
@MainActor struct SceneSpokenLinesTests {
    private func setup(_ f: ProductionMovieFixture.RepeatedTake, saying line: String, at frame: Int) throws {
        let scene = try #require(f.project.scenes.first)
        var shot = try #require(scene.shots.first)
        shot.dialogue = [DialogueLine(id: "line", startFrame: frame, text: line)]
        var take = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: f.chosen)
        take.setup = try TakeSetup(
            shot: shot, blocking: #require(scene.pinnedBlocking(for: shot.id)), plan: ShotPlan()
        )
        try f.project.saveTake(take, sceneID: f.sceneID)
    }

    private func spoken(_ f: ProductionMovieFixture.RepeatedTake, today line: String) throws -> SceneSpokenLines {
        var scene = try #require(f.project.scenes.first)
        scene.shots[0].dialogue = [DialogueLine(id: "line", startFrame: 0, text: line)]
        return try f.project.spokenLines(in: scene, edit: f.project.edit(for: f.sceneID))
    }

    @Test func subtitlesUseTheLinesTheTakeWasMadeFromAndSayWhenTheyCannot() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        // The take kept no lines, so today's are used and its shot is named.
        let older = try spoken(f, today: "Rewritten since")
        #expect(older.lines[f.first]?.map(\.text) == ["Rewritten since"])
        #expect(older.borrowed == [f.project.scenes.first?.shots.first?.name])

        try setup(f, saying: "As it was performed", at: 1)
        let kept = try spoken(f, today: "Rewritten since")
        #expect(kept.borrowed.isEmpty)
        for placement in [f.first, f.second] {
            #expect(kept.lines[placement]?.map(\.text) == ["As it was performed"])
            #expect(kept.lines[placement]?.map(\.start) == [FrameGrid.time(ofFrame: 1)])
        }
    }

    @Test func aRepairedLineReplacesTheWordsItReplacedInTheSound() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        try setup(f, saying: "The first reading", at: 1)
        let spokenTake = try await ProductionMovieFixture.deliver(
            in: f.project, sceneID: f.sceneID, shotID: f.shotID, frames: 9, dialogue: true
        )
        var repaired = spokenTake
        repaired.parentTakeID = f.chosen
        repaired.repair = try TakeRepair(
            operation: .dialogue, frames: 0 ..< 6, output: #require(spokenTake.playableOutput),
            change: "The better reading", region: nil
        )
        try f.project.saveTake(repaired, sceneID: f.sceneID)
        var edit = try f.project.edit(for: f.sceneID)
        edit.chosenTakeByShot[f.shotID] = repaired.id.uuidString
        let lines = try f.project.spokenLines(in: #require(f.project.scenes.first), edit: edit)
        #expect(lines.lines[f.first] == [SceneSubtitles.Line("The better reading", start: 0, spoken: 0.25)])
        #expect(lines.borrowed.isEmpty)
    }

    @Test func terminalExportsSubtitlesBesideTheMovieOnlyWhenSomebodySpeaks() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let out = root.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let export = ["export", root.path, "--scene", f.sceneID, "--out", out.path, "--subtitles"]
        await #expect(throws: StudioError.self) { _ = try await ProductionCommand.run(export) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)

        try setup(f, saying: "Go.", at: 2)
        let paths = try await ProductionCommand.run(export).split(separator: "\n").map(String.init)
        #expect(paths.count == 2 && paths.allSatisfy { FileManager.default.fileExists(atPath: $0) })
        // The line runs from frame 2 to the end of the nine-frame take. The first placement plays frames 2–5 of
        // it, which is most of the line. The second plays only one frame of it.
        #expect(try String(contentsOfFile: #require(paths.last), encoding: .utf8)
            == "1\n00:00:00,000 --> 00:00:00,167\nGo.\n")
    }
}
