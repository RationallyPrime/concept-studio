@testable import ConceptStudio
import Foundation
import ImageIO
import MCP
import Testing

/// Drives the connector the way an AI app does, over the protocol, on a film with one take used twice.
@MainActor struct StudioConnectorTests {
    @MainActor private final class Session {
        let folder = temporaryTestDirectory()
        let preferences = IsolatedDefaults()
        let client = Client(name: "test", version: "1")
        let film: ProductionMovieFixture.RepeatedTake
        private let server: Server

        init() async throws {
            film = try await ProductionMovieFixture.repeatedTake(at: folder)
            let recents = RecentProjects(preferences: preferences.defaults)
            try recents.remember(folder)
            server = await StudioConnector(recents: recents).makeServer()
            let (clientSide, serverSide) = InMemoryTransport.makePair()
            try await server.start(transport: serverSide)
            try await client.connect(transport: clientSide)
        }

        func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> CallTool.Result {
            try await client.callTool(name: tool, arguments: arguments)
        }

        func json(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> [String: Any] {
            let result = try await call(tool, arguments)
            let text = try #require(result.content.first?.textValue)
            #expect(result.isError != true, "\(text)")
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        func close() async {
            await client.disconnect()
            await server.stop()
            preferences.remove()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func withSession(_ body: @MainActor (Session) async throws -> Void) async throws {
        let session = try await Session()
        do { try await body(session) } catch {
            await session.close()
            throw error
        }
        await session.close()
    }

    @Test func anAgentFindsTheFilmTrimsItAndIsStoppedWhenItsReadingIsOld() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let films = try #require(try await session.json("list_films")["films"] as? [[String: Any]])
            let film = try #require(films.first?["film"] as? String)
            #expect(!film.contains(session.folder.lastPathComponent))
            let scenes = try #require(try await session.json("inspect_film", ["film": .string(film)])["scenes"]
                as? [[String: Any]])
            let sceneID = try #require(scenes.first?["id"] as? String)
            let scene = try await session.json("inspect_scene", ["film": .string(film), "scene": .string(sceneID)])
            let revision = try #require(scene["revision"] as? String)
            #expect(scenes.first?["revision"] as? String == revision)

            var trim: [String: Value] = [
                "film": .string(film), "scene": .string(sceneID), "revision": .string(revision),
                "placement": .string(session.film.second.uuidString), "in_frame": 0, "out_frame_exclusive": 3,
                "dry_run": true,
            ]
            let saved = { try session.film.project.edit(for: sceneID).placements.last?.outFrameExclusive }
            let before = try saved()
            #expect(try await session.json("trim_placement", trim)["saved"] as? Bool == false)
            #expect(try saved() == before)
            trim["dry_run"] = nil
            #expect(try await session.json("trim_placement", trim)["saved"] as? Bool == true)
            #expect(try saved() == 3)

            trim["out_frame_exclusive"] = 2
            #expect(try await session.call("trim_placement", trim).isError == true)
            #expect(try saved() == 3)
        }
    }

