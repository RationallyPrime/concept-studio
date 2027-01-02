import ConceptCore
@testable import ConceptStudio
import Foundation
import ImageIO
import MCP
import ShotsMedia
import Testing

/// Drives the connector the way an AI app does, over the protocol, on a film with one take used twice.
@MainActor struct StudioConnectorTests {
    @MainActor private final class Session {
        let folder = temporaryTestDirectory()
        let preferences = IsolatedDefaults()
        let client = Client(name: "Stand-in agent", version: "1")
        let film: ProductionMovieFixture.RepeatedTake
        let recents: RecentProjects
        private let server: Server

        init() async throws {
            film = try await ProductionMovieFixture.repeatedTake(at: folder)
            recents = RecentProjects(preferences: preferences.defaults)
            try recents.remember(folder)
            // No window listens here, so nothing reaches a Studio that happens to be running.
            let window = NSTemporaryDirectory() + "none-" + UUID().uuidString.prefix(8)
            server = await StudioConnector(recents: recents, window: window).makeServer()
            let (clientSide, serverSide) = InMemoryTransport.makePair()
            try await server.start(transport: serverSide)
            try await client.connect(transport: clientSide)
        }

        var id: Value {
            .string(StudioConnector.id(for: folder.path))
        }

        var scene: String {
            "scenes/" + film.sceneID
        }

        var shot: String {
            scene + "/shots/" + film.shotID
        }

        func call(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> CallTool.Result {
            try await client.callTool(name: tool, arguments: arguments)
        }

        /// The answer of a call that worked.
        func json(_ tool: String, _ arguments: [String: Value] = [:]) async throws -> [String: Any] {
            let result = try await call(tool, arguments)
            #expect(result.isError != true, "\(result.content.first?.textValue ?? "")")
            return try object(result)
        }

        /// The answer of a call that was refused.
        func refusal(_ tool: String, _ arguments: [String: Value]) async throws -> [String: Any] {
            let result = try await call(tool, arguments)
            #expect(result.isError == true)
            return try object(result)
        }

        private func object(_ result: CallTool.Result) throws -> [String: Any] {
            let text = try #require(result.content.first?.textValue)
            let value = try JSONSerialization.jsonObject(with: Data(text.utf8))
            return try #require(value as? [String: Any], "\(text)")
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

    private static func list(_ value: Any?) throws -> [[String: Any]] {
        try #require(value as? [[String: Any]])
    }

    private static func string(_ value: Any?) throws -> String {
        try #require(value as? String)
    }

    @Test func anAgentFindsWordsAndReadsWhereTheyAre() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let film = session.film
            try film.project.addVerdict(
                .rejected, reason: "The umbrella turns green.", sceneID: film.sceneID,
                take: film.project.take(sceneID: film.sceneID, shotID: film.shotID, id: film.unused)
            )

            let reply = try await session.json("read", ["film": session.id, "find": "umbrella GREEN"])

            let results = try Self.list(reply["results"])
            let address = try Self.string(results.first?["address"])
            #expect(results.count == 1)
            #expect(address == session.shot + "/takes/" + film.unused.uuidString)
            let take = try await session.json("read", ["film": session.id, "at": .string(address)])
            #expect(take["verdictReason"] as? String == "The umbrella turns green.")
        }
    }

    @Test func anAgentRewritesAShotIsRefusedRedoesItAndThePersonTakesItBack() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let films = try await Self.list(session.json("read")["films"])
            let film = try Value.string(Self.string(films.first?["film"]))
            #expect(film == session.id)
            let overview = try await session.json("read", ["film": film])
            let scene = try Self.string(Self.list(overview["scenes"]).first?["address"])
            let shots = try await Self.list(session.json("read", ["film": film, "at": .string(scene)])["shots"])
            let text = try #require(shots.first?["text"] as? [String: Any])
            let address = try Value.string(Self.string(text["address"]))
            var save: [String: Value] = try [
                "film": film, "at": address, "version": .string(Self.string(text["version"])),
                "text": "The coat is red.\n",
            ]
            let first = try await session.json("save", save)

