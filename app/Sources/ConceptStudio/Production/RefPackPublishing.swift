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

    /// Keep the exact files authorized for transfer with the receipt that should record them.
    typealias Upload = (record: ReferenceAssetRecord, files: [File])

    /// Pinning can find a subset on the Hub. It must never add a file or change the destination.
    struct Review {
        let owner: String
        let files: [File]
    }

    static func repo(owner: String) throws -> RepoID {
        try RepoID("\(owner)/\(repoName)")
    }

    static func mediaNotice(_ files: [File]) -> String {
        let visual = files.contains { $0.path.hasSuffix(".visual.safetensors") }
        let audio = files.contains { $0.path.hasSuffix(".audio.safetensors") }
        if visual, audio {
            return "The encoded reference pictures and audio may contain recognisable faces and voices."
        }
        if audio { return "The encoded reference audio may include recognisable voices." }
        return "The encoded reference pictures may show recognisable faces."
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

    /// Publish only the selected files and record the pinned origins on their builds.
    static func publish(
        _ builds: [Upload], owner: String, client: HubClient,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> [HubArtifactOrigin] {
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
            guard try file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize == file.bytes,
                  try RunArtifacts.sha256(of: file.url) == file.sha256 else {
                throw StudioError.message("Restore the original bytes before publishing \(file.path).")
            }
        }
        do {
            try await client.createRepo(repo, private: true)
        } catch let error as ConfigurationError {
            throw StudioError.message(error.message)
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

    /// Read the latest version so a second publication keeps any earlier origins.
    private static func save(_ origins: [HubArtifactOrigin], on build: ReferenceAssetRecord) throws {
        let url = build.buildDirectory.appendingPathComponent("receipt.json")
        let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        var receipt = try JSONDecoder().decode(ReferenceAssetReceipt.self, from: Data(contentsOf: url))
        guard receipt.artifacts == build.receipt.artifacts else {
            throw StudioError.message("The RefPack changed during publication. Check the selected build.")
        }
        receipt.hubSources = (receipt.hubSources ?? []) + origins
        try AtomicFile.write(JSONEncoder().encode(receipt), to: url)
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
        allowLocalAdapters: Bool = false,
        publish: @MainActor ([RefPackPublishing.Upload]) async throws -> [HubArtifactOrigin]
    ) async throws -> [String: RenderHubFile] {
        let digests = take.requiredHubDigests
        let known = repositories + take.inputs.compactMap(\.publishedRepo)
        var origins = take.inputs.flatMap { $0.hubSources ?? [] }
        // A build published after this take was frozen is already pinned on its receipt.
        origins += project.refPackOrigins(holding: digests.subtracting(origins.map(\.sha256)))
        var uploaded: String?
        do {
            let pins = try await resolve(digests, repositories: known, origins: origins, allowMissing: true)
            guard pins.count < digests.count else { return pins }
            let missing = take.requiredRefPackDigests.subtracting(pins.keys)
            let local = project.refPacksPendingPublication(for: take.request.routes, matching: missing)
            let added = local.isEmpty ? [] : try await publish(local)
            if let destination = added.first?.repo {
                let names = local.map(\.record.name).joined(separator: ", ")
                uploaded = "\(names) \(local.count == 1 ? "was" : "were") uploaded to your private repo \(destination) "
                    + "and \(local.count == 1 ? "stays" : "stay") there."
                origins += added
                for index in take.inputs.indices where take.inputs[index].role == "refpack" {
                    take.inputs[index].hubSources = (take.inputs[index].hubSources ?? []) + added
                }
            }
            let localAdapters = Set(take.inputs.filter {
                $0.role == "adapter" && $0.publishedRepo == nil && ($0.hubSources ?? []).isEmpty
            }.map(\.digest))
            if allowLocalAdapters, !localAdapters.isEmpty {
                let found = added.isEmpty ? pins : try await resolve(
                    digests, repositories: known, origins: origins, allowMissing: true
                )
                if digests.subtracting(found.keys)
                    .isSubset(of: localAdapters.subtracting(take.requiredRefPackDigests)) {
                    return found
                }
            }
            return try await resolve(digests, repositories: known, origins: origins)
        } catch let blocked as RenderHubUnreadable {
            guard let uploaded else {
                throw StudioError.message("\(blocked.localizedDescription) Nothing was uploaded or rented.")
            }
            throw StudioError.message(
                "\(uploaded) \(blocked.localizedDescription) Nothing uploads twice, and nothing was rented."
            )
        }
    }
}

extension ProductionProject {
    /// The sheet and preflight exclude any digest already published by any build. Pinning further
    /// narrows this to the frozen bundle parts that the read token couldn't find in the supplied repos.
    func refPacksPendingPublication(
        for routes: [ShotRoute], matching digests: Set<String>? = nil
    ) -> [RefPackPublishing.Upload] {
        guard let selection = try? resolvedRefPackSelection(for: routes) else { return [] }
        var needed = digests ?? Set(selection.entries.compactMap(\.contentDigest))
        guard !needed.isEmpty else { return [] }
        needed.subtract(refPackOrigins(holding: needed).map(\.sha256))
        return selection.records.compactMap { record in
            let files = RefPackPublishing.pending(record).filter { needed.remove($0.sha256) != nil }
            return files.isEmpty ? nil : (record, files)
        }
    }

    func refPackOrigins(holding digests: Set<String>) -> [HubArtifactOrigin] {
        ReferenceAssetCatalog.builds(in: ReferenceAssetCatalog.folder(inProject: directory))
            .flatMap { $0.receipt.hubSources ?? [] }.filter { digests.contains($0.sha256) }
    }
}

extension StudioSession {
    func refPackPublisher() async throws -> String {
        guard !demoMode, let owner = try await huggingFace.loadPublishingProfile() else {
            throw StudioError.message("Sign in to Hugging Face in Settings so the RefPacks can be uploaded.")
        }
        guard !demoMode else { throw CancellationError() }
        return owner
    }

    func publishRefPacks(
        _ builds: [RefPackPublishing.Upload], approved: RefPackPublishing.Review?
    ) async throws -> [HubArtifactOrigin] {
        try Task.checkCancellation()
        guard let approved, builds.flatMap(\.files).allSatisfy(approved.files.contains) else {
            throw StudioError.message(
                "A RefPack still needs uploading. Sign in to Hugging Face and review the upload before continuing."
            )
        }
        guard !demoMode, !huggingFace.isBusy, huggingFace.isConnected,
              let owner = huggingFace.username, owner == approved.owner else {
            throw StudioError.message("The Hugging Face account changed. Review the upload again.")
        }
        message = "Uploading RefPacks to \(owner)/\(RefPackPublishing.repoName)…"
        return try await RefPackPublishing.publish(builds, owner: owner, client: hubClient())
    }
}
