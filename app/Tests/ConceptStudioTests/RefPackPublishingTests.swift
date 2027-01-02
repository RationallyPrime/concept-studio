import ConceptCore
@testable import ConceptStudio
import Foundation
@testable import ShotsMedia
import Testing

/// A Hub that remembers what it holds, for both the publishing client and the worker's read token.
final class RefPackTestHub: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: (oid: String, size: Int)] = [:]
    private var commits = 0
    private var puts = 0
    private var open = false
    private var readFailure: Int?

    var committed: [String: String] {
        lock.withLock { files.mapValues(\.oid) }
    }

    var uploads: Int {
        lock.withLock { puts }
    }

    var commitCount: Int {
        lock.withLock { commits }
    }

    var head: String {
        lock.withLock { String(format: "%040x", commits + 1) }
    }

    func makePublic() {
        lock.withLock { open = true }
    }

    func revokeRead(status: Int = 403) {
        lock.withLock { readFailure = status }
    }

    func grantRead() {
        lock.withLock { readFailure = nil }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url?.path ?? ""
        let method = request.httpMethod ?? "GET"
        func json(_ value: Any) throws -> HTTPResponse {
            try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: value))
        }
        let body = request.httpBody ?? Data()
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        if method == "PUT" {
            lock.withLock { puts += 1 }
            return HTTPResponse(status: 200)
        }
        if method == "HEAD" { return HTTPResponse(status: 200) }
        if path.hasSuffix("/preupload/main") {
            return try json(["files": (object?["files"] as? [[String: Any]] ?? []).map {
                ["path": $0["path"] ?? "", "uploadMode": "lfs"]
            }])
        }
        if path.hasSuffix("/info/lfs/objects/batch") {
            let held = lock.withLock { Set(files.values.map(\.oid)) }
            return try json(["objects": (object?["objects"] as? [[String: Any]] ?? []).map { item in
                let oid = item["oid"] as? String ?? ""
                return held.contains(oid) ? ["oid": oid]
                    : ["oid": oid, "actions": ["upload": ["href": "https://cdn.example/\(oid)"]]]
            }])
        }
        if path.contains("/commit/") {
            let lines = (String(bytes: body, encoding: .utf8) ?? "").split(separator: "\n")
            lock.withLock {
                for line in lines {
                    guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                          row["key"] as? String == "lfsFile", let value = row["value"] as? [String: Any],
                          let file = value["path"] as? String, let oid = value["oid"] as? String else { continue }
                    files[file] = (oid, value["size"] as? Int ?? 0)
                }
                commits += 1
            }
            return try json(["commitOid": head, "commitUrl": "https://huggingface.co/commit"])
        }
        let held = lock.withLock { files }
        if path.contains("/tree/") {
            return try json(held.map { [
                "type": "file",
                "path": $0.key,
                "oid": "blob",
                "lfs": ["oid": $0.value.oid, "size": $0.value.size],
            ] })
        }
        if path.contains("/revision/") {
            // Only the worker's read token is refused; the signed-in account still sees its repo.
            let worker = request.value(forHTTPHeaderField: "Authorization") == "Bearer read"
            if worker, let status = lock.withLock({ readFailure }) { return HTTPResponse(status: status) }
            return try json(["sha": head, "siblings": held.map {
                ["rfilename": $0.key, "size": $0.value.size, "lfs": ["sha256": $0.value.oid]]
            }])
        }
        return try json(["private": !lock.withLock { open }])
    }
}

@MainActor @Suite("RefPack publishing")
struct RefPackPublishingTests {
    private let hub = RefPackTestHub()

    private var client: HubClient {
        HubClient(token: "write", transport: hub)
    }

    private func publish(_ builds: [RefPackPublishing.Upload]) async throws -> [HubArtifactOrigin] {
        try await RefPackPublishing.publish(builds, owner: "artist", client: client)
    }

    private func publishFull(_ records: [ReferenceAssetRecord]) async throws -> [HubArtifactOrigin] {
        try await publish(records.map { ($0, RefPackPublishing.pending($0)) })
    }