    @Test func choosingATakeThatMovesTrimsNamesTheArgumentThatAllowsIt() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let scene = session.film.sceneID
            var choose: [String: Value] = try [
                "film": .string(StudioConnector.id(for: session.folder.path)), "scene": .string(scene),
                "shot": .string(session.film.shotID), "take": .string(session.film.unused.uuidString),
                "revision": .string(session.film.project.edit(for: scene).revision()),
            ]
            let refused = try await session.call("choose_take", choose)
            #expect(refused.isError == true)
            #expect(refused.content.first?.textValue?.contains("accept_moved_trims") == true)
            choose["accept_moved_trims"] = true
            #expect(try await session.json("choose_take", choose)["saved"] as? Bool == true)
            #expect(try session.film.project.edit(for: scene).chosenTakeByShot[session.film.shotID]
                == session.film.unused.uuidString)
        }
    }

    @Test func theScreenplayToolFindsTheRightLineAndAnswersLikeTerminal() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let project = session.film.project
            try project.addScreenplay(from: ScreenplayTests.fixture)
            let original = try #require(try project.screenplay())
            var linked = original
            linked.link(
                original.script.search("KNOCK")[1],
                to: [.init(sceneID: session.film.sceneID, shotID: session.film.shotID)]
            )
            try project.saveScreenplay(linked, replacing: original)
            let film = Value.string(StudioConnector.id(for: session.folder.path))
            let answer = try await session.call("read_screenplay", ["film": film, "find": "knock"])
            let terminal = try await ProductionCommand.run(["script", session.folder.path, "--find", "knock"])
            #expect(answer.content.first?.textValue == terminal)
            let both = try await session.call("read_screenplay", ["film": film, "find": "a", "whole_script": true])
            #expect(both.isError == true)
            #expect(both.content.first?.textValue?.contains("whole_script") == true)
        }
    }

    @Test func viewingATakeReturnsTheFramesAskedFor() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let take: [String: Value] = [
                "film": .string(StudioConnector.id(for: session.folder.path)),
                "scene": .string(session.film.sceneID), "shot": .string(session.film.shotID),
                "take": .string(session.film.chosen.uuidString),
            ]
            let result = try await session.call("view_take", take.merging(["frames": [5, 2]]) { $1 })
            var frames: [Int] = []
            for case let .image(data, _, _, _) in result.content {
                try frames.append(Self.frameNumber(data))
            }
            #expect(frames == [5, 2])
            #expect(result.content.compactMap(\.textValue).suffix(2) == ["Frame 5", "Frame 2"])
            #expect(try await session.call("view_take", take.merging(["frames": [9]]) { $1 }).isError == true)
        }
    }

    @Test func aFilmStudioHasNotOpenedCannotBeReached() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let other = StudioConnector.id(for: session.folder.path + "-other")
            for film in [other, session.folder.path] {
                let result = try await session.call("inspect_film", ["film": .string(film)])
                #expect(result.isError == true)
            }
        }
    }

    @Test func anExportGoesToTheFilmsOwnFolderWithoutNamingItsPath() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let result = try await session.call("export_movie", [
                "film": .string(StudioConnector.id(for: session.folder.path)), "scene": .string(session.film.sceneID),
                "codec": "prores",
            ])
            let text = try #require(result.content.first?.textValue)
            #expect(result.isError != true, "\(text)")
            #expect(!text.contains(session.folder.path))
            let name = try #require(text.split(separator: "\n").last)
            let movie = session.folder.appendingPathComponent(String(name))
            #expect(try await ProductionMovieFixture.frameNumbers(movie) == [2, 3, 4, 5, 1, 2])
        }
    }

    @Test func anOutsideChangeReloadsOnlyTheOpenFilmAndCanBeUndone() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let studio = StudioSession(
                preferences: session.preferences.defaults, secrets: MemorySecretStore(),
                computeURL: session.folder.appendingPathComponent("compute.json")
            )
            studio.production = session.film.project
            studio.followOutsideEdit(Notification(name: OutsideEdit.saved, object: UUID().uuidString))
            #expect(studio.outsideEdits == 0)
            studio.followOutsideEdit(Notification(
                name: OutsideEdit.saved, object: session.film.project.id.uuidString
            ))
            #expect(studio.outsideEdits == 1)

            let scene = session.film.sceneID
            let shown = try session.film.project.edit(for: scene)
            let history = studio.editHistory(for: scene)
            #expect(!history.follow(shown))
            #expect(history.follow(nil), "A change during a load must start it again.")
            _ = try await session.json("trim_placement", [
                "film": .string(StudioConnector.id(for: session.folder.path)), "scene": .string(scene),
                "placement": .string(session.film.first.uuidString), "in_frame": 0, "out_frame_exclusive": 2,
                "revision": .string(shown.revision()),
            ])
            #expect(history.follow(shown))
            history.undo()
            #expect(try session.film.project.edit(for: scene) == shown)
        }
    }

    /// The fixture draws each frame's number as four black or white bands, least significant on the left.
    private static func frameNumber(_ jpeg: Data) throws -> Int {
        let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixels = [UInt8](repeating: 0, count: 64 * 32)
        let context = try #require(CGContext(
            data: &pixels, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 32))
        return (0 ..< 4).reduce(0) { $0 + (pixels[16 * 64 + $1 * 16 + 8] > 127 ? 1 << $1 : 0) }
    }
}
