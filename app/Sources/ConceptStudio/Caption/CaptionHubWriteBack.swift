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
/// Always enforces private dataset repositories before uploading jobs or captions.
enum CaptionHubTransfer {
    static let jobPath = "concept-captioner/job.yaml"

    struct PullResult: Encodable, Equatable {
        let repo: String
        let revision: String
        let destination: String
        let downloadedMedia: [String]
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

    /// Downloads media and any existing captions/records from an imagefolder Hub dataset into `destination`.
    /// Rejects path traversal and never overwrites local sidecars marked `"source": "human"`.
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
        let root = destination.standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var downloaded: [String] = []
        var pulledPaths: Set<String> = []
        for file in source.files {
            let target = try confinedURL(relativePath: file.path, within: root)
            let bytes = try await client.download(repo: repo, path: file.path, revision: revision)
            try AtomicFile.write(bytes, to: target)
            downloaded.append(file.path)
            pulledPaths.insert(file.path)
        }

        let (written, skippedHuman) = try writePulledSidecars(
            rows: source.rows, pulledPaths: pulledPaths, within: root, overwrite: overwrite
        )
        return PullResult(
            repo: repo.id,
            revision: revision,
            destination: root.path,
            downloadedMedia: downloaded,
            writtenSidecars: written,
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

    /// Writes local project sidecar captions and response records back to a private Hub imagefolder dataset
    /// through `HubFolderSink` (defaulting to private verification). Commits only `metadata.jsonl` when
    /// targeting the origin dataset, preserves untouched remote rows, and never replaces a remote human-final
    /// record with a non-human record.
    static func writeBackProjectCaptions(
        imagesDirectory: URL,
        client: HubClient,
        repo: RepoID,
        revision: String = "main",
        captionColumn: String = "caption",
        message: String = "Add captions (concept-captioner)",
        push: Bool = true
    ) async throws -> JSONObject {
        let origin = try await HubFolderSource.open(
            client: client, repo: repo, revision: revision, captionColumn: captionColumn
        )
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
        let sidecars = try SidecarSink(directory: imagesDirectory)
        for sampleID in try await origin.sampleIDs() {
            let localCaption = try? String(contentsOf: sidecars.captionURL(for: sampleID), encoding: .utf8)
            let trimmedCaption = localCaption?.trimmingCharacters(in: .whitespacesAndNewlines)
            let localRecord = try await sidecars.record(sampleID)
            guard trimmedCaption?.isEmpty == false || localRecord != nil else { continue }
            if let existing = try await sink.record(sampleID), existing.isHumanFinal,
               localRecord?.isHumanFinal != true {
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
            try await sink.write(
                sampleID,
                caption: trimmedCaption?.isEmpty == false ? trimmedCaption : nil,
                record: effectiveRecord
            )
        }
        return try await sink.finalize()
    }

    private static func writePulledSidecars(
        rows: [MetadataRow],
        pulledPaths: Set<String>,
        within root: URL,
        overwrite: Bool
    ) throws -> (written: [String], skippedHumanFinal: [String]) {
        var written: [String] = []
        var skippedHuman: [String] = []
        for row in rows where pulledPaths.contains(row.fileName) {
            guard row.caption != nil || row.record != nil else { continue }
            let mediaURL = try confinedURL(relativePath: row.fileName, within: root)
            let stem = Sources.stem(of: mediaURL.lastPathComponent)
            let folder = mediaURL.deletingLastPathComponent()
            let captionURL = folder.appendingPathComponent("\(stem).txt")
            let recordURL = folder.appendingPathComponent("\(stem).json")
            if let existingData = try? Data(contentsOf: recordURL),
               let existingJSON = try? JSONValue(parsing: existingData),
               let existingRecord = try? ResponseRecord(json: existingJSON, sampleID: row.fileName),
               existingRecord.isHumanFinal {
                skippedHuman.append(row.fileName)
                continue
            }
            if !overwrite, FileManager.default.fileExists(atPath: captionURL.path) {
                continue
            }
            if let record = row.record {
                try AtomicFile.write(record.jsonValue.pythonDumpsData(indent: 1), to: recordURL)
            }
            if let caption = row.caption {
                try AtomicFile.write(text: caption, to: captionURL)
            }
            written.append(row.fileName)
        }
        return (written, skippedHuman)
    }

    private static func confinedURL(relativePath: String, within root: URL) throws -> URL {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\0") else {
            throw ConfigurationError("Unsafe dataset file path '\(relativePath)'.")
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(".."), !parts.contains("."), !parts.contains("") else {
            throw ConfigurationError("Unsafe dataset file path '\(relativePath)'.")
        }
        let target = root.appendingPathComponent(relativePath).standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard target.path.hasPrefix(rootPrefix) else {
            throw ConfigurationError("Dataset file path '\(relativePath)' escapes destination folder.")
        }
        return target
    }
}

extension StudioSession {
    /// Shares the CLI's private Hub caption write-back (`HubFolderSink` metadata-only commit)
    /// for the currently open training project without starting any upload automatically.
    func writeBackCaptionsToPrivateHub(
        repoID: String,
        revision: String = "main",
        captionColumn: String = "caption",
        message: String = "Add captions (concept-captioner)",
        push: Bool = true
    ) async throws -> JSONObject {
        guard !demoMode else {
            throw StudioError
                .message("The demo has no private Hub dataset. Open your own project to write captions back.")
        }
        guard let project else {
            throw StudioError.message("Open a training project before writing captions back to Hugging Face.")
        }
        try project.job.requireConcepts()
        if push {
            _ = try await huggingFace.accessToken()
        }
        return try await CaptionHubTransfer.writeBackProjectCaptions(
            imagesDirectory: project.imagesDirectory,
            client: hubClient(),
            repo: RepoID(repoID),
            revision: revision,
            captionColumn: captionColumn,
            message: message,
            push: push
        )
    }
}
