// Offline tests for World folder upload sync: privacy defaults, RefPack sources exclusion,
// hidden/partial filtering, remote lore preservation, PR updates, and conflict/symlink guards.

import ConceptCore
import Foundation
import Testing

@Suite("World folder Hub sync")
struct WorldHubSyncUploadTests {
    @Test("folder upload defaults to private, keeps Cast & World pictures + RefPacks, excludes sources/hidden/partial")
    func privateFolderUploadFiltersAndDiffs() async throws {
        let (root, files) = try WorldHubFixture.makeSampleWorldFolder()
        let unchangedWorld = try #require(files["world.json"])
        let unchangedPack = try #require(
            files[".conceptstudio/reference-assets/amara/build-1/amara.visual.safetensors"]
        )
        let remoteTree: [JSONValue] = [
            WorldHubFixture.treeItem(".gitattributes", data: Data("*.safetensors filter=lfs\n".utf8), lfs: false),
            WorldHubFixture.treeItem("README.md", data: Data("# Lanternfall\n".utf8), lfs: false),
            WorldHubFixture.treeItem("Lore/Lanternfall.md", data: Data("# Lanternfall Lore Bible\n".utf8), lfs: false),
            WorldHubFixture.treeItem("world.json", data: unchangedWorld, lfs: false),
            WorldHubFixture.treeItem(
                ".conceptstudio/reference-assets/amara/build-1/amara.visual.safetensors",
                data: unchangedPack,
                lfs: true
            ),
            WorldHubFixture.treeItem(
                ".conceptstudio/reference-assets/sources/amara/build-1/remote-only.png",
                data: Data([1, 2, 3]),
                lfs: true
            ),
            WorldHubFixture.treeItem("entries/retired.json", data: Data("{\"retired\":true}".utf8), lfs: false),
        ]