    @Test func publicationPreservesTheSourceSettingsNeededForAnIncrementalBuild() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var build = try writeTestRefPackBuild(in: root, slug: "artist", name: "Artist", role: .character)
        build.receipt.referenceMegapixels = 0.65
        build.receipt.videoFramePolicy = .trimTail
        build.receipt.vaeSourceRevision = "encoder-revision"
        build.receipt.serverlessWorkerImage = "worker"
        build.receipt.sources = [
            .init(filename: "image.png", kind: .image, sha256: "original", refpackWidth: 448, tokensRefpack: 49),
        ]
        let file = build.buildDirectory.appendingPathComponent("receipt.json")
        try AtomicFile.write(JSONEncoder().encode(build.receipt), to: file)
        let origins = try await publishFull([build])
        let restored = try #require(ProjectReferenceLibrary.records(in: root).first)
        var expected = build.receipt
        expected.hubSources = origins
        #expect(!origins.isEmpty && restored.receipt == expected)
    }

    @Test func aReceiptUnderstatingTheUploadSizeCannotPublish() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let build = try writeTestRefPackBuild(in: root, slug: "artist", name: "Artist", role: .character)
        let file = try #require(RefPackPublishing.pending(build).first)
        let wrongSize = RefPackPublishing.File(url: file.url, path: file.path, sha256: file.sha256, bytes: 1)
        await #expect(throws: StudioError.self) { try await publish([(build, [wrongSize])]) }
        #expect(hub.uploads == 0 && hub.commitCount == 0)
    }

    /// A person with a voice and an outfit, bound to one five-second shot.
    private func fitting(
        at root: URL
    ) async throws -> (project: ProductionProject, freeze: () async throws -> TakeRecord) {
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Fitting")
        var routes: [ShotRoute] = []
        for (index, role) in [ReferenceAssetRole.character, .outfit].enumerated() {
            let asset = project.newAsset(name: index == 0 ? "Ava" : "Suit", role: role)
            try project.storeAsset(asset)
            _ = try writeTestRefPackBuild(
                in: root, slug: asset.slug, name: asset.name, role: role, buildID: "v1",
                includeAudio: index == 0, seedByte: UInt8(index + 1), latentEdge: 32
            )
            routes.append(ShotRoute(slug: asset.slug, method: .refpack, buildID: "v1"))
        }
        var plan = ShotPlan(writtenShot: "Someone tries the suit on.", routes: routes, requestedSeconds: 5)
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.0625)
        let (frozenProject, frozenPlan) = (project, plan)
        return (project, {
            try await frozenProject.freezeTake(
                scene: scene, shot: scene.shots[0], plan: frozenPlan, catalog: .bundled(),
                adapterFolder: { _ in throw CancellationError() }
            )
        })
    }

    @Test func aPersonAndAnOutfitUploadOnceAndEveryLaterTakeReusesThem() async throws {
        let root = temporaryTestDirectory("refpack-publish")
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, freeze) = try await fitting(at: root)
        let frozen = try await freeze()
        let worker = RenderHub(token: "read", transport: hub)
        var publications = 0
        var first = frozen
        let pins = try await worker.pin(&first, in: project, repositories: []) {
            publications += 1
            return try await publish($0)
        }
        // Ava's pictures, Ava's voice and the suit: one upload each, one commit.
        #expect(hub.uploads == 3 && hub.commitCount == 1 && publications == 1)
        #expect(Set(pins.keys) == frozen.requiredHubDigests)
        #expect(pins.values.allSatisfy { $0.url.contains("artist/conceptstudio-refpacks/resolve/\(hub.head)/") })

        let ava = try #require(project.refPackBuilds(slug: "ava").first)
        #expect(RefPackPublishing.pending(ava).isEmpty && ava.receipt.hubSources?.count == 2)
        // A stills-only renderer asks for the pictures and never receives the voice.
        let pictures = try #require(ava.publishedOrigin(.refpackVisual))
        #expect(pictures.path == "ava/v1.visual.safetensors")
        #expect(pictures.sha256 != ava.publishedOrigin(.refpackAudio)?.sha256)

        // The take frozen before publication and a take frozen after it both reuse the pins.
        for var later in try await [frozen, freeze()] {
            let again = try await worker.pin(&later, in: project, repositories: []) { _ in
                publications += 1
                return []
            }
            #expect(again == pins)
        }
        #expect(hub.uploads == 3 && hub.commitCount == 1 && publications == 1)
    }

    @Test func aMatchingPictureOnAnUnselectedBuildDoesNotPublishItsVoiceOrPath() async throws {
        let root = temporaryTestDirectory("refpack-selected-build")
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, freeze) = try await fitting(at: root)
        // A later build reuses the suit picture and adds an unrelated private voice.
        let other = try writeTestRefPackBuild(
            in: root, slug: "suit", name: "Suit", role: .outfit, buildID: "v2",
            includeAudio: true, seedByte: 2, latentEdge: 32
        )
        var take = try await freeze()
        let voice = try #require(other.artifact(for: .refpackAudio)?.sha256)
        let picture = try #require(other.artifact(for: .refpackVisual)?.sha256)
        #expect(take.requiredHubDigests.contains(picture) && !take.requiredHubDigests.contains(voice))
        let worker = RenderHub(token: "read", transport: hub)
        _ = try await worker.pin(&take, in: project, repositories: []) { try await publish($0) }
        #expect(hub.uploads == 3 && hub.committed.count == 3)
        #expect(Set(hub.committed.values) == take.requiredHubDigests)
        #expect(hub.committed["suit/v1.visual.safetensors"] == picture)
        let unselected = try #require(project.refPackBuilds(slug: "suit").first {
            $0.buildDirectory.lastPathComponent == "v2"
        })
        #expect(unselected.receipt.hubSources == nil)

        // Explicitly publishing the full second build still adds its voice and reuses the picture.
        let manual = try await publishFull([unselected])
        #expect(Set(manual.map(\.sha256)) == [picture, voice])
        #expect(hub.uploads == 4 && hub.committed["suit/v2.audio.safetensors"] == voice)
    }

    @Test(arguments: [true, false])
    func onlyThePartMissingFromTheSuppliedRepoIsPublished(pictureHeld: Bool) async throws {
        let root = temporaryTestDirectory("refpack-partial")
        let copy = temporaryTestDirectory("refpack-elsewhere")
        defer { [root, copy].forEach { try? FileManager.default.removeItem(at: $0) } }
        let (project, freeze) = try await fitting(at: root)
        let earlier = try writeTestRefPackBuild(
            in: copy, slug: "ava", name: "Ava", role: .character, buildID: "v0",
            imageCount: pictureHeld ? 1 : 0, includeAudio: !pictureHeld, seedByte: 1, latentEdge: 32
        )
        let held = try #require(try await publishFull([earlier]).first)
        var take = try await freeze()
        let missing = take.requiredHubDigests.subtracting([held.sha256])
        #expect(missing.count == 2)
        let worker = RenderHub(token: "read", transport: hub)
        let pins = try await worker.pin(&take, in: project, repositories: ["datasets/\(held.repo)@main"]) { builds in
            #expect(Set(builds.flatMap(\.files).map(\.sha256)) == missing)
            return try await publish(builds)
        }
        let ava = try #require(project.refPackBuilds(slug: "ava").first)
        #expect(ava.receipt.hubSources?.count == 1)
        #expect(ava.publishedOrigin(pictureHeld ? .refpackVisual : .refpackAudio) == nil)
        #expect(ava.publishedOrigin(pictureHeld ? .refpackAudio : .refpackVisual) != nil)
        #expect(Set(pins.keys) == take.requiredHubDigests && hub.uploads == 3)
    }

    @Test func aCopiedProjectPinsBytesAlreadyOnTheHubWithoutUploading() async throws {
        let root = temporaryTestDirectory("refpack-publish-original")
        let copy = temporaryTestDirectory("refpack-publish-copy")
        defer { [root, copy].forEach { try? FileManager.default.removeItem(at: $0) } }
        let original = try writeTestRefPackBuild(in: root, slug: "room", name: "Room", role: .location)
        let published = try await publishFull([original])
        // The same build in another folder has no recorded origin.
        let moved = try writeTestRefPackBuild(in: copy, slug: "room", name: "Room", role: .location)
        #expect(RefPackPublishing.pending(moved).count == 1)
        let reused = try await publishFull([moved])
        #expect(reused.map(\.path) == published.map(\.path) && reused.map(\.sha256) == published.map(\.sha256))
        #expect(hub.uploads == 1 && hub.commitCount == 1)
    }

    @Test func aPublicRepoIsRefusedBeforeAnyUpload() async throws {
        let root = temporaryTestDirectory("refpack-publish-public")
        defer { try? FileManager.default.removeItem(at: root) }
        let built = try writeTestRefPackBuild(in: root, slug: "room", name: "Room", role: .location)
        hub.makePublic()
        await #expect(throws: StudioError.self) { try await publishFull([built]) }
        #expect(hub.uploads == 0 && RefPackPublishing.pending(built).count == 1)
    }

    @Test(arguments: [403, 429, 503])
    func aSourceTheReadTokenCannotReachStopsBeforeUploadOrRental(status: Int) async throws {
        let root = temporaryTestDirectory("refpack-publish-unreadable")
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, freeze) = try await fitting(at: root)
        let frozen = try await freeze()
        _ = try await publishFull(["ava", "suit"].compactMap { project.refPackBuilds(slug: $0).first })
        hub.revokeRead(status: status)
        var take = frozen
        var publications = 0
        do {
            _ = try await RenderHub(token: "read", transport: hub).pin(&take, in: project, repositories: []) { _ in
                publications += 1
                return []
            }
            Issue.record("An unreadable source must stop the render.")
        } catch {
            let message = StudioSession.describe(error)
            #expect(message.contains("datasets/artist/conceptstudio-refpacks") && message.contains("HTTP \(status)"))
            #expect(message.contains("read permission") == (status == 403))
            #expect(message.contains("Try again.") == (status != 403))
            #expect(message.contains("Nothing was uploaded or rented."))
        }
        #expect(publications == 0 && hub.uploads == 3 && hub.commitCount == 1)
    }

    @Test(arguments: [403, 429, 503])
    func aFirstUploadTheWorkerThenCannotReadSaysWhereTheRefPacksWent(status: Int) async throws {
        let root = temporaryTestDirectory("refpack-publish-denied")
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, freeze) = try await fitting(at: root)
        let worker = RenderHub(token: "read", transport: hub)
        // A fine-grained read token without the new repo: the upload succeeds, the worker is refused.
        hub.revokeRead(status: status)
        var take = try await freeze()
        do {
            _ = try await worker.pin(&take, in: project, repositories: []) { try await publish($0) }
            Issue.record("A worker that cannot read the published RefPacks must stop the render.")
        } catch {
            let message = StudioSession.describe(error)
            #expect(message.contains("uploaded to your private repo artist/conceptstudio-refpacks"))
            #expect(message.contains("Ava") && message.contains("Suit"))
            #expect(message.contains("HTTP \(status)") && message.contains("nothing was rented"))
            #expect(message.contains("read permission") == (status == 403))
            #expect(message.contains("Try again.") == (status != 403))
            #expect(!message.contains("Nothing was uploaded"))
        }
        #expect(hub.uploads == 3 && hub.commitCount == 1)
        // Once the token is granted the repo, the same take renders without sending anything again.
        hub.grantRead()
        let pins = try await worker.pin(&take, in: project, repositories: []) { _ in
            Issue.record("Nothing is left to publish.")
            return []
        }
        #expect(Set(pins.keys) == take.requiredHubDigests && hub.uploads == 3 && hub.commitCount == 1)
    }
}

extension ReferenceAssetRecord {
    /// Where one artifact of this build lives on the Hub.
    func publishedOrigin(_ kind: ShotsMedia.ReferenceAssetArtifact.Kind) -> HubArtifactOrigin? {
        receipt.hubSources?.last { $0.sha256 == artifact(for: kind)?.sha256 }
    }
}
