import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import ShotsMedia
import Testing

/// One private dataset that keeps its files and its history, as Hugging Face does.
private final class WorldTestHub: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var history: [[String: Data]] = []
    private(set) var proposals = 0
    /// What the dataset's .gitignore leaves out.
    var ignored: String?
    /// Someone else's commit, landing just after the next look at the files.
    var interloper: [String: Data]?

    private func sha(_ index: Int) -> String {
        String(format: "%040x", index + 1)
    }

    /// The files on the main branch.
    var files: [String: Data] {
        lock.withLock { history.last ?? [:] }
    }

    /// Someone else's commit.
    func push(_ path: String, _ data: Data) {
        lock.withLock { history.append((history.last ?? [:]).merging([path: data]) { $1 }) }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try lock.withLock { try answer(request) }
    }

    private func answer(_ request: URLRequest) throws -> HTTPResponse {
        let parts = (request.url?.path ?? "").split(separator: "/").map(String.init)
        let body = request.httpBody ?? Data()
        func json(_ value: Any) throws -> HTTPResponse {
            try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: value))
        }
        if parts.last == "create" {
            if history.isEmpty { history.append(["README.md": Data("World".utf8)]) }
            return HTTPResponse(status: 200, body: Data("{}".utf8))
        }
        guard let head = history.indices.last else { return HTTPResponse(status: 404) }
        if parts.contains("revision") { return try json(["sha": sha(head)]) }
        if let at = parts.firstIndex(of: "tree") {
            guard let index = history.indices.first(where: { sha($0) == parts[at + 1] }) else {
                return HTTPResponse(status: 404)
            }
            defer {
                if let interloper { history.append(history[head].merging(interloper) { $1 }) }
                interloper = nil
            }
            return try json(history[index].map { path, data in
                let blob = Data("blob \(data.count)\0".utf8) + data
                let digest = Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined()
                return ["type": "file", "path": path, "oid": digest, "size": data.count]
            })
        }
        if let at = parts.firstIndex(of: "resolve") {
            guard let index = history.indices.first(where: { sha($0) == parts[at + 1] }),
                  let data = history[index][parts[(at + 2)...].joined(separator: "/")] else {
                return HTTPResponse(status: 404)
            }
            return HTTPResponse(status: 200, body: data)
        }
        if parts.contains("preupload") {
            let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            return try json(["files": (object?["files"] as? [[String: Any]] ?? []).map {
                [
                    "path": $0["path"] ?? "", "uploadMode": "regular",
                    "shouldIgnore": ignored != nil && $0["path"] as? String == ignored,
                ]
            }])
        }
        guard parts.contains("commit") else { return try json(["private": true]) }
        var files = history[head]
        for line in body.split(separator: UInt8(ascii: "\n")) {
            let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            guard let value = row?["value"] as? [String: Any], let path = value["path"] as? String else { continue }
            files[path] = row?["key"] as? String == "file"
                ? (value["content"] as? String).flatMap { Data(base64Encoded: $0) } : nil
        }
        if request.url?.query?.contains("create_pr=1") == true {
            proposals += 1
            return try json([
                "commitOid": sha(9999), "commitUrl": "https://huggingface.co/commit",
                "pullRequestUrl": "https://huggingface.co/datasets/artist/City/discussions/1",
            ])
        }
        history.append(files)
        return try json(["commitOid": sha(head + 1), "commitUrl": "https://huggingface.co/commit"])
    }
}

struct WorldHubTests {
    private let hub = WorldTestHub()

    private var client: HubClient {
        HubClient(token: "write", transport: hub)
    }

    private func city(in root: URL, _ library: WorldLibrary) throws -> ProductionProject {
        var film = try ProductionProject.create(at: root.appendingPathComponent("First"))
        let nora = film.newAsset(name: "Nora", role: .character)
        try film.storeAsset(nora)
        let picture = root.appendingPathComponent("portrait.png")
        try Data([1, 2]).write(to: picture)
        try film.addPictures([picture], cuts: [:], to: nora.id)
        _ = try writeTestRefPackBuild(in: film.directory, slug: nora.slug, name: "Nora", role: .character)
        try film.saveToWorld([nora.id], note: "Start", named: "City", in: library)
        return film
    }