        let transport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create":
                HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name":
                try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)":
                WorldHubFixture.treeResponse(remoteTree)
            case Hub.preuploadRoute:
                try WorldHubFixture.realisticPreupload(request)
            case Hub.batchRoute:
                try Hub.batch(request)
            case let route where route.hasPrefix("PUT /upload/"):
                HTTPResponse(status: 200)
            case Hub.commitRoute:
                try StubTransport.json(["commitOid": WorldHubFixture.commitB, "commitUrl": Hub.commitURL])
            default:
                HTTPResponse(status: 404, body: Data("unexpected \(Hub.route(request))".utf8))
            }
        }

        let result = try await WorldHubSync.uploadFolder(
            root,
            to: RepoID(Hub.repo),
            client: Hub.client(transport),
            options: WorldHubUploadOptions(expectedParentCommit: WorldHubFixture.commitA, message: "Sync World")
        )

        #expect(result.changed)
        #expect(result.commitOID == WorldHubFixture.commitB)
        #expect(result.pullRequestURL == nil)
        #expect(result.uploadedFiles == [
            ".conceptstudio/reference-assets/amara/build-1/receipt.json",
            "Cast & World/33333333-3333-3333-3333-333333333333/pictures/amara.png",
            "entries/22222222-2222-2222-2222-222222222222.json",
        ])
        #expect(result.skippedUnchangedFiles == [
            ".conceptstudio/reference-assets/amara/build-1/amara.visual.safetensors",
            "world.json",
        ])
        #expect(result.deletedFiles == ["entries/retired.json"])
        #expect(result.skippedExcludedFiles == [
            ".conceptstudio/reference-assets/sources/amara/build-1/1.png",
            ".conceptstudio/reference-assets/sources/amara/build-1/sources.json",
        ])

        let requests = await transport.requests
        #expect(try StubTransport.body(of: requests[0])["private"] as? Bool == true)
        let commitReq = try #require(requests.last)
        let lines = try Hub.commitLines(commitReq)
        #expect(lines[0].value["parentCommit"] as? String == WorldHubFixture.commitA)
        let deleted = lines.filter { $0.key == "deletedFile" }.compactMap { $0.value["path"] as? String }
        #expect(
            deleted == ["entries/retired.json"],
            "protected repo files, excluded sources, and remote Lore/Lanternfall.md are never auto-deleted"
        )
    }

    @Test("remote lore is preserved on asset sync, updatable via PR, and removable only when explicitly requested")
    func remoteLorePreservationUpdateAndExplicitDelete() async throws {
        let remoteLore = Data("# Lanternfall Bible v1\n".utf8)
        let remoteEntry = Data("{\"id\":\"amara\"}\n".utf8)
        let remoteTree: [JSONValue] = [
            WorldHubFixture.treeItem("Lore/Lanternfall.md", data: remoteLore, lfs: false),
            WorldHubFixture.treeItem("Lore/OldDraft.md", data: Data("# Old\n".utf8), lfs: false),
            WorldHubFixture.treeItem("entries/amara.json", data: remoteEntry, lfs: false),
        ]

        // 1. A PR that changes only the lore updates Lore/Lanternfall.md and deletes nothing.
        let loreFolder = try Fixtures.tempDirectory()
        let updatedLore = Data("# Lanternfall Bible v2\n".utf8)
        try WorldHubFixture.writeFile(updatedLore, relativePath: "Lore/Lanternfall.md", in: loreFolder)
        try WorldHubFixture.writeFile(remoteEntry, relativePath: "entries/amara.json", in: loreFolder)
        let prTransport = StubTransport { request in
            switch Hub.route(request) {
            case "GET /api/datasets/ns/name": try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)": WorldHubFixture.treeResponse(remoteTree)
            case Hub.preuploadRoute: try WorldHubFixture.realisticPreupload(request)
            case Hub.commitRoute:
                try StubTransport.json([
                    "commitOid": WorldHubFixture.commitB,
                    "commitUrl": Hub.commitURL,
                    "pullRequestUrl": WorldHubFixture.prURL,
                ])
            default: HTTPResponse(status: 404)
            }
        }
        let prResult = try await WorldHubSync.uploadFolder(
            loreFolder,
            to: RepoID(Hub.repo),
            client: Hub.client(prTransport),
            options: WorldHubUploadOptions(
                expectedParentCommit: WorldHubFixture.commitA,
                createPR: true,
                isPrivate: true,
                message: "Update Lanternfall lore bible"
            )
        )
        #expect(prResult.pullRequestURL == WorldHubFixture.prURL)
        #expect(prResult.uploadedFiles == ["Lore/Lanternfall.md"])
        #expect(prResult.deletedFiles.isEmpty)

        // 2. Removing an author-written lore file requires explicitDeletes.
        let assetFolder = try Fixtures.tempDirectory()
        try WorldHubFixture.writeFile(remoteEntry, relativePath: "entries/amara.json", in: assetFolder)
        let deleteTransport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)": WorldHubFixture.treeResponse(remoteTree)
            case Hub.preuploadRoute: try WorldHubFixture.realisticPreupload(request)
            case Hub.commitRoute:
                try StubTransport.json(["commitOid": WorldHubFixture.commitC, "commitUrl": Hub.commitURL])
            default: HTTPResponse(status: 404)
            }
        }
        let deleteResult = try await WorldHubSync.uploadFolder(
            assetFolder,
            to: RepoID(Hub.repo),
            client: Hub.client(deleteTransport),
            options: WorldHubUploadOptions(
                expectedParentCommit: WorldHubFixture.commitA,
                explicitDeletes: ["Lore/OldDraft.md"],
                message: "Retire old lore draft"
            )
        )
        #expect(deleteResult.deletedFiles == ["Lore/OldDraft.md"])
        #expect(!deleteResult.deletedFiles.contains("Lore/Lanternfall.md"))
    }

    @Test("explicitDeletes removes published RefPack sources even when includeRefPackSources stays false")
    func explicitDeleteHonorsExcludedRefPackSources() async throws {
        let (root, files) = try WorldHubFixture.makeSampleWorldFolder()
        let publishedSource = ".conceptstudio/reference-assets/sources/amara/build-1/1.png"
        let keptRemoteSource = ".conceptstudio/reference-assets/sources/amara/build-1/sources.json"
        let remoteTree: [JSONValue] = files.sorted { $0.key < $1.key }.map { path, data in
            let suffix = Sources.suffix(of: path).lowercased()
            let isLFS = Sources.imageSuffixes.contains(suffix) || suffix == ".safetensors"
            return WorldHubFixture.treeItem(path, data: data, lfs: isLFS)
        } + [
            WorldHubFixture.treeItem(publishedSource, data: Data([9, 8, 7]), lfs: true),
            WorldHubFixture.treeItem(keptRemoteSource, data: Data("{}".utf8), lfs: false),
        ]

        let transport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)":
                WorldHubFixture.treeResponse(remoteTree)
            case Hub.preuploadRoute: try WorldHubFixture.realisticPreupload(request)
            case Hub.commitRoute:
                try StubTransport.json(["commitOid": WorldHubFixture.commitB, "commitUrl": Hub.commitURL])
            default: HTTPResponse(status: 404)
            }
        }

        let result = try await WorldHubSync.uploadFolder(
            root,
            to: RepoID(Hub.repo),
            client: Hub.client(transport),
            options: WorldHubUploadOptions(
                expectedParentCommit: WorldHubFixture.commitA,
                includeRefPackSources: false,
                explicitDeletes: [publishedSource],
                message: "Remove previously published training picture"
            )
        )
        #expect(result.changed)
        #expect(result.uploadedFiles.isEmpty)
        #expect(result.deletedFiles == [publishedSource])
        #expect(result.skippedExcludedFiles.contains(publishedSource))
        let commitReq = try #require(await transport.requests.last)
        let lines = try Hub.commitLines(commitReq)
        #expect(lines.map(\.key) == ["header", "deletedFile"])
        #expect(lines[1].value["path"] as? String == publishedSource)
    }

    @Test("uploadFolder reports only Hub-accepted files when preupload ignores paths, and skips all-ignored commits")
    func preuploadIgnoredFilesExcludedFromResult() async throws {
        let root = try Fixtures.tempDirectory()
        try WorldHubFixture.writeFile(Data("{\"name\":\"Lanternfall\"}\n".utf8), relativePath: "world.json", in: root)
        try WorldHubFixture.writeFile(Data("ignored".utf8), relativePath: "entries/blocked.json", in: root)

        let partialTransport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)": WorldHubFixture.treeResponse([])
            case Hub.preuploadRoute:
                try StubTransport.json(["files": [
                    ["path": "entries/blocked.json", "uploadMode": "regular", "shouldIgnore": true],
                    ["path": "world.json", "uploadMode": "regular", "shouldIgnore": false],
                ]])
            case Hub.commitRoute:
                try StubTransport.json(["commitOid": WorldHubFixture.commitB, "commitUrl": Hub.commitURL])
            default: HTTPResponse(status: 404)
            }
        }
        let partial = try await WorldHubSync.uploadFolder(
            root,
            to: RepoID(Hub.repo),
            client: Hub.client(partialTransport),
            options: WorldHubUploadOptions(expectedParentCommit: WorldHubFixture.commitA)
        )
        #expect(partial.changed)
        #expect(partial.uploadedFiles == ["world.json"])
        #expect(partial.skippedExcludedFiles == ["entries/blocked.json"])

        let allIgnoredTransport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": return HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": return try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                return try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)":
                return WorldHubFixture.treeResponse([])
            case Hub.preuploadRoute:
                return try StubTransport.json(["files": [
                    ["path": "entries/blocked.json", "uploadMode": "regular", "shouldIgnore": true],
                    ["path": "world.json", "uploadMode": "regular", "shouldIgnore": true],
                ]])
            default:
                Issue.record("No commit should be sent when Hub ignores every file: \(Hub.route(request))")
                return HTTPResponse(status: 500)
            }
        }
        let ignoredAll = try await WorldHubSync.uploadFolder(
            root,
            to: RepoID(Hub.repo),
            client: Hub.client(allIgnoredTransport),
            options: WorldHubUploadOptions(expectedParentCommit: WorldHubFixture.commitA)
        )
        #expect(!ignoredAll.changed)
        #expect(ignoredAll.uploadedFiles.isEmpty)
        #expect(ignoredAll.skippedExcludedFiles == ["entries/blocked.json", "world.json"])
    }
}

