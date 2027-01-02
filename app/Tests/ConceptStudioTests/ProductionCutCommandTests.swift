import AVFoundation
@testable import ConceptStudio
import Foundation
import Testing

/// Choosing, trimming and exporting from Terminal, on one take used twice.
@MainActor struct ProductionCutCommandTests {
    private struct Row: Equatable {
        let id: String
        let take: String
        let source: Range<Int>
        let timeline: Range<Int>
    }

    private struct Scene {
        let revision: String
        let durationFrames: Int
        let rows: [Row]
    }

    private func scene(_ object: Any?) throws -> Scene {
        let scene = try #require(object as? [String: Any])
        let rows = try #require(scene["placements"] as? [[String: Any]]).map { item in
            try Row(
                id: #require(item["id"] as? String), take: #require(item["takeID"] as? String),
                source: #require(item["inFrame"] as? Int) ..< #require(item["outFrameExclusive"] as? Int),
                timeline: #require(item["timelineStartFrame"] as? Int)
                    ..< #require(item["timelineEndFrameExclusive"] as? Int)
            )
        }
        #expect(scene["frameRate"] as? Int == 24)
        return try Scene(
            revision: #require(scene["revision"] as? String),
            durationFrames: #require(scene["durationFrames"] as? Int), rows: rows
        )
    }

    private func object(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func inspect(_ folder: URL) async throws -> Scene {
        let project = try await object(ProductionCommand.run(["inspect", folder.path]))
        return try scene((project["scenes"] as? [Any])?.first)
    }

    private func exported(_ f: ProductionMovieFixture.RepeatedTake, _ more: [String] = []) async throws -> [Int] {
        let out = f.project.directory.appendingPathComponent("export-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let path = try await ProductionCommand.run(
            ["export", f.project.directory.path, "--scene", f.sceneID, "--out", out.path] + more
        )
        return try await ProductionMovieFixture.frameNumbers(URL(fileURLWithPath: path))
    }

    private func movies(in folder: URL) -> [String] {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects ?? []
        return files.compactMap { ($0 as? URL)?.path }.filter { $0.contains("/export-") && $0.hasSuffix(".mov") }
    }

    @Test func inspectionSeparatesSourceFramesFromTimelineFramesForATakeUsedTwice() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let scene = try await inspect(root)
        let take = f.chosen.uuidString
        #expect(scene.rows == [
            Row(id: f.first.uuidString, take: take, source: 2 ..< 6, timeline: 0 ..< 4),
            Row(id: f.second.uuidString, take: take, source: 1 ..< 3, timeline: 4 ..< 6),
        ])
        #expect(scene.durationFrames == 6)
        #expect(try scene.revision == f.project.edit(for: f.sceneID).revision())
        #expect(try await exported(f) == [2, 3, 4, 5, 1, 2])
    }

    @Test func trimmingOnePlacementByIDChangesOnlyThatPlacementAndTheExportFollows() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let before = try await inspect(root)
        let trim = [
            "trim", root.path, "--scene", f.sceneID, "--placement", f.second.uuidString,
            "--in-frame", "0", "--out-frame-exclusive", "3",
        ]
        let preview = try await object(ProductionCommand.run(trim + ["--dry-run"]))
        #expect(preview["saved"] as? Bool == false)
        #expect(try scene(preview["scene"]).rows.map(\.timeline) == [0 ..< 4, 4 ..< 7])
        #expect(try await inspect(root).revision == before.revision)

        let change = try await object(ProductionCommand.run(trim + ["--revision", before.revision]))
        #expect(change["saved"] as? Bool == true)
        #expect(change["previousRevision"] as? String == before.revision)
        let after = try scene(change["scene"])
        #expect(after.rows.map(\.id) == before.rows.map(\.id))
        #expect(after.rows.map(\.source) == [2 ..< 6, 0 ..< 3])
        #expect(after.rows.map(\.timeline) == [0 ..< 4, 4 ..< 7])
        #expect(after.durationFrames == 7 && after.revision != before.revision)

        // A new process sees the same cut, and the movie holds exactly those frames.
        let reopened = try await inspect(root)
        #expect(reopened.rows == after.rows && reopened.revision == after.revision)
        let saved = try ProductionProject.open(at: root).edit(for: f.sceneID).placements
        #expect(saved.map(\.inFrame) == [2, nil] && saved.map(\.outFrameExclusive) == [6, 3])
        #expect(try await exported(f, ["--revision", after.revision]) == [2, 3, 4, 5, 0, 1, 2])
    }

    @Test func aStaleRevisionStopsTrimChooseAndExportWithoutWriting() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let old = try await inspect(root).revision
        let base = [root.path, "--scene", f.sceneID]
        let trim = ["trim"] + base + [
            "--placement",
            f.first.uuidString,
            "--in-frame",
            "3",
            "--out-frame-exclusive",
            "5",
        ]
        _ = try await ProductionCommand.run(trim)
        let bytes = try Data(contentsOf: f.project.editURL(for: f.sceneID))
        let stale = ["--revision", old]
        let choose = ["choose"] + base + ["--shot", f.shotID, "--take", f.unused.uuidString, "--accept-moved-trims"]
        let out = root.appendingPathComponent("export-stale")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for command in [trim + stale, choose + stale, ["export"] + base + ["--out", out.path] + stale] {
            await #expect(throws: FilmConflict.self) { _ = try await ProductionCommand.run(command) }
        }
        #expect(try Data(contentsOf: f.project.editURL(for: f.sceneID)) == bytes)
        #expect(movies(in: root).isEmpty)
    }

    @Test func trimRefusesFramesTheTakeDoesNotHaveAndPlacementsTheCutDoesNotHave() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let bytes = try Data(contentsOf: f.project.editURL(for: f.sceneID))
        let base = ["trim", root.path, "--scene", f.sceneID, "--placement"]
        let id = f.first.uuidString
        for arguments in [
            [id, "--in-frame", "0", "--out-frame-exclusive", "10"],
            [id, "--in-frame", "4", "--out-frame-exclusive", "4"],
            [id, "--in-frame", "-1", "--out-frame-exclusive", "4"],
            [id, "--in-frame", "one", "--out-frame-exclusive", "4"],
            [UUID().uuidString, "--in-frame", "0", "--out-frame-exclusive", "4"],
            [id, "--in-frame", "0"],
        ] {
            await #expect(throws: StudioError.self) { _ = try await ProductionCommand.run(base + arguments) }
        }
        #expect(try Data(contentsOf: f.project.editURL(for: f.sceneID)) == bytes)
        // The whole take is allowed, and is saved the way the editor saves it.
        _ = try await ProductionCommand.run(base + [id, "--in-frame", "0", "--out-frame-exclusive", "9"])
        let saved = try #require(try f.project.edit(for: f.sceneID).placements.first)
        #expect(saved.inFrame == nil && saved.outFrameExclusive == nil)
    }

    @Test func choosingAnotherTakeMovesBothPlacementsOnlyAfterTheMovedTrimsAreAccepted() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let before = try await inspect(root)
        let bytes = try Data(contentsOf: f.project.editURL(for: f.sceneID))
        let choose = ["choose", root.path, "--scene", f.sceneID, "--shot", f.shotID, "--take", f.unused.uuidString]

        // The four-frame take cannot hold frames 2–5, so the app would ask. So does the command.
        do {
            _ = try await ProductionCommand.run(choose)
            Issue.record("A choice that moves trims was saved without being accepted.")
        } catch {
            #expect(StudioSession.describe(error).contains("Placement 1: frames 2–5 → 2–3."))
        }
        let preview = try await object(ProductionCommand.run(choose + ["--dry-run"]))
        #expect(preview["saved"] as? Bool == false)
        #expect(try scene(preview["scene"]).rows.map(\.source) == [2 ..< 4, 1 ..< 3])
        #expect(try Data(contentsOf: f.project.editURL(for: f.sceneID)) == bytes)

        let change = try await object(ProductionCommand.run(choose + ["--accept-moved-trims"]))
        // The app's confirmation names every trimmed placement of the shot, including one that stays put.
        #expect(change["movedTrims"] as? [String] == [
            "Placement 1: frames 2–5 → 2–3.", "Placement 2: frames 1–2 → 1–2.",
        ])
        let after = try scene(change["scene"])
        #expect(after.rows.map(\.id) == before.rows.map(\.id))
        #expect(after.rows.map(\.take) == [f.unused.uuidString, f.unused.uuidString])
        #expect(after.rows.map(\.source) == [2 ..< 4, 1 ..< 3] && after.rows.map(\.timeline) == [0 ..< 2, 2 ..< 4])
        #expect(try await inspect(root).rows == after.rows)
        #expect(try await exported(f) == [10, 11, 9, 10])
    }

    @Test func chooseRefusesATakeThatIsNotADeliveredMovieOfThatShot() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let bytes = try Data(contentsOf: f.project.editURL(for: f.sceneID))
        let base = ["choose", root.path, "--scene", f.sceneID]
        for arguments in [
            ["--shot", f.shotID, "--take", UUID().uuidString],
            ["--shot", f.shotID, "--take", "four"],
            ["--shot", UUID().uuidString, "--take", f.unused.uuidString],
        ] {
            await #expect(throws: (any Error).self) { _ = try await ProductionCommand.run(base + arguments) }
        }
        #expect(try Data(contentsOf: f.project.editURL(for: f.sceneID)) == bytes)
    }

    @Test func equalEditsHaveOneRevisionWhateverOrderTheirFileWasWrittenIn() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await ProductionMovieFixture.repeatedTake(at: root)
        let edit = try f.project.edit(for: f.sceneID)
        let encoder = JSONEncoder()
        var revisions: Set<String> = []
        for formatting in [JSONEncoder.OutputFormatting.sortedKeys, .prettyPrinted, []] {
            encoder.outputFormatting = formatting
            try revisions.insert(JSONDecoder().decode(SceneEdit.self, from: encoder.encode(edit)).revision())
        }
        #expect(revisions.count == 1)
        var changed = edit
        changed.placements[1].inFrame = 0
        #expect(try changed.revision() != edit.revision())
    }
}
