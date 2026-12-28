import ConceptCore
import CryptoKit
import Foundation

/// A private per-account dataset. A path identifies the computation, the pinned file identifies its result.
struct NativeH3Cache: Sendable {
    /// A stream read consumes the upload receipt. Keep its file facts with the original cache
    /// destination until the verified pin replaces them. The upload ticket never leaves memory.
    struct Pending: Codable {
        let owner: String
        let path: String
        var receipt: JSONObject?
    }

    static let name = "conceptstudio-h3-cache"
    /// Existing preparations were keyed with this literal. Repackaging the same encoder
    /// must preserve that namespace. Bump it when the conditioning computation changes.
    private static let conditioningVersion =
        "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:native-h3-ref2va-cf5bd98ab169"
            + "@sha256:83bcf390b319dd7888fb1fc5dd05c42b99f52d572b8940804d6676c50feddddf"
    let repo: RepoID
    let writer: HubClient
    let reader: HubClient

    func open() async throws {
        try await writer.createRepo(repo, private: true)
        try await reader.requirePrivateDataset(repo)
    }

    /// Mirror the fields in h3_conditioning.binding. The worker independently validates the tensor.
    static func path(_ payload: JSONObject) throws -> String {
        guard let graph = payload["graph"]?.objectValue, let assets = payload["assets"]?.objectValue else {
            throw StudioError.message("Missing native render inputs.")
        }
        var draft = H3CockpitGraph.Draft(graph)
        draft.set("15", "run_name", nil)
        draft.set("15", "seed", nil)
        draft.set("71", "base_seed", nil)
        guard let raw = draft.input("35", "shots_json")?.stringValue,
              let beats = try JSONValue(parsing: Data(raw.utf8)).arrayValue else {
            throw StudioError.message("Missing native shot text.")
        }
        try draft.set("35", "shots_json", .array(beats.map {
            guard var beat = $0.objectValue else { throw StudioError.message("Check the native shot text.") }
            beat["seed_offset"] = nil
            return .object(beat)
        }))
        let digests = try JSONObject(assets.pairs.map { name, asset in
            guard let digest = asset.objectValue?["sha256"]?.stringValue else {
                throw StudioError.message("Missing native asset checksum.")
            }
            return (name, .string(digest))
        })
        let route = ServerlessRenderRoute.nativeH3
        let input: JSONValue = .array([
            .string(route.revision), .string(conditioningVersion), .object(draft.nodes), .object(digests),
        ])
        let hash = SHA256.hash(data: ordered(input).pythonDumpsData())
        return "encoded/" + hash.map { String(format: "%02x", $0) }.joined() + ".safetensors"
    }

    private static func ordered(_ value: JSONValue) -> JSONValue {
        switch value {
        case let .object(object):
            .object(JSONObject(object.pairs.sorted { $0.key < $1.key }.map { ($0.key, ordered($0.value)) }))
        case let .array(items): .array(items.map(ordered))
        default: value
        }
    }

    func lookup(_ path: String) async throws -> RenderHubFile? {
        let revision = try await reader.revisionSHA(repo: repo, revision: "main", kind: .dataset)
        return try await pinned(path, revision: revision)
    }

    func commit(_ upload: JSONObject, path: String) async throws -> RenderHubFile {
        guard upload["path"] == .string("conditioning.safetensors"),
              let digest = upload["sha256"]?.stringValue, digest.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let bytes = upload["size"]?.intValue, (1 ... 256 << 20).contains(bytes) else {
            throw StudioError.message("Invalid private upload receipt.")
        }
        let file = HubFile(path: path, size: bytes, oid: digest, isLFS: true)
        let revision = try await writer.commitWorkerFile(repo: repo, file: file)
        guard let result = try await pinned(path, revision: revision),
              result.bytes == bytes, result.sha256 == digest else {
            throw StudioError.message("Hugging Face could not verify the prepared shot.")
        }
        return result
    }

    private func pinned(_ path: String, revision: String) async throws -> RenderHubFile? {
        guard let file = try await reader.workerFile(repo: repo, path: path, revision: revision) else { return nil }
        guard file.oid.wholeMatch(of: /[0-9a-f]{64}/) != nil, (1 ... 256 << 20).contains(file.size) else {
            throw StudioError.message("Check the private render cache.")
        }
        let url = try reader.downloadURL(repo: repo, path: path, revision: revision, kind: .dataset)
        return RenderHubFile(url: url.absoluteString, sha256: file.oid, bytes: file.size)
    }
}