    private func describe(_ text: String, in film: inout ProductionProject, _ library: WorldLibrary) throws {
        var nora = try #require(film.assets.first { $0.name == "Nora" })
        nora.description = text
        try film.storeAsset(nora)
        try film.saveToWorld([#require(film.entries.first).id], note: text, in: library)
    }

    @Test func anotherMacGetsTheExactVersionAFilmUsesAndThenTheNewerOne() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let here = WorldLibrary(root: root.appendingPathComponent("Here"))
        let there = WorldLibrary(root: root.appendingPathComponent("There"))
        var film = try city(in: root, here)
        let id = film.world.worldID
        try await here.publish(id, to: "artist/City", as: .commit, client: client)
        try film.rememberWorldCommit(in: here)
        let pin = film.world
        #expect(try ProductionProject.open(at: film.directory).world == pin && pin.hub?.repo == "artist/City")

        // The dataset moves on before the other Mac asks for the film's own version.
        try describe("A scar on her chin.", in: &film, here)
        try await here.publish(id, to: "artist/City", as: .commit, client: client)
        let exact = try #require(pin.hub)
        #expect(try await there.download(from: exact.repo, commit: exact.commit, client: client) == id)
        #expect(there.world(id)?.versions.map(\.id) == [pin.version])
        var second = try ProductionProject.create(at: root.appendingPathComponent("Second"))
        try second.useWorld(id, version: pin.version, in: there)
        let nora = try #require(second.assets.first)
        #expect(second.refPackBuilds(slug: nora.slug).count == 1)
        #expect(try Data(contentsOf: #require(nora.pictures.first).source(in: second.directory)) == Data([1, 2]))
        #expect(second.world.hub == exact)

        _ = try await there.download(from: exact.repo, client: client)
        #expect(try second.updateFromWorld(in: there).isEmpty)
        #expect(second.assets.first?.description == "A scar on her chin.")
        #expect(second.world.version == film.world.version)
    }

    @Test func someoneElsesChangeStopsAPublishAndAPullRequestGoesThrough() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        let id = film.world.worldID
        try await library.publish(id, to: "artist/City", as: .commit, client: client)
        hub.push("Lore/City.md", Data("The city never sleeps.".utf8))
        try describe("A scar on her chin.", in: &film, library)
        let before = hub.files

        await #expect { try await library.publish(id, to: "artist/City", as: .commit, client: client) } throws: {
            if case HubError.conflict = $0 { true } else { false }
        }
        #expect(hub.files == before && library.world(id)?.isUnsent == true)
        // Downloading now would put the other version on top of work only this Mac has.
        await #expect(throws: StudioError.self) { try await library.download(from: "artist/City", client: client) }

