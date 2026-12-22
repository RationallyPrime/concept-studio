// Offline tests for pinned Hugging Face commit downloads (repo + commit -> folder)
// and WorldCommitCache (atomic promotion, offline open, disconnect cleanup, tamper/self-heal).

import ConceptCore
import Foundation
import Synchronization
import Testing

// MARK: - Streaming Download Stub

private actor StubDownloadTransport: HTTPDownloadTransport {
    private(set) var requests: [URLRequest] = []
    private let sendHandler: @Sendable (URLRequest) async throws -> HTTPResponse
    private let downloadHandler: @Sendable (URLRequest, URL) async throws -> Int

    init(
        send: @escaping @Sendable (URLRequest) async throws -> HTTPResponse,
        download: @escaping @Sendable (URLRequest, URL) async throws -> Int
    ) {
        sendHandler = send
        downloadHandler = download
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        return try await sendHandler(request)
    }

    func download(_ request: URLRequest, to destination: URL) async throws -> Int {
        requests.append(request)
        return try await downloadHandler(request, destination)
    }
}

// MARK: - Pinned Commit Download & Offline Cache Tests

@Suite("Pinned World commit download and offline cache")
struct WorldCommitCacheTests {
    private static func sampleCommitPayload() -> (tree: [JSONValue], bodies: [String: Data]) {
        let worldJSON = Data(
            "{\"format\":1,\"worldID\":\"11111111-1111-1111-1111-111111111111\",\"name\":\"Lanternfall\"}\n"
                .utf8
        )
        let entryJSON = Data("{\"id\":\"22222222-2222-2222-2222-222222222222\",\"name\":\"Glimmer Landing\"}\n".utf8)
        let emptyMarker = Data()
        let picture = Data([0x89, 0x50, 0x4E, 0x47, 10, 20, 30, 40, 50])
        let refPack = Data((0 ..< 4096).map { UInt8(truncatingIfNeeded: $0 &* 29 &+ 11) })
        let bodies: [String: Data] = [
            "world.json": worldJSON,
            "entries/landing.json": entryJSON,
            "empty.txt": emptyMarker,
            "Cast & World/33333333-3333-3333-3333-333333333333/pictures/landing.png": picture,
            ".conceptstudio/reference-assets/landing/build-1/landing.visual.safetensors": refPack,
        ]
        let tree: [JSONValue] = [
            WorldHubFixture.treeItem("world.json", data: worldJSON, lfs: false),
            WorldHubFixture.treeItem("entries/landing.json", data: entryJSON, lfs: false),
            WorldHubFixture.treeItem("empty.txt", data: emptyMarker, lfs: false),
            WorldHubFixture.treeItem(
                "Cast & World/33333333-3333-3333-3333-333333333333/pictures/landing.png",
                data: picture,
                lfs: true
            ),
            WorldHubFixture.treeItem(
                ".conceptstudio/reference-assets/landing/build-1/landing.visual.safetensors",
                data: refPack,
                lfs: true
            ),
        ]
        return (tree, bodies)
    }

    private static func streamingTransport(
        commit: String,
        tree: [JSONValue],
        bodies: [String: Data],
        failOnPath: String? = nil,
        corruptPath: String? = nil
    ) -> StubDownloadTransport {
        let prefix = "/datasets/\(Hub.repo)/resolve/\(commit)/"
        return StubDownloadTransport(
            send: { request in
                if Hub.route(request) == "GET /api/datasets/\(Hub.repo)/tree/\(commit)" {
                    return WorldHubFixture.treeResponse(tree)
                }
                return HTTPResponse(status: 404, body: Data("unexpected \(Hub.route(request))".utf8))
            },
            download: { request, destination in
                let rawPath = request.url?.path(percentEncoded: false) ?? ""
                guard rawPath.hasPrefix(prefix) else { return 404 }
                let relative = String(rawPath.dropFirst(prefix.count))
                if relative == failOnPath {
                    // Simulate partial bytes written before connection drops.
                    try Data("partial".utf8).write(to: destination)
                    throw URLError(.networkConnectionLost)
                }
                guard var payload = bodies[relative] else { return 404 }
                if relative == corruptPath, !payload.isEmpty {
                    payload[0] ^= 0xFF
                }
                try payload.write(to: destination)
                return 200
            }
        )
    }