            // The director writes something newer before the agent saves again.
            let part = FilmPart.shotText(session.film.sceneID, session.film.shotID)
            let project = session.film.project
            try project.change(
                part, to: "The director's own words.", basedOn: project.read(part).version, by: .person,
                named: "Edit shot text"
            )
            save["version"] = try .string(Self.string(first["version"]))
            save["text"] = "The coat is green."
            let refused = try await session.refusal("save", save)
            #expect(refused["saved"] as? Bool == false)
            #expect(refused["now"] as? String == "The director's own words.")
            #expect(try project.read(part).text == "The director's own words.")

            save["version"] = try .string(Self.string(refused["version"]))
            #expect(try await session.json("save", save)["saved"] as? Bool == true)
            #expect(try project.read(part).text == "The coat is green.")

            let studio = StudioSession(
                preferences: session.preferences.defaults, secrets: MemorySecretStore(),
                computeURL: session.folder.appendingPathComponent("compute.json")
            )
            studio.production = project
            studio.followOutsideEdit(Notification(name: OutsideEdit.saved, object: UUID().uuidString))
            #expect(studio.outsideEdits == 0)
            studio.followOutsideEdit(Notification(name: OutsideEdit.saved, object: project.id.uuidString))
            #expect(studio.outsideEdits == 1)
            let undo = try #require(studio.filmUndo)
            undo.undo()
            #expect(try project.read(part).text == "The director's own words.")
            #expect(undo.notice?.text.contains("made by Stand-in agent") == true)
        }
    }

    @Test func theCutRefusesAStaleVersionAndAMisspelledPreviewSavesNothing() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let film = session.id
            let cut = try #require(try await session.json("read", ["film": film, "at": .string(session.scene)])["cut"]
                as? [String: Any])
            let placement = try Self.string(Self.list(cut["placements"]).last?["address"])
            var trim: [String: Value] = try [
                "film": film, "at": .string(placement), "version": .string(Self.string(cut["version"])),
                "in_frame": 0, "out_frame_exclusive": 3, "dry_run": true,
            ]
            let saved = { try session.film.project.edit(for: session.film.sceneID).placements.last?.outFrameExclusive }
            let before = try saved()
            #expect(try await session.json("trim", trim)["saved"] as? Bool == false)
            #expect(try saved() == before)

            // Dropping the word it didn't know would save what was meant as a preview.
            trim["dry_run"] = nil
            trim["dryRun"] = true
            #expect(try await session.call("trim", trim).isError == true)
            #expect(try saved() == before)

            trim["dryRun"] = nil
            #expect(try await session.json("trim", trim)["saved"] as? Bool == true)
            #expect(try saved() == 3)

            trim["out_frame_exclusive"] = 2
            let refused = try await session.refusal("trim", trim)
            let current = try session.film.project.edit(for: session.film.sceneID).revision()
            #expect(refused["version"] as? String == current)
            #expect(refused["cut"] != nil)
            #expect(try saved() == 3)

            // The cut has its own tools, so writing it as text reaches nothing.
            let written = try await session.call("save", [
                "film": film, "at": .string(session.scene + "/cut"), "version": refused["version"].map {
                    .string("\($0)")
                } ?? "", "text": "{}",
            ])
            #expect(written.isError == true)
            #expect(try saved() == 3)
        }
    }

    @Test func choosingATakeThatMovesTrimsNamesTheArgumentThatAllowsIt() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let scene = session.film.sceneID
            var choose: [String: Value] = try [
                "film": session.id, "at": .string(session.shot + "/takes/" + session.film.unused.uuidString),
                "version": .string(session.film.project.edit(for: scene).revision()),
            ]
            let refused = try await session.refusal("choose_take", choose)
            #expect((refused["why"] as? String)?.contains("accept_moved_trims") == true)
            #expect((refused["movedTrims"] as? [String])?.isEmpty == false)
            choose["accept_moved_trims"] = true
            #expect(try await session.json("choose_take", choose)["saved"] as? Bool == true)
            #expect(try session.film.project.edit(for: scene).chosenTakeByShot[session.film.shotID]
                == session.film.unused.uuidString)
        }
    }

    @Test func aSceneSaysWhyATakeWasRejectedAndWhatFailedWithoutNamingFolders() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let project = session.film.project
            var take = try project.take(
                sceneID: session.film.sceneID, shotID: session.film.shotID, id: session.film.unused
            )
            try project.addVerdict(.rejected, reason: "The sleeve melts.", sceneID: session.film.sceneID, take: take)
            take.execution.state = .failed
            take.execution.failure = "No such file: \(session.folder.path)/scenes/latent.bin"
            try project.saveTake(take, sceneID: session.film.sceneID)

            let shot = try await session.json("read", ["film": session.id, "at": .string(session.shot)])
            let found = try #require(try Self.list(shot["takes"]).first {
                ($0["address"] as? String)?.hasSuffix(session.film.unused.uuidString) == true
            })
            #expect(found["verdictReason"] as? String == "The sleeve melts.")
            let failure = try Self.string(found["failure"])
            #expect(failure.hasPrefix("No such file: "))
            #expect(!failure.contains(session.folder.lastPathComponent))
        }
    }

    @Test func anAgentLinksTheScriptByPassageAndAStaleLinkIsRefused() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let project = session.film.project
            try project.addScreenplay(from: ScreenplayTests.fixture)
            let overview = try await session.json("read", ["film": session.id])
            let script = try #require(overview["screenplay"] as? [String: Any])
            let knocks = try Self.list(script["passages"]).filter { ($0["text"] as? String) == "KNOCK." }
            let passage = try Self.string(knocks.last?["address"])
            let links = try #require(script["links"] as? [String: Any])
            var save: [String: Value] = try [
                "film": session.id, "at": .string(Self.string(links["address"])),
                "version": .string(Self.string(links["version"])), "passages": [.string(passage)],
                "targets": [.string(session.shot)],
            ]
            #expect(try await session.json("save", save)["saved"] as? Bool == true)
            let linked = try #require(try project.screenplay())
            let found = linked.passages(for: session.film.sceneID, shot: session.film.shotID)
            #expect(found.map { "script/" + linked.script.passages[$0].id } == [passage])

            save["targets"] = []
            let refused = try await session.refusal("save", save)
            #expect(refused["links"] != nil)
            #expect(try project.screenplay()?.record.links.count == 1)
        }
    }

    @Test func anAgentRewritesAWorldDescriptionAndSeesItsPicture() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            var project = session.film.project
            let picture = session.folder.appendingPathComponent("coat.png")
            try FittingExamTests.writePNG(red: 200, green: 20, blue: 20, to: picture, side: 32)
            let coat = project.newAsset(name: "Coat", role: .outfit)
            try project.storeAsset(coat)
            try project.addPictures([picture], cuts: [:], originals: [picture], to: coat.id)
            let address = "world/\(coat.id.uuidString)"
            // Every address read names has to open.
            let overview = try await session.json("read", ["film": session.id])
            let named = try Self.list(overview["world"]) + Self.list(overview["materials"])
            for item in named + [["address": "world"], ["address": "costs"]] {
                _ = try await session.json("read", ["film": session.id, "at": .string(Self.string(item["address"]))])
            }
            _ = try await session.json("read", ["film": session.id, "at": .string(address)])
            let words = try await session.json("read", [
                "film": session.id, "at": .string(address + "/description"),
            ])
            let save: [String: Value] = try [
                "film": session.id, "at": .string(address + "/description"),
                "version": .string(Self.string(words["version"])), "text": "A long red coat.",
            ]
            #expect(try await session.json("save", save)["saved"] as? Bool == true)
            #expect(try ProductionProject.open(at: session.folder).assets.first?.description == "A long red coat.")
            #expect(try await session.refusal("save", save)["now"] as? String == "A long red coat.")

            let seen = try await session.call("look", ["film": session.id, "at": .string(address)])
            #expect(seen.content.contains { if case .image = $0 { true } else { false } })
        }
    }

    @Test func anAgentRewritesAModelCaptionButNeverAPersonsWords() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let folder = temporaryTestDirectory()
            defer { try? FileManager.default.removeItem(at: folder) }
            let set = try StudioProject.create(at: folder)
            for (id, final) in [("draft.png", false), ("kept.png", true), ("edited.png", false)] {
                try FittingExamTests.writePNG(
                    red: 10, green: 200, blue: 10, to: set.imagesDirectory.appendingPathComponent(id), side: 32
                )
                try await StudioProject.writeCaption(
                    id: id, text: "First words.", final: final, imagesDirectory: set.imagesDirectory,
                    skill: set.skillName, profile: set.job.profile
                )
            }
            // What Studio keeps beside the set when a person changes words without marking them final.
            var state = ProjectMediaState()
            state.editedCaptions = ["edited.png"]
            try state.save(in: folder)
            try session.recents.remember(folder)
            let id = Value.string(StudioConnector.setID(for: folder.path))
            let sets = try await Self.list(session.json("read")["trainingSets"])
            #expect(sets.first?["set"] as? String == id.stringValue)
            let listed = try await Self.list(session.json("read", ["set": id])["captions"])
            var versions: [String: Value] = [:]
            for caption in listed {
                try versions[Self.string(caption["address"])] = try .string(Self.string(caption["version"]))
            }
            let save = { (name: String) throws -> [String: Value] in
                try [
                    "set": id, "at": .string("captions/" + name), "text": "A green square.",
                    "version": #require(versions["captions/" + name]),
                ]
            }
            let sink = try SidecarSink(directory: set.imagesDirectory)

            let edited = listed.filter { $0["editedByHand"] as? Bool == true }.compactMap { $0["address"] as? String }
            #expect(edited == ["captions/edited.png"])
            for (name, final) in [("kept.png", true), ("edited.png", false)] {
                let refused = try await session.refusal("save", save(name))
                #expect(refused["now"] as? String == "First words.")
                #expect(sink.saved(name) == SavedCaption(text: "First words.", isFinal: final))
            }

            let saved = try await session.json("save", save("draft.png"))
            #expect(saved["was"] as? String == "First words.")
            #expect(saved["version"] as? String == sink.saved("draft.png").version)
            #expect(sink.saved("draft.png") == SavedCaption(text: "A green square.", isFinal: false))
            #expect(try await sink.record("draft.png")?.captioner.requested == "Stand-in agent")

            let stale = try await session.refusal("save", save("draft.png"))
            #expect(stale["now"] as? String == "A green square.")
            let seen = try await session.call("look", ["set": id, "at": "captions/draft.png"])
            #expect(seen.content.contains { if case .image = $0 { true } else { false } })
        }
    }

    @Test func lookingAtATakeReturnsTheFramesAskedFor() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let take: [String: Value] = [
                "film": session.id, "at": .string(session.shot + "/takes/" + session.film.chosen.uuidString),
            ]
            let result = try await session.call("look", take.merging(["show": [5, 2]]) { $1 })
            var frames: [Int] = []
            for case let .image(data, _, _, _) in result.content {
                try frames.append(Self.frameNumber(data))
            }
            #expect(frames == [5, 2])
            #expect(try await session.call("look", take.merging(["show": [9]]) { $1 }).isError == true)

            let project = session.film.project
            let scene = try #require(project.scenes.first { $0.id == session.film.sceneID })
            let store = try project.sceneStore(for: scene)
            try store.perform([.setGuideFrames(session.film.shotID, [4])])
            try store.flush()
            guard ShotFrameRenderer.isAvailable else { return }
            let blocking = try await session.call("look", [
                "film": session.id, "at": .string(session.shot + "/blocking"), "show": [0],
            ])
            #expect(blocking.content.contains { if case .image = $0 { true } else { false } })
        }
    }

    @Test func aFilmStudioHasNotOpenedCannotBeReached() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let other = StudioConnector.id(for: session.folder.path + "-other")
            for film in [other, session.folder.path] {
                let result = try await session.call("read", ["film": .string(film)])
                #expect(result.isError == true)
            }
        }
    }

    @Test func anExportGoesToTheFilmsOwnFolderWithoutNamingItsPath() async throws {
        try await withSession { @MainActor (session: Session) async throws in
            let answer = try await session.json("export", [
                "film": session.id, "at": .string(session.scene), "codec": "prores",
            ])
            let written = try #require(answer["written"] as? [String])
            let movie = try session.folder.appendingPathComponent(#require(written.first))
            #expect(written.first?.hasPrefix("Exports/") == true)
            #expect(try await ProductionMovieFixture.frameNumbers(movie) == [2, 3, 4, 5, 1, 2])
        }
    }

    /// The fixture draws each frame's number as four black or white bands, least significant on the left.
    static func frameNumber(_ jpeg: Data) throws -> Int {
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
