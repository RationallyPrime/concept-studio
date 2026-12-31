import ConceptCore
import Foundation

/// Reads captioning provider keys from an environment dictionary without mutating process state.
struct EnvironmentKeyStore: KeyStore {
    let environment: [String: String]

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    var vllmBaseURL: String? {
        nonEmpty(environment["VLLM_BASE_URL"])
    }

    func apiKey(for provider: Provider) throws -> String? {
        let variable = switch provider {
        case .google: "GOOGLE_API_KEY"
        case .anthropic: "ANTHROPIC_API_KEY"
        case .openai: "OPENAI_API_KEY"
        case .xai: "XAI_API_KEY"
        case .meta: "META_API_KEY"
        case .openrouter: "OPENROUTER_API_KEY"
        case .vercel: "VERCEL_AI_GATEWAY_API_KEY"
        case .gateway: "PYDANTIC_AI_GATEWAY_API_KEY"
        case .vllm: "VLLM_API_KEY"
        }
        return nonEmpty(environment[variable])
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// Shared `ConceptCore` Hub dataset pull, job transfer, and private Hub caption write-back helpers.
/// Always enforces private dataset repositories before uploading jobs or captions, preserves
/// repo-relative sidecar paths, rejects colliding stems or nested metadata layouts that root-only
/// commits cannot update safely, and confines reads/writes against symlink escapes.
enum CaptionHubTransfer {
    static let jobPath = "concept-captioner/job.yaml"

    struct PullResult: Encodable, Equatable {
        let repo: String
        let revision: String
        let destination: String
        let downloadedMedia: [String]
        let skippedExistingMedia: [String]
        let writtenSidecars: [String]
        let skippedHumanFinal: [String]
    }

    struct JobTransferResult: Encodable, Equatable {
        let repo: String
        let revision: String
        let path: String
        let commitOID: String?
        let destination: String?
    }

    static func hubToken(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        tokenFile: URL? = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/token")
    ) -> String? {
        for key in ["HF_TOKEN", "HUGGING_FACE_HUB_TOKEN"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                return value
            }
        }
        if let tokenFile,
           let text = try? String(contentsOf: tokenFile, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    /// Downloads media and matching repo-relative sidecars from an imagefolder Hub dataset into `destination`.
    /// Rejects colliding stems, path traversal, and intermediate symlink escapes. Never overwrites existing
    /// local media or sidecars unless `overwrite == true`, and never overwrites `"source": "human"` pairs.
    static func pull(
        client: HubClient,
        repo: RepoID,
        to destination: URL,
        revision: String = "main",
        captionColumn: String = "caption",
        overwrite: Bool = false
    ) async throws -> PullResult {
        let source = try await HubFolderSource.open(
            client: client, repo: repo, revision: revision, captionColumn: captionColumn
        )
        try rejectCollidingStems(in: source.files.map(\.path), flattenDirectories: false)
        let root = destination.standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let rowsByPath = Dictionary(uniqueKeysWithValues: source.rows.map { ($0.fileName, $0) })

        var downloaded: [String] = []
        var skippedExisting: [String] = []
        var writtenSidecars: [String] = []
        var skippedHuman: [String] = []

        for file in source.files {
            let mediaURL = try confinedURL(relativePath: file.path, within: root)
            let captionURL = try confinedURL(
                relativePath: sidecarRelativePath(for: file.path, ext: "txt"),
                within: root
            )
            let recordURL = try confinedURL(
                relativePath: sidecarRelativePath(for: file.path, ext: "json"),
                within: root
            )

            if isHumanFinalRecord(at: recordURL, sampleID: file.path) {
                skippedHuman.append(file.path)
                continue
            }
            if !overwrite, FileManager.default.fileExists(atPath: mediaURL.path) {
                skippedExisting.append(file.path)
                continue
            }

            let bytes = try await client.download(repo: repo, path: file.path, revision: revision)
            try AtomicFile.write(bytes, to: mediaURL)
            downloaded.append(file.path)

            if let row = rowsByPath[file.path], row.caption != nil || row.record != nil {
                if !overwrite, FileManager.default.fileExists(atPath: captionURL.path) {
                    continue
                }
                if let record = row.record {
                    try AtomicFile.write(record.jsonValue.pythonDumpsData(indent: 1), to: recordURL)
                }
                if let caption = row.caption {
                    try AtomicFile.write(text: caption, to: captionURL)
                }
                writtenSidecars.append(file.path)
            }
        }
        return PullResult(
            repo: repo.id,
            revision: revision,
            destination: root.path,
            downloadedMedia: downloaded,
            skippedExistingMedia: skippedExisting,
            writtenSidecars: writtenSidecars,
            skippedHumanFinal: skippedHuman
        )
    }

    /// Validates `jobURL`, verifies `repo` is a private dataset, and commits `concept-captioner/job.yaml`.
    static func pushJob(
        from jobURL: URL,
        client: HubClient,
        repo: RepoID,
        revision: String = "main",
        message: String = "Update concept-captioner/job.yaml"
    ) async throws -> JobTransferResult {
        _ = try Job.load(contentsOf: jobURL)
        let data = try Data(contentsOf: jobURL)
        try await client.requirePrivateDataset(repo)
        let commit = try await client.commit(
            repo: repo,
            operations: [.add(path: jobPath, data: data)],
            message: message,
            revision: revision
        )
        return JobTransferResult(
            repo: repo.id, revision: revision, path: jobPath, commitOID: commit.commitOID, destination: nil
        )
    }

    /// Downloads `concept-captioner/job.yaml`, validates it as a `Job`, and writes it atomically to `destination`.
    static func fetchJob(
        client: HubClient,
        repo: RepoID,
        to destination: URL,
        revision: String = "main"
    ) async throws -> JobTransferResult {
        let data = try await client.download(repo: repo, path: jobPath, revision: revision)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigurationError("\(jobPath) in \(repo.id) is not valid UTF-8.")
        }
        _ = try Job.load(yaml: text)
        let target = destination.standardizedFileURL
        try AtomicFile.write(data, to: target)
        return JobTransferResult(
            repo: repo.id, revision: revision, path: jobPath, commitOID: nil, destination: target.path
        )
    }

    /// Writes local repo-relative sidecar captions and response records back to a private Hub imagefolder
    /// dataset through `HubFolderSink`. Rejects nested `metadata.jsonl` layouts, colliding stems, symlink
    /// escapes, and public destinations. Makes zero Hub commits when no local sidecars differ from remote rows.
    static func writeBackProjectCaptions(
        imagesDirectory: URL,
        client: HubClient,
        repo: RepoID,
        revision: String = "main",
        captionColumn: String = "caption",
        message: String = "Add captions (concept-captioner)",
        push: Bool = true
    ) async throws -> JSONObject {
        try await rejectNestedMetadata(client: client, repo: repo, revision: revision)
        let origin = try await HubFolderSource.open(
            client: client, repo: repo, revision: revision, captionColumn: captionColumn
        )
        try rejectCollidingStems(in: origin.files.map(\.path), flattenDirectories: false)
        let root = imagesDirectory.standardizedFileURL
        let rowsByPath = Dictionary(uniqueKeysWithValues: origin.rows.map { ($0.fileName, $0) })
        let sink = try HubFolderSink(
            client: client,
            repo: repo,
            origin: .hub(origin),
            captionColumn: captionColumn,
            revision: revision,
            private: nil,
            commitMessage: message,
            push: push
        )

        var updatedCount = 0
        for sampleID in try await origin.sampleIDs() {
            let captionURL = try confinedURL(
                relativePath: sidecarRelativePath(for: sampleID, ext: "txt"), within: root
            )
            let recordURL = try confinedURL(
                relativePath: sidecarRelativePath(for: sampleID, ext: "json"), within: root
            )
            let localCaption = readRegularUTF8(at: captionURL)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveCaption = localCaption?.isEmpty == false ? localCaption : nil
            let localRecord = readRegularRecord(at: recordURL, sampleID: sampleID)
            guard effectiveCaption != nil || localRecord != nil else { continue }

            let remoteRow = rowsByPath[sampleID]
            if let existing = try await sink.record(sampleID), existing.isHumanFinal,
               localRecord?.isHumanFinal != true {
                continue
            }
            if remoteRow?.caption == effectiveCaption, remoteRow?.record == localRecord {
                continue
            }
            let effectiveRecord = localRecord ?? ResponseRecord(
                sampleID: sampleID,
                status: .written,
                source: "human",
                skill: "",
                profile: "",
                captioner: ModelNames(requested: ""),
                critic: nil
            )
            try await sink.write(sampleID, caption: effectiveCaption, record: effectiveRecord)
            updatedCount += 1
        }

        if updatedCount == 0 {
            let materialized = await sink.materialize()
            let captionCount = materialized.rows.count { $0.caption?.isEmpty == false }
            return [
                "repo_id": .string(repo.id),
                "rows": .int(materialized.rows.count),
                "captions": .int(captionCount),
                "updated": .int(0),
                "pushed": .bool(false),
            ]
        }
        var summary = try await sink.finalize()
        summary["updated"] = .int(updatedCount)
        return summary
    }

    /// Rejects any nested `*/metadata.jsonl` because `HubFolderSource` gives nested metadata precedence
    /// over root `metadata.jsonl`, so a root-only commit would silently fail to take effect.
    static func rejectNestedMetadata(client: HubClient, repo: RepoID, revision: String) async throws {
        let files = try await client.listFiles(repo: repo, revision: revision)
        let nested = files.map(\.path).filter {
            $0 != ImageFolderMetadata.fileName && $0.hasSuffix("/" + ImageFolderMetadata.fileName)
        }
        guard nested.isEmpty else {
            throw ConfigurationError(
                "Dataset '\(repo.id)' contains nested metadata (\(nested[0])). "
                    + "Root-only Hub write-back is refused because nested metadata.jsonl overrides root rows."
            )
        }
    }

    /// Ensures `--to-repo` only writes to a new or empty dataset so unrelated images or human captions
    /// in an existing repository can never be replaced or misattributed.
    static func verifyTargetRepoIsNewOrEmpty(client: HubClient, repo: RepoID, revision: String) async throws {
        let files: [HubFile]
        do {
            files = try await client.listFiles(repo: repo, revision: revision)
        } catch let HubError.http(status, _) where status == 404 {
            return
        }
        let conflicting = files.map(\.path).filter { path in
            let name = path.split(separator: "/").last.map(String.init) ?? path
            return name == ImageFolderMetadata.fileName
                || Sources.mediaSuffixes.contains(Sources.suffix(of: name).lowercased())
        }
        guard conflicting.isEmpty else {
            throw ConfigurationError(
                "Target dataset '\(repo.id)' already contains media or metadata.jsonl (\(conflicting[0])). "
                    + "Use a new or empty private dataset for --to-repo to avoid replacing existing captions."
            )
        }
    }

    /// Rejects ambiguous stems (including different extensions like `a.png` + `a.jpg`, and across folders
    /// when `flattenDirectories` is true for flat `SidecarSink` output).
    static func rejectCollidingStems(in paths: [String], flattenDirectories: Bool) throws {
        var seen: [String: String] = [:]
        for path in paths {
            let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let fileName = parts.last ?? path
            let stem = Sources.stem(of: fileName).lowercased()
            let folder = flattenDirectories ? "" : parts.dropLast().joined(separator: "/")
            let key = "\(folder)\u{0}\(stem)"
            if let existing = seen[key] {
                let scope = flattenDirectories ? "flat sidecar output" : "directory '\(folder.isEmpty ? "." : folder)'"
                throw ConfigurationError(
                    "Colliding sidecar stems in \(scope): '\(existing)' and '\(path)' would share the same sidecar."
                )
            }
            seen[key] = path
        }
    }

    static func sidecarRelativePath(for samplePath: String, ext: String) -> String {
        let parts = samplePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let stem = Sources.stem(of: parts.last ?? samplePath)
        let sidecarName = "\(stem).\(ext)"
        let folder = parts.dropLast()
        return folder.isEmpty ? sidecarName : (folder + [sidecarName]).joined(separator: "/")
    }

    /// Confines `relativePath` within `root`, rejecting traversal components and any existing symlink
    /// component (intermediate directory or leaf) that could escape the chosen root.
    static func confinedURL(relativePath: String, within root: URL) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains("\0") else {
            throw ConfigurationError("Unsafe dataset file path '\(relativePath)'.")
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.contains(".."), !parts.contains("."), !parts.contains("") else {
            throw ConfigurationError("Unsafe dataset file path '\(relativePath)'.")
        }
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        var cursor = canonicalRoot
        for part in parts {
            cursor = cursor.appendingPathComponent(part)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: cursor.path),
               let fileType = attrs[.type] as? FileAttributeType,
               fileType == .typeSymbolicLink {
                throw ConfigurationError("Refusing symlink component '\(part)' in path '\(relativePath)'.")
            }
            let resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
            guard resolved.path.hasPrefix(rootPrefix) else {
                throw ConfigurationError("Dataset file path '\(relativePath)' escapes destination folder.")
            }
        }
        return cursor.standardizedFileURL
    }

    private static func isHumanFinalRecord(at url: URL, sampleID: String) -> Bool {
        readRegularRecord(at: url, sampleID: sampleID)?.isHumanFinal == true
    }

    private static func readRegularUTF8(at url: URL) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func readRegularRecord(at url: URL, sampleID: String) -> ResponseRecord? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue,
              let data = try? Data(contentsOf: url),
              let json = try? JSONValue(parsing: data) else { return nil }
        return try? ResponseRecord(json: json, sampleID: sampleID)
    }
}