        let proposal = try await library.publish(id, to: "artist/City", as: .pullRequest, client: client)
        #expect(proposal?.path == "/datasets/artist/City/discussions/1" && hub.proposals == 1)
        #expect(library.world(id)?.isUnsent == false && hub.files == before)
    }

    @Test(arguments: [
        "picture",
        "adapter",
        "pack",
    ]) func aVersionTheDatasetLeftIncompleteCanBeSentAgain(without kind: String) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        let weights = root.appendingPathComponent("nora.safetensors")
        try Data("weights".utf8).write(to: weights)
        let adapter = try HubImportedAdapter(
            id: UUID(),
            source: .init(
                kind: .model, repo: "example/nora", commit: String(repeating: "a", count: 40),
                path: "nora.safetensors", sha256: RunArtifacts.sha256(of: weights)
            ),
            variant: .fl2va, trigger: ""
        )
        try adapter.install(weights, into: film.directory)
        var nora = try #require(film.assets.first)
        nora.importedAdapters = [adapter]
        try film.storeAsset(nora)
        try film.saveToWorld(Set(film.entries.map(\.id)), note: "", in: library)
        let id = film.world.worldID
        let version = try library.open(film.world.version, of: id)
        let pack = try #require(ReferenceAssetCatalog.builds(
            in: ReferenceAssetCatalog.folder(inProject: version.folder)
        ).first)
        #expect(pack.receipt.artifacts.count == 1)
        let build = pack.buildDirectory.resolvingSymlinksInPath().path
            .replacingOccurrences(of: version.folder.resolvingSymlinksInPath().path + "/", with: "")
        let file = switch kind {
        case "picture": try #require(nora.pictures.first).original
        case "adapter": adapter.relativePath
        default: try build + "/" + #require(pack.receipt.artifacts.first).path
        }
        hub.ignored = file
        await #expect(throws: StudioError.self) {
            try await library.publish(id, to: "artist/City", as: .commit, client: client)
        }
        #expect(hub.files[file] == nil && library.world(id)?.isUnsent == true)
        let there = WorldLibrary(root: root.appendingPathComponent("There"))
        await #expect(throws: StudioError.self) { try await there.download(from: "artist/City", client: client) }
        #expect(there.worlds().isEmpty)

        hub.ignored = nil
        try await library.publish(id, to: "artist/City", as: .commit, client: client)
        #expect(hub.files[file] != nil && library.world(id)?.isUnsent == false)
        #expect(try await there.download(from: "artist/City", client: client) == id)
    }

    @Test func aDatasetThatHoldsAnotherWorldIsLeftAlone() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let film = try city(in: root, library)
        hub.push("world.json", Data("{}".utf8))
        let before = hub.files
        await #expect(throws: StudioError.self) {
            try await library.publish(
                film.world.worldID, to: "artist/City", as: .commit, client: client
            )
        }
        #expect(hub.files == before)
    }

    @Test func aWorldThatArrivesDuringAFirstPublishIsLeftAlone() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        let film = try city(in: root, library)
        hub.interloper = ["world.json": Data("{}".utf8)]
        for _ in 0 ..< 2 {
            await #expect(throws: StudioError.self) {
                try await library.publish(film.world.worldID, to: "artist/City", as: .commit, client: client)
            }
            #expect(hub.files["world.json"] == Data("{}".utf8) && hub.files.count == 2)
        }
    }

    @Test func anOlderVersionJoinsWithoutBecomingTheNewest() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let here = WorldLibrary(root: root.appendingPathComponent("Here"))
        let there = WorldLibrary(root: root.appendingPathComponent("There"))
        var film = try city(in: root, here)
        let id = film.world.worldID
        try await here.publish(id, to: "artist/City", as: .commit, client: client)
        try film.rememberWorldCommit(in: here)
        let old = film.world, exact = try #require(film.world.hub)
        try describe("A scar on her chin.", in: &film, here)
        try await here.publish(id, to: "artist/City", as: .commit, client: client)

        _ = try await there.download(from: "artist/City", client: client)
        let newest = try #require(there.world(id))
        _ = try await there.download(from: exact.repo, commit: exact.commit, client: client)
        let both = try #require(there.world(id))
        #expect(both.versions.map(\.id) == [old.version, film.world.version])
        #expect(both.hub?.head == newest.hub?.head && both.commit(for: old.version) == exact)
    }

    @Test func aVersionFetchedForOneFilmBecomesTheNewestWhenTheDatasetSaysSo() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let here = WorldLibrary(root: root.appendingPathComponent("Here"))
        let there = WorldLibrary(root: root.appendingPathComponent("There"))
        var film = try city(in: root, here)
        let id = film.world.worldID, old = film.world.version
        try await here.publish(id, to: "artist/City", as: .commit, client: client)
        _ = try await there.download(from: "artist/City", client: client)
        try describe("A scar on her chin.", in: &film, here)
        try await here.publish(id, to: "artist/City", as: .commit, client: client)
        try film.rememberWorldCommit(in: here)
        let exact = try #require(film.world.hub)

        _ = try await there.download(from: exact.repo, commit: exact.commit, client: client)
        #expect(there.world(id)?.versions.last?.id == old)
        _ = try await there.download(from: exact.repo, client: client)
        #expect(there.world(id)?.versions.map(\.id) == [old, film.world.version])
        #expect(there.world(id)?.hub?.head == exact.commit)
    }

    @MainActor @Test func openingAFilmPicksUpACommitAnotherFilmPublished() async throws {
        let root = temporaryTestDirectory()
        let prefs = IsolatedDefaults()
        defer { try? FileManager.default.removeItem(at: root); prefs.remove() }
        let session = makeTestSession(preferences: prefs.defaults)
        let first = try city(in: root, session.worldLibrary)
        var second = try ProductionProject.create(at: root.appendingPathComponent("Second"))
        try second.useWorld(first.world.worldID, version: first.world.version, in: session.worldLibrary)
        #expect(second.world.hub == nil)
        try await session.worldLibrary.publish(
            first.world.worldID, to: "artist/City", as: .commit, client: client
        )
        session.enterProduction(second)
        #expect(session.production?.world.hub?.repo == "artist/City")
        #expect(try ProductionProject.open(at: second.directory).world.hub == session.production?.world.hub)
    }

    @Test func goingBackToAnOldDescriptionCanBePublished() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = WorldLibrary(root: root.appendingPathComponent("Worlds"))
        var film = try city(in: root, library)
        let id = film.world.worldID, first = film.world.version
        try await library.publish(id, to: "artist/City", as: .commit, client: client)
        let before = hub.files, original = try #require(library.world(id)?.commit(for: first))
        try describe("A scar on her chin.", in: &film, library)
        try await library.publish(id, to: "artist/City", as: .commit, client: client)
        #expect(hub.files != before && library.world(id)?.isUnsent == false)

        try describe("", in: &film, library)
        #expect(film.world.version == first && library.world(id)?.isUnsent == true)
        try await library.publish(id, to: "artist/City", as: .commit, client: client)
        #expect(hub.files == before && library.world(id)?.isUnsent == false)
        // An older film's commit holds the same content. Fetching it changes nothing here.
        _ = try await library.download(from: original.repo, commit: original.commit, client: client)
        #expect(library.world(id)?.isUnsent == false && library.world(id)?.versions.last?.id == first)
    }

    @Test func aWorldKeptFromAMovedFilmStillBelongsToItsDataset() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let here = WorldLibrary(root: root.appendingPathComponent("Here"))
        let there = WorldLibrary(root: root.appendingPathComponent("There"))
        var film = try city(in: root, here)
        let id = film.world.worldID
        try await here.publish(id, to: "artist/City", as: .commit, client: client)
        try film.rememberWorldCommit(in: here)
        let exact = try #require(film.world.hub), old = film.world.version
        var edited = try ProductionProject.create(at: root.appendingPathComponent("Edited"))
        try edited.useWorld(id, version: old, in: here)
        #expect(edited.world.hub == exact)
        var nora = try #require(edited.assets.first)
        nora.description = "Grey hair."
        try edited.storeAsset(nora)
        let elsewhere = WorldLibrary(root: root.appendingPathComponent("Elsewhere"))
        try edited.restoreWorld(in: elsewhere)
        // The version it came from isn't here yet, and can still be fetched beside the edited one.
        #expect(elsewhere.world(id)?.versions.map(\.id) == [edited.world.version] && edited.world.version != old)
        _ = try await elsewhere.download(from: exact.repo, commit: exact.commit, client: client)
        #expect(elsewhere.world(id)?.versions.map(\.id) == [old, edited.world.version])

        try film.restoreWorld(in: there)
        #expect(there.world(id)?.hub?.repo == exact.repo && film.world.hub == exact)
        try describe("A scar on her chin.", in: &film, there)
        try await there.publish(id, to: "artist/City", as: .commit, client: client)
        #expect(there.world(id)?.isUnsent == false)
        _ = try await here.download(from: "artist/City", client: client)
        #expect(here.world(id)?.versions.last?.id == film.world.version)
    }
}
