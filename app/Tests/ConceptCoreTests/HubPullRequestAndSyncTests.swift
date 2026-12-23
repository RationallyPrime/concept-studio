// Offline tests for Hugging Face pull requests and atomic optimistic concurrency (parentCommit),
// plus shared Sendable World Hub test fixtures.

import ConceptCore
import CryptoKit
import Foundation
import Testing

// MARK: - Shared Sendable Fixtures

enum WorldHubFixture {
    static let commitA = String(repeating: "a", count: 40)
    static let commitB = String(repeating: "b", count: 40)
    static let commitC = String(repeating: "c", count: 40)
    static let prURL = "https://huggingface.co/datasets/ns/name/discussions/1"

    static func gitBlobSHA1(_ data: Data) -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(data.count)\0".utf8))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func treeItem(_ path: String, data: Data, lfs: Bool) -> JSONValue {
        var item: JSONObject = [
            "type": .string("file"),
            "path": .string(path),
            "size": .int(lfs ? 134 : data.count),
            "oid": .string(gitBlobSHA1(data)),
        ]
        if lfs {
            item["lfs"] = .object([
                "oid": .string(Hub.sha256(data)),
                "size": .int(data.count),
                "pointerSize": .int(134),
            ])
        }
        return .object(item)
    }

    static func treeResponse(_ items: [JSONValue]) -> HTTPResponse {
        HTTPResponse(
            status: 200,
            headers: ["content-type": "application/json"],
            body: JSONValue.array(items).pythonDumpsData()
        )
    }

    static func realisticPreupload(_ request: URLRequest) throws -> HTTPResponse {
        let files = try StubTransport.body(of: request)["files"] as? [[String: Any]] ?? []
        let answer: [[String: Any]] = files.map { file in
            let path = file["path"] as? String ?? ""
            let suffix = Sources.suffix(of: path).lowercased()
            let isLFS = Sources.imageSuffixes.contains(suffix) || suffix == ".safetensors"
            return ["path": path, "uploadMode": isLFS ? "lfs" : "regular", "shouldIgnore": false]
        }
        return try StubTransport.json(["files": answer])
    }

    static func writeFile(_ data: Data, relativePath: String, in root: URL) throws {
        let target = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: target)
    }

    /// Creates a representative World folder matching the approved layout, plus RefPack sources and noise.
    static func makeSampleWorldFolder() throws -> (root: URL, files: [String: Data]) {
        let root = try Fixtures.tempDirectory()
        let worldJSON = Data(
            "{\"format\":1,\"worldID\":\"11111111-1111-1111-1111-111111111111\",\"name\":\"Lanternfall\"}\n".utf8
        )
        let entryJSON = Data("{\"id\":\"22222222-2222-2222-2222-222222222222\",\"name\":\"Amara\"}\n".utf8)
        let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4])
        let receipt = Data("{\"slug\":\"amara\",\"schemaVersion\":1}\n".utf8)
        let refPack = Data((0 ..< 1024).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ 3) })
        let sourcesJSON = Data("{\"name\":\"Amara\",\"media\":[{\"file\":\"1.png\"}]}\n".utf8)
        let trainingPic = Data([0x89, 0x50, 0x4E, 0x47, 9, 8, 7, 6])

        let included: [String: Data] = [
            "world.json": worldJSON,
            "entries/22222222-2222-2222-2222-222222222222.json": entryJSON,
            "Cast & World/33333333-3333-3333-3333-333333333333/pictures/amara.png": picture,
            ".conceptstudio/reference-assets/amara/build-1/receipt.json": receipt,
            ".conceptstudio/reference-assets/amara/build-1/amara.visual.safetensors": refPack,
        ]
        for (path, data) in included {
            try writeFile(data, relativePath: path, in: root)
        }
        try writeFile(
            sourcesJSON,
            relativePath: ".conceptstudio/reference-assets/sources/amara/build-1/sources.json",
            in: root
        )
        try writeFile(
            trainingPic,
            relativePath: ".conceptstudio/reference-assets/sources/amara/build-1/1.png",
            in: root
        )

        // Hidden and half-written files that must stay local.
        try writeFile(Data([0]), relativePath: ".DS_Store", in: root)
        try writeFile(Data([1]), relativePath: "._world.json", in: root)
        try writeFile(Data("scratch".utf8), relativePath: ".notes", in: root)
        try writeFile(Data("partial".utf8), relativePath: "entries/.tmp-123.partial", in: root)
        try writeFile(
            Data("partial".utf8),
            relativePath: ".conceptstudio/reference-assets/amara/build-1/.pack.partial",
            in: root
        )
        try writeFile(Data("partial".utf8), relativePath: "world.json.partial", in: root)
        try writeFile(Data("git".utf8), relativePath: ".git/HEAD", in: root)

        return (root, included)
    }
}

