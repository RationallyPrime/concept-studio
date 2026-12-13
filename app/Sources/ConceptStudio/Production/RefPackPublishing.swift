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
        let published = try await publishFiles(
            builds.flatMap(\.1), repo: repo(owner: owner), client: client,
            message: "Publish RefPacks from Concept Studio", onProgress: onProgress
        )
        var remaining = published[...]
        for (record, files) in builds {
            try save(Array(remaining.prefix(files.count)), on: record)
            remaining = remaining.dropFirst(files.count)
        }
        return published
    }

    static func publishFiles(
        _ files: [File], repo: RepoID, client: HubClient, message: String,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> [HubArtifactOrigin] {
        for file in files {
            guard try RunArtifacts.sha256(of: file.url) == file.sha256 else {
                throw StudioError.message("Restore the original bytes before publishing \(file.path).")
            }
        }
        try await client.createRepo(repo, private: true)
        do {
            try await client.requirePrivateDataset(repo)
        } catch is ConfigurationError {
            throw StudioError.message("\(repo.id) is public. Make it private on Hugging Face, then publish again.")
        }
        // Bytes already in the repo (a copied project, an earlier upload) are pinned where they are.
        let head = try await client.revisionSHA(repo: repo, revision: "main", kind: .dataset)
        let stored = try await client.listFiles(repo: repo, revision: head).filter(\.isLFS)
        let present = Dictionary(stored.map { ($0.oid, $0.path) }, uniquingKeysWith: { first, _ in first })
        let missing = files.filter { present[$0.sha256] == nil }
        var seenPaths = Set<String>()
        let uploads = missing.filter { seenPaths.insert($0.path).inserted }
        let commit = uploads.isEmpty ? head : try await client.commit(
            repo: repo, operations: uploads.map { .addFile(path: $0.path, url: $0.url) },
            message: message, onProgress: onProgress
        ).commitOID
        return files.map {
            HubArtifactOrigin(
                kind: .dataset, repo: repo.id, commit: commit, path: present[$0.sha256] ?? $0.path, sha256: $0.sha256
            )
        }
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

extension ReferenceAssetRecord {
    /// Where one artifact of this build lives on the Hub. A stills-only renderer asks for the
    /// visual file alone, so companion audio never travels with it.
    func publishedOrigin(_ kind: ShotsMedia.ReferenceAssetArtifact.Kind) -> HubArtifactOrigin? {
        guard let digest = artifact(for: kind)?.sha256.lowercased(), !digest.isEmpty else { return nil }
        return receipt.hubSources?.last { $0.sha256 == digest }
    }
}

@MainActor
extension RenderHub {
    /// Pin every frozen file on the Hub. Only RefPack files that no readable repo holds are published.
    /// A repo the read token cannot open stops the render before any rental, and the message says
    /// whether a RefPack had already left the Mac by then.
    func pin(
        _ take: inout TakeRecord, in project: ProductionProject, repositories: [String],
        publish: @MainActor ([ReferenceAssetRecord]) async throws -> [HubArtifactOrigin]
    ) async throws -> [String: RenderHubFile] {
        let digests = take.requiredHubDigests
        let known = repositories + take.inputs.compactMap(\.publishedRepo)
        var origins = take.inputs.flatMap { $0.hubSources ?? [] }
        // A build published after this take was frozen is already pinned on its receipt.
        origins += project.refPackOrigins(holding: digests.subtracting(origins.map(\.sha256)))
        let grant = "Give the read token read access to that repo on Hugging Face, then render again."
        let pins: [String: RenderHubFile]
        do {
            pins = try await resolve(digests, repositories: known, origins: origins, allowMissing: true)
        } catch let blocked as RenderHubUnreadable {
            throw StudioError.message(
                "The read token cannot read \(blocked.repo). \(grant) Nothing was uploaded or rented."
            )
        }
        guard pins.count < digests.count else { return pins }
        let local = project.refPackBuilds(holding: digests.subtracting(pins.keys))
        let added = local.isEmpty ? [] : try await publish(local)
        origins += added
        for index in take.inputs.indices where take.inputs[index].role == "refpack" && !added.isEmpty {
            take.inputs[index].hubSources = (take.inputs[index].hubSources ?? []) + added
        }
        do {
            return try await resolve(digests, repositories: known, origins: origins)
        } catch let blocked as RenderHubUnreadable {
            guard let destination = added.first?.repo else {
                throw StudioError.message(
                    "The read token cannot read \(blocked.repo). \(grant) Nothing was uploaded or rented."
                )
            }
            let names = local.map(\.name).joined(separator: ", ")
            throw StudioError.message(
                "\(names) \(local.count == 1 ? "was" : "were") uploaded to your private repo \(destination) "
                    + "and \(local.count == 1 ? "stays" : "stay") there, but the read token cannot read "
                    + "\(blocked.repo). \(grant) Nothing uploads twice, and nothing was rented."
            )
        }
    }
}

extension ProductionProject {
    /// Builds in this production whose RefPack files a serverless take would have to upload.
    func refPacksPendingPublication(for routes: [ShotRoute]) -> [ReferenceAssetRecord] {
        ((try? resolvedRefPackSelection(for: routes))?.records ?? [])
            .filter { !RefPackPublishing.pending($0).isEmpty }
    }

    func refPackOrigins(holding digests: Set<String>) -> [HubArtifactOrigin] {
        ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: directory))
            .flatMap { $0.receipt.hubSources ?? [] }.filter { digests.contains($0.sha256) }
    }

    func refPackBuilds(holding digests: Set<String>) -> [ReferenceAssetRecord] {
        ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: directory)).filter {
            RefPackPublishing.pending($0).contains { digests.contains($0.sha256) }
        }
    }
}

extension StudioSession {
    func publishRefPacks(_ records: [ReferenceAssetRecord]) async throws -> [HubArtifactOrigin] {
        // Only the Settings page loads the sign-in; a render straight after launch has not seen it yet.
        if !demoMode, !huggingFace.isConnected { await huggingFace.load() }
        guard !demoMode, huggingFace.isConnected, let owner = huggingFace.username else {
            throw StudioError.message("Sign in to Hugging Face in Settings so the RefPacks can be uploaded.")
        }
        message = "Uploading RefPacks to \(owner)/\(RefPackPublishing.repoName)…"
        return try await RefPackPublishing.publish(records, owner: owner, client: hubClient())
    }
}
