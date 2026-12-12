import ConceptCore
import Foundation
import ShotsMedia

/// Puts built RefPack files in one private dataset on the user's Hub account so a serverless
/// worker can read them. The publishing credential stays on this Mac.
enum RefPackPublishing {
    static let repoName = "conceptstudio-refpacks"

    struct File: Equatable, Sendable {
        let url: URL
        let path: String
        let sha256: String
        let bytes: Int
    }

    static func repo(owner: String) throws -> RepoID {
        try RepoID("\(owner)/\(repoName)")
    }

    /// The RefPack files of one build that have no recorded Hub origin.
    static func pending(_ record: ReferenceAssetRecord) -> [File] {
        let known = Set((record.receipt.hubSources ?? []).map(\.sha256))
        let build = record.buildDirectory.lastPathComponent
        return [(ShotsMedia.ReferenceAssetArtifact.Kind.refpackVisual, "visual"), (.refpackAudio, "audio")].compactMap {
            guard let artifact = record.artifact(for: $0.0), let url = record.artifactURL(for: $0.0) else { return nil }
            let digest = artifact.sha256.lowercased()
            guard !digest.isEmpty, !known.contains(digest) else { return nil }
            return File(
                url: url, path: "\(record.slug)/\(build).\($0.1).safetensors", sha256: digest,
                bytes: artifact.sizeBytes
            )
        }
    }

    /// Uploads every pending file in one commit and records the pinned origin on each build's receipt.
    static func publish(
        _ records: [ReferenceAssetRecord], owner: String, client: HubClient,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> [HubArtifactOrigin] {
        var seen = Set<URL>()
        let builds = records.filter { seen.insert($0.buildDirectory).inserted }.map { ($0, pending($0)) }
            .filter { !$0.1.isEmpty }
        guard !builds.isEmpty else { return [] }
        for file in builds.flatMap(\.1) {
            guard try RunArtifacts.sha256(of: file.url) == file.sha256 else {
                throw StudioError.message("Restore the original RefPack bytes before publishing.")
            }
        }
        let repo = try repo(owner: owner)
        try await client.createRepo(repo, private: true)
        do {
            try await client.requirePrivateDataset(repo)
        } catch is ConfigurationError {
            throw StudioError.message("\(repo.id) is public. Make it private on Hugging Face, then publish again.")
        }
        let commit = try await client.commit(
            repo: repo, operations: builds.flatMap(\.1).map { .addFile(path: $0.path, url: $0.url) },
            message: "Publish RefPacks from Concept Studio", onProgress: onProgress
        )
        var published: [HubArtifactOrigin] = []
        for (record, files) in builds {
            let origins = files.map {
                HubArtifactOrigin(
                    kind: .dataset, repo: repo.id, commit: commit.commitOID, path: $0.path, sha256: $0.sha256
                )
            }
            try save(origins, on: record)
            published += origins
        }
        return published
    }

    /// Keep every pod receipt field, including those the shared catalog does not project.
    private static func save(_ origins: [HubArtifactOrigin], on build: ReferenceAssetRecord) throws {
        let url = build.buildDirectory.appendingPathComponent("receipt.json")
        let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard var fields = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw StudioError.message("The RefPack receipt is invalid.")
        }
        let all = (build.receipt.hubSources ?? []) + origins
        fields["hub_sources"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(all))
        try AtomicFile.write(JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), to: url)
        if let modified {
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
    }
}

extension ProductionProject {
    /// Builds in this production whose RefPack files a serverless take would have to upload.
    func refPacksPendingPublication(for routes: [ShotRoute]) -> [ReferenceAssetRecord] {
        ((try? resolvedRefPackSelection(for: routes))?.records ?? [])
            .filter { !RefPackPublishing.pending($0).isEmpty }
    }

    func refPackBuilds(holding digests: Set<String>) -> [ReferenceAssetRecord] {
        ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: directory)).filter {
            RefPackPublishing.pending($0).contains { digests.contains($0.sha256) }
        }
    }
}

extension StudioSession {
    func publishRefPacks(_ records: [ReferenceAssetRecord]) async throws -> [HubArtifactOrigin] {
        guard !demoMode, huggingFace.isConnected, let owner = huggingFace.username else {
            throw StudioError.message("Sign in to Hugging Face in Settings so the RefPacks can be uploaded.")
        }
        message = "Uploading RefPacks to \(owner)/\(RefPackPublishing.repoName)…"
        return try await RefPackPublishing.publish(records, owner: owner, client: hubClient())
    }
}