// MARK: - HubClient PR & Conflict Tests

@Suite("Hub pull requests and optimistic concurrency")
struct HubPullRequestAndConflictTests {
    @Test("createPR sends create_pr=1 on preupload and commit, passes parentCommit, and resolves relative PR URLs")
    func createPullRequestFlow() async throws {
        let regular = Data("{\"name\":\"Lanternfall\"}\n".utf8)
        let lfs = Data((0 ..< 2048).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let transport = StubTransport { request in
            switch Hub.route(request) {
            case Hub.preuploadRoute:
                #expect(request.url?.query() == "create_pr=1")
                return try WorldHubFixture.realisticPreupload(request)
            case Hub.batchRoute:
                return try Hub.batch(request)
            case let route where route.hasPrefix("PUT /upload/"):
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                return HTTPResponse(status: 200)
            case Hub.commitRoute:
                #expect(request.url?.query() == "create_pr=1")
                return try StubTransport.json([
                    "commitOid": WorldHubFixture.commitB,
                    "commitUrl": "/datasets/ns/name/commit/\(WorldHubFixture.commitB)",
                    "pullRequestUrl": "/datasets/ns/name/discussions/7",
                ])
            default:
                return HTTPResponse(status: 404, body: Data("unexpected \(Hub.route(request))".utf8))
            }
        }

        let result = try await Hub.client(transport).commit(
            repo: RepoID(Hub.repo),
            operations: [
                .add(path: "world.json", data: regular),
                .add(path: "amara.png", data: lfs),
                .delete(path: "retired.json"),
            ],
            message: "Propose Lanternfall update",
            description: "Adds Amara cloak appearance",
            expectedParentCommit: WorldHubFixture.commitA,
            createPR: true
        )

        #expect(result == CommitResult(
            commitOID: WorldHubFixture.commitB,
            commitURL: "https://huggingface.co/datasets/ns/name/commit/\(WorldHubFixture.commitB)",
            pullRequestURL: "https://huggingface.co/datasets/ns/name/discussions/7"
        ))
        let requests = await transport.requests
        #expect(requests.map(Hub.route) == [
            Hub.preuploadRoute, Hub.batchRoute, "PUT /upload/\(Hub.sha256(lfs))", Hub.commitRoute,
        ])
        let lines = try Hub.commitLines(#require(requests.last))
        #expect(lines.map(\.key) == ["header", "file", "lfsFile", "deletedFile"])
        #expect(lines[0].value["parentCommit"] as? String == WorldHubFixture.commitA)
        #expect(lines[0].value["summary"] as? String == "Propose Lanternfall update")
        #expect(lines[0].value["description"] as? String == "Adds Amara cloak appearance")
    }

    @Test("createPR refuses missing pullRequestUrl and refuses opening a PR from a refs/pr/ revision")
    func createPullRequestValidation() async throws {
        let missingURLTransport = Hub.commitTransport { request in
            guard Hub.route(request) == Hub.commitRoute else { return nil }
            return try StubTransport.json(["commitOid": WorldHubFixture.commitB, "commitUrl": Hub.commitURL])
        }
        let missingErr = await #expect(throws: HubError.self) {
            try await Hub.client(missingURLTransport).commit(
                repo: RepoID(Hub.repo),
                operations: [.add(path: "world.json", data: Data("{}".utf8))],
                message: "PR",
                createPR: true
            )
        }
        #expect(missingErr?.localizedDescription.contains("pullRequestUrl") == true)

        let unusedTransport = StubTransport { _ in
            Issue.record("No network request should run for invalid PR ref")
            return HTTPResponse(status: 500)
        }
        let badRef = await #expect(throws: HubError.self) {
            try await Hub.client(unusedTransport).commit(
                repo: RepoID(Hub.repo),
                operations: [.add(path: "world.json", data: Data("{}".utf8))],
                message: "PR",
                revision: "refs/pr/3",
                createPR: true
            )
        }
        #expect(badRef?.localizedDescription.contains("refs/pr/3") == true)
        #expect(await unusedTransport.requests.isEmpty)
    }

    @Test("direct commit preflight stops on remote head drift before preupload or LFS upload")
    func preflightConflictStopsBeforeUpload() async throws {
        let lfs = Data(repeating: 0x42, count: 4096)
        let transport = StubTransport { request in
            switch Hub.route(request) {
            case "GET /api/datasets/ns/name/revision/main":
                return try StubTransport.json(["sha": WorldHubFixture.commitB])
            default:
                Issue.record("Upload should never start after preflight conflict: \(Hub.route(request))")
                return HTTPResponse(status: 500)
            }
        }

        let error = await #expect(throws: HubError.self) {
            try await Hub.client(transport).commit(
                repo: RepoID(Hub.repo),
                operations: [.add(path: "amara.png", data: lfs)],
                message: "Update",
                expectedParentCommit: WorldHubFixture.commitA
            )
        }
        guard case let .conflict(expected, actual, message) = error else {
            Issue.record("Expected HubError.conflict, got \(String(describing: error))")
            return
        }
        #expect(expected == WorldHubFixture.commitA)
        #expect(actual == WorldHubFixture.commitB)
        #expect(message.contains("nothing is overwritten"))
        #expect(await transport.requests.map(Hub.route) == ["GET /api/datasets/ns/name/revision/main"])
    }

    @Test("atomic server HTTP 412 race after preflight maps to HubError.conflict without overwriting")
    func atomicServerRaceConflict412() async throws {
        let transport = Hub.commitTransport { request in
            switch Hub.route(request) {
            case "GET /api/datasets/ns/name/revision/main":
                try StubTransport.json(["sha": WorldHubFixture.commitA])
            case Hub.commitRoute:
                HTTPResponse(status: 412, body: Data("A commit has happened since.".utf8))
            default:
                nil
            }
        }

        let error = await #expect(throws: HubError.self) {
            try await Hub.client(transport).commit(
                repo: RepoID(Hub.repo),
                operations: [.add(path: "world.json", data: Data("{\"name\":\"Updated\"}".utf8))],
                message: "Concurrent commit",
                expectedParentCommit: WorldHubFixture.commitA
            )
        }
        guard case let .conflict(expected, actual, message) = error else {
            Issue.record("Expected HubError.conflict on HTTP 412, got \(String(describing: error))")
            return
        }
        #expect(expected == WorldHubFixture.commitA)
        #expect(actual == nil)
        #expect(message.contains("Nothing was overwritten"))
        #expect(message.contains("A commit has happened since."))

        let commitRequest = try #require(await transport.requests.last)
        let lines = try Hub.commitLines(commitRequest)
        #expect(lines[0].value["parentCommit"] as? String == WorldHubFixture.commitA)
    }

    @Test("malformed expectedParentCommit is rejected before any network call")
    func invalidParentCommitRefused() async throws {
        let transport = StubTransport { _ in
            Issue.record("No HTTP call should occur for malformed parent commit")
            return HTTPResponse(status: 500)
        }
        for bad in ["main", "abcdef1", String(repeating: "A", count: 40), "not-a-sha"] {
            let error = await #expect(throws: HubError.self, "'\(bad)'") {
                try await Hub.client(transport).commit(
                    repo: RepoID(Hub.repo),
                    operations: [.add(path: "world.json", data: Data("{}".utf8))],
                    message: "m",
                    expectedParentCommit: bad
                )
            }
            guard case .malformed = error else {
                Issue.record("Expected HubError.malformed for '\(bad)'")
                return
            }
        }
        #expect(await transport.requests.isEmpty)
    }
}