    @Test("downloadCommit streams regular and LFS files, verifies SHA-1 (incl. empty Git blob) and SHA-256")
    func downloadCommitStreamingAndDigests() async throws {
        let (tree, bodies) = Self.sampleCommitPayload()
        let emptyFile = try Fixtures.tempDirectory().appendingPathComponent("empty")
        try Data().write(to: emptyFile)
        #expect(
            try WorldHubSync.gitBlobSHA1Hex(fileAt: emptyFile, size: 0) == "e69de29bb2d1d6434b8b29ae775ad8c2e48c5391"
        )

        let transport = Self.streamingTransport(commit: WorldHubFixture.commitA, tree: tree, bodies: bodies)
        let client = HubClient(token: "hf_test_token", endpoint: Hub.endpoint, transport: transport)
        let destination = try Fixtures.tempDirectory().appendingPathComponent("staging", isDirectory: true)
        let progress = Hub.ProgressLog()

        let downloaded = try await WorldHubSync.downloadCommit(
            client: client,
            repo: RepoID(Hub.repo),
            commit: WorldHubFixture.commitA,
            into: destination,
            onProgress: progress.handler
        )

        #expect(downloaded.commit == WorldHubFixture.commitA)
        #expect(downloaded.files.count == bodies.count)
        for (path, expected) in bodies {
            let fileURL = downloaded.directory.appendingPathComponent(path)
            #expect(try Data(contentsOf: fileURL) == expected, "verified bytes for \(path)")
        }
        #expect(progress.reports.count == bodies.count)
        #expect(progress.reports.allSatisfy { $0.phase == .downloading })
    }

    @Test("downloadCommit refuses mutable branch refs, non-empty targets, traversal paths, and case collisions")
    func downloadCommitValidationGuards() async throws {
        let unused = StubTransport { _ in
            Issue.record("Validation must reject before contacting Hugging Face")
            return HTTPResponse(status: 500)
        }
        let target = try Fixtures.tempDirectory()

        for mutable in ["main", "v1.0", "1234567", String(repeating: "A", count: 40)] {
            let err = await #expect(throws: HubError.self, "'\(mutable)'") {
                try await WorldHubSync.downloadCommit(
                    client: Hub.client(unused), repo: RepoID(Hub.repo), commit: mutable, into: target
                )
            }
            guard case .malformed = err else { Issue.record("Expected malformed for \(mutable)"); return }
        }
        #expect(await unused.requests.isEmpty)

        try Data("existing".utf8).write(to: target.appendingPathComponent("keep.txt"))
        let nonEmpty = await #expect(throws: HubError.self) {
            try await WorldHubSync.downloadCommit(
                client: Hub.client(unused), repo: RepoID(Hub.repo), commit: WorldHubFixture.commitA, into: target
            )
        }
        #expect(nonEmpty?.localizedDescription.contains("must be empty") == true)

        // Unsafe remote tree entries fail before any file download.
        let unsafeTrees: [[JSONValue]] = [
            [WorldHubFixture.treeItem("../escape.json", data: Data("x".utf8), lfs: false)],
            [WorldHubFixture.treeItem(".git/config", data: Data("x".utf8), lfs: false)],
            [
                WorldHubFixture.treeItem("World.json", data: Data("a".utf8), lfs: false),
                WorldHubFixture.treeItem("world.json", data: Data("b".utf8), lfs: false),
            ],
            [
                WorldHubFixture.treeItem("Art/a.png", data: Data("a".utf8), lfs: false),
                WorldHubFixture.treeItem("art/b.png", data: Data("b".utf8), lfs: false),
            ],
            [
                WorldHubFixture.treeItem("Art", data: Data("a".utf8), lfs: false),
                WorldHubFixture.treeItem("art/b.png", data: Data("b".utf8), lfs: false),
            ],
        ]
        for badTree in unsafeTrees {
            let badTransport = StubTransport { request in
                if Hub.route(request) == "GET /api/datasets/\(Hub.repo)/tree/\(WorldHubFixture.commitA)" {
                    return WorldHubFixture.treeResponse(badTree)
                }
                Issue.record("No resolve download should start for unsafe tree: \(Hub.route(request))")
                return HTTPResponse(status: 500)
            }
            let emptyDest = try Fixtures.tempDirectory()
            await #expect(throws: HubError.self) {
                try await WorldHubSync.downloadCommit(
                    client: Hub.client(badTransport),
                    repo: RepoID(Hub.repo),
                    commit: WorldHubFixture.commitA,
                    into: emptyDest
                )
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: emptyDest.path).isEmpty)
        }
    }

    @Test("lost connection and corrupted bytes during download clean up all partial files")
    func disconnectAndCorruptionCleanup() async throws {
        let (tree, bodies) = Self.sampleCommitPayload()

        // 1. Mid-download disconnect on an existing empty staging folder (like WorldLibrary.staging()).
        let disconnectTransport = Self.streamingTransport(
            commit: WorldHubFixture.commitA,
            tree: tree,
            bodies: bodies,
            failOnPath: "entries/landing.json"
        )
        let existingStaging = try Fixtures.tempDirectory()
        let disconnectErr = await #expect(throws: HubError.self) {
            try await WorldHubSync.downloadCommit(
                client: HubClient(token: "t", endpoint: Hub.endpoint, transport: disconnectTransport),
                repo: RepoID(Hub.repo),
                commit: WorldHubFixture.commitA,
                into: existingStaging
            )
        }
        guard case .transport = disconnectErr else {
            Issue.record("Expected HubError.transport on disconnect, got \(String(describing: disconnectErr))")
            return
        }
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: existingStaging.path).isEmpty,
            "existing staging directory must be completely emptied after disconnect"
        )

        // 2. Digest mismatch on a not-yet-existing destination removes the directory completely.
        let corruptTransport = Self.streamingTransport(
            commit: WorldHubFixture.commitA,
            tree: tree,
            bodies: bodies,
            corruptPath: "Cast & World/33333333-3333-3333-3333-333333333333/pictures/landing.png"
        )
        let createdDest = try Fixtures.tempDirectory().appendingPathComponent("new-staging", isDirectory: true)
        let integrityErr = await #expect(throws: HubError.self) {
            try await WorldHubSync.downloadCommit(
                client: HubClient(token: "t", endpoint: Hub.endpoint, transport: corruptTransport),
                repo: RepoID(Hub.repo),
                commit: WorldHubFixture.commitA,
                into: createdDest
            )
        }
        guard case let .malformed(reason) = integrityErr else {
            Issue.record("Expected HubError.malformed on digest mismatch")
            return
        }
        #expect(reason.contains("Integrity check failed"))
        #expect(!FileManager.default.fileExists(atPath: createdDest.path))
    }

    @Test("WorldCommitCache fetches pinned commit, opens offline with zero network, and hits cache on repeat")
    func cacheFetchOfflineOpenAndHit() async throws {
        let (tree, bodies) = Self.sampleCommitPayload()
        let cacheRoot = try Fixtures.tempDirectory()
        let cache = WorldCommitCache(rootDirectory: cacheRoot)
        let repo = try RepoID(Hub.repo)

        let transport = Self.streamingTransport(commit: WorldHubFixture.commitA, tree: tree, bodies: bodies)
        let fetched = try await cache.fetch(
            repo: repo,
            commit: WorldHubFixture.commitA,
            client: HubClient(token: "hf_test", endpoint: Hub.endpoint, transport: transport)
        )
        #expect(fetched.commit == WorldHubFixture.commitA)
        #expect(cache.contains(repo: repo, commit: WorldHubFixture.commitA))
        #expect(
            !FileManager.default.fileExists(
                atPath: fetched.filesDirectory.appendingPathComponent("receipt.json").path
            ),
            "cache receipt must live beside files/, never inside the World folder"
        )
        let stagingDir = cacheRoot.appendingPathComponent("staging", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path).isEmpty)

        // Open completely offline using a fresh WorldCommitCache instance and no HubClient.
        let offlineCache = WorldCommitCache(rootDirectory: cacheRoot)
        let reopened = try offlineCache.openOffline(repo: repo, commit: WorldHubFixture.commitA)
        #expect(reopened.filesDirectory == fetched.filesDirectory)
        #expect(reopened.files.count == bodies.count)
        for (path, expected) in bodies {
            #expect(try Data(contentsOf: reopened.filesDirectory.appendingPathComponent(path)) == expected)
        }

        // Second fetch must hit the cache with zero HTTP calls.
        let failingTransport = StubTransport { request in
            Issue.record("Cache hit must never touch the network: \(Hub.route(request))")
            return HTTPResponse(status: 500)
        }
        let cachedAgain = try await offlineCache.fetch(
            repo: repo, commit: WorldHubFixture.commitA, client: Hub.client(failingTransport)
        )
        #expect(cachedAgain.filesDirectory == reopened.filesDirectory)
        #expect(await failingTransport.requests.isEmpty)
    }

    @Test("WorldCommitCache never promotes a disconnected download, then succeeds cleanly on retry")
    func cacheDisconnectAndRetry() async throws {
        let (tree, bodies) = Self.sampleCommitPayload()
        let cacheRoot = try Fixtures.tempDirectory()
        let cache = WorldCommitCache(rootDirectory: cacheRoot)
        let repo = try RepoID(Hub.repo)

        let flaky = Self.streamingTransport(
            commit: WorldHubFixture.commitB,
            tree: tree,
            bodies: bodies,
            failOnPath: ".conceptstudio/reference-assets/landing/build-1/landing.visual.safetensors"
        )
        await #expect(throws: HubError.self) {
            try await cache.fetch(
                repo: repo,
                commit: WorldHubFixture.commitB,
                client: HubClient(token: "hf_test", endpoint: Hub.endpoint, transport: flaky)
            )
        }

        #expect(!cache.contains(repo: repo, commit: WorldHubFixture.commitB))
        let notCached = #expect(throws: WorldCacheError.self) {
            try cache.openOffline(repo: repo, commit: WorldHubFixture.commitB)
        }
        #expect(notCached == .notCached(repo: repo.id, commit: WorldHubFixture.commitB))
        let stagingDir = cacheRoot.appendingPathComponent("staging", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path).isEmpty)

        // Connection returns -> retry succeeds and opens offline.
        let healthy = Self.streamingTransport(commit: WorldHubFixture.commitB, tree: tree, bodies: bodies)
        _ = try await cache.fetch(
            repo: repo,
            commit: WorldHubFixture.commitB,
            client: HubClient(token: "hf_test", endpoint: Hub.endpoint, transport: healthy)
        )
        let opened = try cache.openOffline(repo: repo, commit: WorldHubFixture.commitB)
        #expect(opened.files.count == bodies.count)
    }

    @Test("WorldCommitCache detects on-disk tampering offline and self-heals on next fetch")
    func cacheDetectsCorruptionAndHeals() async throws {
        let (tree, bodies) = Self.sampleCommitPayload()
        let cacheRoot = try Fixtures.tempDirectory()
        let cache = WorldCommitCache(rootDirectory: cacheRoot)
        let repo = try RepoID(Hub.repo)
        let transport = Self.streamingTransport(commit: WorldHubFixture.commitA, tree: tree, bodies: bodies)
        let client = HubClient(token: "hf_test", endpoint: Hub.endpoint, transport: transport)

        let entry = try await cache.fetch(repo: repo, commit: WorldHubFixture.commitA, client: client)
        let worldFile = entry.filesDirectory.appendingPathComponent("world.json")
        var tampered = try Data(contentsOf: worldFile)
        tampered[0] ^= 0x01
        try tampered.write(to: worldFile)

        let damaged = #expect(throws: WorldCacheError.self) {
            try cache.openOffline(repo: repo, commit: WorldHubFixture.commitA)
        }
        guard case let .corrupted(badRepo, badCommit, reason) = damaged else {
            Issue.record("Expected WorldCacheError.corrupted, got \(String(describing: damaged))")
            return
        }
        #expect(badRepo == repo.id && badCommit == WorldHubFixture.commitA && reason.contains("Digest mismatch"))

        // Re-fetching heals the corrupted cache slot atomically from the pinned commit.
        let healed = try await cache.fetch(repo: repo, commit: WorldHubFixture.commitA, client: client)
        #expect(try Data(contentsOf: healed.filesDirectory.appendingPathComponent("world.json")) ==
            bodies["world.json"])

        // Removing clears only the targeted commit.
        try cache.remove(repo: repo, commit: WorldHubFixture.commitA)
        #expect(!cache.contains(repo: repo, commit: WorldHubFixture.commitA))
    }

    @Test("WorldCommitCache keeps multiple pinned commits isolated and respects HTTPTransport fallback")
    func multipleCommitsAndFallbackTransport() async throws {
        let (treeA, bodiesA) = Self.sampleCommitPayload()
        let updatedWorld = Data("{\"format\":1,\"name\":\"Lanternfall v2\"}\n".utf8)
        let treeB = [WorldHubFixture.treeItem("world.json", data: updatedWorld, lfs: false)]
        let bodiesB = ["world.json": updatedWorld]

        let transport = StubTransport { request in
            let route = Hub.route(request)
            if route == "GET /api/datasets/\(Hub.repo)/tree/\(WorldHubFixture.commitA)" {
                return WorldHubFixture.treeResponse(treeA)
            }
            if route == "GET /api/datasets/\(Hub.repo)/tree/\(WorldHubFixture.commitB)" {
                return WorldHubFixture.treeResponse(treeB)
            }
            let prefixA = "GET /datasets/\(Hub.repo)/resolve/\(WorldHubFixture.commitA)/"
            if route.hasPrefix(prefixA), let data = bodiesA[String(route.dropFirst(prefixA.count))] {
                return HTTPResponse(status: 200, body: data)
            }
            let prefixB = "GET /datasets/\(Hub.repo)/resolve/\(WorldHubFixture.commitB)/"
            if route.hasPrefix(prefixB), let data = bodiesB[String(route.dropFirst(prefixB.count))] {
                return HTTPResponse(status: 200, body: data)
            }
            return HTTPResponse(status: 404)
        }

        let cache = try WorldCommitCache(rootDirectory: Fixtures.tempDirectory())
        let repo = try RepoID(Hub.repo)
        let client = Hub.client(transport)

        _ = try await cache.fetch(repo: repo, commit: WorldHubFixture.commitA, client: client)
        _ = try await cache.fetch(repo: repo, commit: WorldHubFixture.commitB, client: client)

        let openedA = try cache.openOffline(repo: repo, commit: WorldHubFixture.commitA)
        let openedB = try cache.openOffline(repo: repo, commit: WorldHubFixture.commitB)
        #expect(openedA.filesDirectory != openedB.filesDirectory)
        #expect(try Data(contentsOf: openedA.filesDirectory.appendingPathComponent("world.json")) ==
            bodiesA["world.json"])
        #expect(try Data(contentsOf: openedB.filesDirectory.appendingPathComponent("world.json")) == updatedWorld)
    }

    @Test("cancellation mid-download propagates CancellationError and leaves no partial cache entry")
    func cancellationCleansUpStaging() async throws {
        let (tree, bodies) = Self.sampleCommitPayload()
        let cacheRoot = try Fixtures.tempDirectory()
        let cache = WorldCommitCache(rootDirectory: cacheRoot)
        let repo = try RepoID(Hub.repo)
        let prefix = "/datasets/\(Hub.repo)/resolve/\(WorldHubFixture.commitC)/"

        let cancelling = StubDownloadTransport(
            send: { request in
                if Hub.route(request) == "GET /api/datasets/\(Hub.repo)/tree/\(WorldHubFixture.commitC)" {
                    return WorldHubFixture.treeResponse(tree)
                }
                return HTTPResponse(status: 404)
            },
            download: { request, destination in
                let rawPath = request.url?.path(percentEncoded: false) ?? ""
                let relative = String(rawPath.dropFirst(prefix.count))
                if relative == "entries/landing.json" {
                    try Data("partial".utf8).write(to: destination)
                    throw CancellationError()
                }
                guard let payload = bodies[relative] else { return 404 }
                try payload.write(to: destination)
                return 200
            }
        )

        await #expect(throws: CancellationError.self) {
            try await cache.fetch(
                repo: repo,
                commit: WorldHubFixture.commitC,
                client: HubClient(token: "hf_test", endpoint: Hub.endpoint, transport: cancelling)
            )
        }
        #expect(!cache.contains(repo: repo, commit: WorldHubFixture.commitC))
        let stagingDir = cacheRoot.appendingPathComponent("staging", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: stagingDir.path).isEmpty)
    }
}
