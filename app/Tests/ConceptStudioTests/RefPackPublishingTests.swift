import ConceptCore
@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

@Suite("RefPack publishing")
struct RefPackPublishingTests {
    private final class Hub: HTTPTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        private var puts = 0
        var isPrivate = true

        var requests: [String] {
            lock.withLock { seen }
        }

        var uploads: Int {
            lock.withLock { puts }
        }

        func send(_ request: URLRequest) async throws -> HTTPResponse {
            let path = request.url?.path ?? ""
            lock.withLock { seen.append("\(request.httpMethod ?? "GET") \(path)") }
            func json(_ value: Any) throws -> HTTPResponse {
                try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: value))
            }
            let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any]
            if path.hasSuffix("/preupload/main") {
                let files = (body?["files"] as? [[String: Any]] ?? []).map {
                    ["path": $0["path"] ?? "", "uploadMode": "lfs"]
                }
                return try json(["files": files])
            }
            if path.hasSuffix("/info/lfs/objects/batch") {
                let objects = (body?["objects"] as? [[String: Any]] ?? []).map {
                    ["oid": $0["oid"] ?? "", "actions": ["upload": ["href": "https://cdn.example/\($0["oid"] ?? "")"]]]
                }
                return try json(["objects": objects])
            }
            if request.httpMethod == "PUT" {
                lock.withLock { puts += 1 }
                return HTTPResponse(status: 200)
            }
            if path.contains("/commit/") {
                return try json([
                    "commitOid": String(repeating: "c", count: 40), "commitUrl": "https://huggingface.co/commit",
                ])
            }
            return try json(["private": isPrivate])
        }
    }

    @Test func publishesPendingFilesOnceAndPinsThemOnTheReceipt() async throws {
        let root = temporaryTestDirectory("refpack-publish")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        let built = try writeTestRefPackBuild(
            in: root, slug: "room", name: "Room", role: .location, includeAudio: true
        )
        let pending = RefPackPublishing.pending(built)
        #expect(pending.map(\.path) == ["room/build-1.visual.safetensors", "room/build-1.audio.safetensors"])
        #expect(project.refPackBuilds(holding: [pending[0].sha256]).map(\.slug) == ["room"])

        let hub = Hub()
        let client = HubClient(token: "fixture", transport: hub)
        let origins = try await RefPackPublishing.publish([built, built], owner: "artist", client: client)
        #expect(origins.map(\.sha256) == pending.map(\.sha256))
        #expect(origins.allSatisfy {
            $0.kind == .dataset && $0.repo == "artist/conceptstudio-refpacks"
                && $0.commit == String(repeating: "c", count: 40)
        })
        #expect(hub.uploads == 2)
        #expect(hub.requests.first == "POST /api/repos/create")

        let saved = try #require(project.refPackBuilds(slug: "room").first)
        #expect(saved.receipt.hubSources == origins)
        #expect(saved.receipt.artifacts == built.receipt.artifacts)
        #expect(RefPackPublishing.pending(saved).isEmpty)
        #expect(project.refPackBuilds(holding: [pending[0].sha256]).isEmpty)
        #expect(try await RefPackPublishing.publish([saved], owner: "artist", client: client).isEmpty)
        #expect(hub.uploads == 2)
    }

    @Test func refusesAPublicRepoBeforeUploading() async throws {
        let root = temporaryTestDirectory("refpack-publish-public")
        defer { try? FileManager.default.removeItem(at: root) }
        let built = try writeTestRefPackBuild(in: root, slug: "room", name: "Room", role: .location)
        let hub = Hub()
        hub.isPrivate = false
        await #expect(throws: StudioError.self) {
            try await RefPackPublishing.publish(
                [built], owner: "artist", client: HubClient(token: "fixture", transport: hub)
            )
        }
        #expect(hub.uploads == 0)
        #expect(RefPackPublishing.pending(built).count == 1)
    }
}