@Suite("World folder Hub sync policies and guards")
struct WorldHubSyncPolicyTests {
    @Test("includeRefPackSources opts in to uploading training sources beside a RefPack")
    func optInRefPackSources() async throws {
        let (root, _) = try WorldHubFixture.makeSampleWorldFolder()
        let transport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": HTTPResponse(status: 200)
            case "GET /api/datasets/ns/name": try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)": WorldHubFixture.treeResponse([])
            case Hub.preuploadRoute: try WorldHubFixture.realisticPreupload(request)
            case Hub.batchRoute: try Hub.batch(request)
            case let route where route.hasPrefix("PUT /upload/"): HTTPResponse(status: 200)
            case Hub.commitRoute:
                try StubTransport.json(["commitOid": WorldHubFixture.commitB, "commitUrl": Hub.commitURL])
            default: HTTPResponse(status: 404)
            }
        }

        let result = try await WorldHubSync.uploadFolder(
            root,
            to: RepoID(Hub.repo),
            client: Hub.client(transport),
            options: WorldHubUploadOptions(includeRefPackSources: true, message: "Include sources")
        )
        #expect(result.skippedExcludedFiles.isEmpty)
        #expect(result.uploadedFiles.contains(".conceptstudio/reference-assets/sources/amara/build-1/sources.json"))
        #expect(result.uploadedFiles.contains(".conceptstudio/reference-assets/sources/amara/build-1/1.png"))
        #expect(!result.uploadedFiles.contains(where: { $0.contains(".partial") || $0.contains(".DS_Store") }))
    }

    @Test("private upload refuses a public repo before listing or uploading any file")
    func privateUploadRefusesPublicRepo() async throws {
        let (root, _) = try WorldHubFixture.makeSampleWorldFolder()
        let transport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": return HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": return try StubTransport.json(["private": false])
            default:
                Issue.record("No tree/upload call should run on a public repo: \(Hub.route(request))")
                return HTTPResponse(status: 500)
            }
        }

        await #expect(throws: ConfigurationError.self) {
            try await WorldHubSync.uploadFolder(root, to: RepoID(Hub.repo), client: Hub.client(transport))
        }
        #expect(await transport.requests.map(Hub.route) == ["POST /api/repos/create", "GET /api/datasets/ns/name"])
    }

    @Test("public World pull request skips repo creation and privacy block, branches from expectedParentCommit")
    func publicWorldPullRequest() async throws {
        let (root, _) = try WorldHubFixture.makeSampleWorldFolder()
        let transport = StubTransport { request in
            switch Hub.route(request) {
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)":
                return WorldHubFixture.treeResponse([])
            case Hub.preuploadRoute:
                #expect(request.url?.query() == "create_pr=1")
                return try WorldHubFixture.realisticPreupload(request)
            case Hub.batchRoute:
                return try Hub.batch(request)
            case let route where route.hasPrefix("PUT /upload/"):
                return HTTPResponse(status: 200)
            case Hub.commitRoute:
                #expect(request.url?.query() == "create_pr=1")
                return try StubTransport.json([
                    "commitOid": WorldHubFixture.commitB,
                    "commitUrl": Hub.commitURL,
                    "pullRequestUrl": WorldHubFixture.prURL,
                ])
            default:
                Issue.record("Unexpected request during public PR: \(Hub.route(request))")
                return HTTPResponse(status: 404)
            }
        }

        let result = try await WorldHubSync.uploadFolder(
            root,
            to: RepoID(Hub.repo),
            client: Hub.client(transport),
            options: WorldHubUploadOptions(
                expectedParentCommit: WorldHubFixture.commitA,
                createPR: true,
                isPrivate: false,
                message: "Community PR"
            )
        )
        #expect(result.changed)
        #expect(result.pullRequestURL == WorldHubFixture.prURL)
        let commitReq = try #require(await transport.requests.last)
        #expect(try Hub.commitLines(commitReq)[0].value["parentCommit"] as? String == WorldHubFixture.commitA)
    }

    @Test("unchanged folder skips commit cleanly; concurrent race during unpinned upload fails with 412 conflict")
    func unchangedAndConcurrentRace() async throws {
        let root = try Fixtures.tempDirectory()
        let worldData = Data("{\"format\":1,\"name\":\"Lanternfall\"}\n".utf8)
        try WorldHubFixture.writeFile(worldData, relativePath: "world.json", in: root)
        let worldTree = [WorldHubFixture.treeItem("world.json", data: worldData, lfs: false)]

        let unchangedTransport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": return HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": return try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                return try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)":
                return WorldHubFixture.treeResponse(worldTree)
            default:
                Issue.record("Unchanged folder must not upload or commit: \(Hub.route(request))")
                return HTTPResponse(status: 500)
            }
        }
        let noOp = try await WorldHubSync.uploadFolder(
            root,
            to: RepoID(Hub.repo),
            client: Hub.client(unchangedTransport),
            options: WorldHubUploadOptions(expectedParentCommit: WorldHubFixture.commitA)
        )
        #expect(!noOp.changed && noOp.commitOID == WorldHubFixture.commitA && noOp.uploadedFiles.isEmpty)

        // Even without an explicit expectedParentCommit, uploadFolder pins the remote HEAD it diffed against.
        let raceTransport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)": WorldHubFixture.treeResponse([])
            case Hub.preuploadRoute: try WorldHubFixture.realisticPreupload(request)
            case Hub.commitRoute: HTTPResponse(status: 412, body: Data("Head moved concurrently".utf8))
            default: HTTPResponse(status: 404)
            }
        }
        let conflict = await #expect(throws: HubError.self) {
            try await WorldHubSync.uploadFolder(root, to: RepoID(Hub.repo), client: Hub.client(raceTransport))
        }
        guard case let .conflict(expected, _, _) = conflict else {
            Issue.record("Expected HubError.conflict on concurrent 412")
            return
        }
        #expect(expected == WorldHubFixture.commitA)
    }

    @Test("symbolic link inside World folder is refused before any HTTP call")
    func rejectsSymlinkInLocalFolder() async throws {
        let root = try Fixtures.tempDirectory()
        let outside = try Fixtures.tempDirectory().appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("leak.json"), withDestinationURL: outside
        )
        let transport = StubTransport { _ in
            Issue.record("No HTTP call should occur when a symlink is detected")
            return HTTPResponse(status: 500)
        }
        let error = await #expect(throws: HubError.self) {
            try await WorldHubSync.uploadFolder(root, to: RepoID(Hub.repo), client: Hub.client(transport))
        }
        #expect(error?.localizedDescription.contains("symbolic link") == true)
        #expect(await transport.requests.isEmpty)
    }

    @Test("uploadFolder rejects case collisions against retained remote paths before uploading")
    func rejectsCaseCollisionAgainstRetainedRemoteTree() async throws {
        let root = try Fixtures.tempDirectory()
        try WorldHubFixture.writeFile(Data("# New\n".utf8), relativePath: "lore/new.md", in: root)
        let remoteTree: [JSONValue] = [
            WorldHubFixture.treeItem("Lore/Lanternfall.md", data: Data("# Bible\n".utf8), lfs: false),
        ]

        let transport = StubTransport { request in
            switch Hub.route(request) {
            case "POST /api/repos/create": return HTTPResponse(status: 409)
            case "GET /api/datasets/ns/name": return try StubTransport.json(["private": true])
            case "GET /api/datasets/ns/name/revision/main":
                return try StubTransport.json(["sha": WorldHubFixture.commitA])
            case "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)":
                return WorldHubFixture.treeResponse(remoteTree)
            default:
                Issue.record("No preupload or commit should run on colliding resulting tree: \(Hub.route(request))")
                return HTTPResponse(status: 500)
            }
        }

        let error = await #expect(throws: HubError.self) {
            try await WorldHubSync.uploadFolder(
                root,
                to: RepoID(Hub.repo),
                client: Hub.client(transport),
                options: WorldHubUploadOptions(expectedParentCommit: WorldHubFixture.commitA)
            )
        }
        #expect(error?.localizedDescription.contains("case-colliding directories") == true)
        #expect(await transport.requests.map(Hub.route) == [
            "POST /api/repos/create",
            "GET /api/datasets/ns/name",
            "GET /api/datasets/ns/name/revision/main",
            "GET /api/datasets/ns/name/tree/\(WorldHubFixture.commitA)",
        ])
    }
}
