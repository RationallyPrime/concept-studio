// World folder <-> Hugging Face Hub sync and pinned commit downloads.
// Decoupled from WorldLibrary / Production models: repo + commit -> folder,
// and folder + expected parent commit -> commit or pull request.

import Foundation

/// Controls which remote files absent from the local folder may be deleted during upload.
public enum WorldHubDeletionScope: Sendable, Equatable {
    /// Never auto-delete remote files absent locally (use `explicitDeletes` for targeted removals).
    case none
    /// Auto-delete missing files only under ConceptStudio's managed World directories
    /// (`entries/`, `Cast & World/`, `.conceptstudio/reference-assets/`), preserving author-written
    /// files such as `Lore/Lanternfall.md` unless explicitly listed in `explicitDeletes`.
    case managedWorldPathsOnly
}

/// Options for pushing a local World folder to a Hugging Face dataset repository.
public struct WorldHubUploadOptions: Sendable, Equatable {
    public var revision: String
    public var expectedParentCommit: String?
    public var createPR: Bool
    /// Uploads default to private repositories and verify privacy before sending bytes.
    public var isPrivate: Bool
    /// Ignored when `createPR == true` (pull requests always target an existing repository).
    public var createRepositoryIfMissing: Bool
    /// Training / build source pictures stored beside a RefPack stay local unless opted in.
    public var includeRefPackSources: Bool
    /// Which missing remote files may be removed automatically. Defaults to managed World paths only,
    /// preserving unrelated author-written files (such as `Lore/Lanternfall.md`).
    public var deletionScope: WorldHubDeletionScope
    /// Repo-relative paths the user explicitly chose to delete even outside managed World directories.
    public var explicitDeletes: [String]
    public var message: String
    public var description: String

    public init(
        revision: String = "main",
        expectedParentCommit: String? = nil,
        createPR: Bool = false,
        isPrivate: Bool = true,
        createRepositoryIfMissing: Bool = true,
        includeRefPackSources: Bool = false,
        deletionScope: WorldHubDeletionScope = .managedWorldPathsOnly,
        explicitDeletes: [String] = [],
        message: String = "Update World",
        description: String = ""
    ) {
        self.revision = revision
        self.expectedParentCommit = expectedParentCommit
        self.createPR = createPR
        self.isPrivate = isPrivate
        self.createRepositoryIfMissing = createRepositoryIfMissing
        self.includeRefPackSources = includeRefPackSources
        self.deletionScope = deletionScope
        self.explicitDeletes = explicitDeletes
        self.message = message
        self.description = description
    }
}

/// Summary of uploading a local World folder to Hugging Face.
public struct WorldHubUploadResult: Sendable, Equatable {
    public let commitOID: String
    public let commitURL: String?
    public let pullRequestURL: String?
    public let uploadedFiles: [String]
    public let deletedFiles: [String]
    public let skippedUnchangedFiles: [String]
    public let skippedExcludedFiles: [String]
    public let changed: Bool

    public init(
        commitOID: String,
        commitURL: String?,
        pullRequestURL: String?,
        uploadedFiles: [String],
        deletedFiles: [String],
        skippedUnchangedFiles: [String],
        skippedExcludedFiles: [String],
        changed: Bool
    ) {
        self.commitOID = commitOID
        self.commitURL = commitURL
        self.pullRequestURL = pullRequestURL
        self.uploadedFiles = uploadedFiles
        self.deletedFiles = deletedFiles
        self.skippedUnchangedFiles = skippedUnchangedFiles
        self.skippedExcludedFiles = skippedExcludedFiles
        self.changed = changed
    }
}

/// A verified, pinned Hugging Face commit downloaded into a local folder.
public struct DownloadedHubCommit: Sendable, Equatable {
    public let repo: RepoID
    public let kind: HubRepositoryKind
    public let commit: String
    public let directory: URL
    public let files: [HubFile]

    public init(
        repo: RepoID,
        kind: HubRepositoryKind,
        commit: String,
        directory: URL,
        files: [HubFile]
    ) {
        self.repo = repo
        self.kind = kind
        self.commit = commit
        self.directory = directory
        self.files = files
    }
}

/// Pure folder-level Hugging Face World transfer operations:
/// - `uploadFolder`: folder + expected parent commit -> commit or pull request.
/// - `downloadCommit`: repo + exact commit SHA -> verified local folder.
public enum WorldHubSync {
    private static let protectedRepoFiles: Set<String> = [
        ".gitattributes",
        ".gitignore",
        "README.md",
        "LICENSE",
        "LICENSE.md",
    ]

    /// Uploads a local World folder to a dataset repository as a direct commit or pull request.
    ///
    /// - Enforces repository privacy before reading or uploading any files when `options.isPrivate` is true.
    /// - Prevents lost updates by checking `expectedParentCommit` before listing/uploading on direct commits
    ///   and sending `parentCommit` atomically on commit (rejecting concurrent pushes with `HubError.conflict`).
    /// - Excludes RefPack build source pictures (`.conceptstudio/reference-assets/sources/...`) unless
    ///   `options.includeRefPackSources` is true, and never auto-deletes excluded or repo housekeeping files.
    public static func uploadFolder(
        _ folder: URL,
        to repo: RepoID,
        client: HubClient,
        options: WorldHubUploadOptions = WorldHubUploadOptions(),
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> WorldHubUploadResult {
        if options.createPR, options.revision.hasPrefix("refs/pr/") {
            throw HubError.malformed("cannot open a new pull request from pull request ref '\(options.revision)'")
        }
        if let expected = options.expectedParentCommit, !HubClient.isCommitSHA(expected) {
            throw HubError.malformed(
                "expectedParentCommit must be a 40- or 64-character lowercase commit SHA, got '\(expected)'"
            )
        }
        let scan = try scanLocalFolder(folder, includeRefPackSources: options.includeRefPackSources)
        let explicitDeletes = try validateExplicitDeletes(options.explicitDeletes, local: scan.included)
        guard !scan.included.isEmpty || !explicitDeletes.isEmpty else {
            throw HubError.malformed("World folder contains no uploadable files.")
        }

        try await ensureRepositoryAccess(repo: repo, client: client, options: options)
        let baseCommit = try await resolveBaseCommit(repo: repo, client: client, options: options)
        let remoteFiles = try await client.listFiles(repo: repo, revision: baseCommit, kind: .dataset)

        let diff = try computeDiff(
            local: scan.included,
            remote: remoteFiles,
            includeRefPackSources: options.includeRefPackSources,
            deletionScope: options.deletionScope,
            explicitDeletes: explicitDeletes
        )
        guard !diff.operations.isEmpty else {
            return WorldHubUploadResult(
                commitOID: baseCommit,
                commitURL: nil,
                pullRequestURL: nil,
                uploadedFiles: [],
                deletedFiles: [],
                skippedUnchangedFiles: diff.unchanged,
                skippedExcludedFiles: scan.excluded,
                changed: false
            )
        }

        let execution = try await client.executeCommitDetailed(
            HubClient.CommitParameters(
                repo: repo,
                operations: diff.operations,
                message: options.message,
                description: options.description,
                revision: options.revision,
                expectedParentCommit: baseCommit,
                createPR: options.createPR,
                skipPreflight: true
            ),
            skipIfEmptyAfterIgnore: true,
            onProgress: onProgress
        )
        let excluded = Array(Set(scan.excluded + execution.ignoredPaths))
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        guard let result = execution.result else {
            return WorldHubUploadResult(
                commitOID: baseCommit,
                commitURL: nil,
                pullRequestURL: nil,
                uploadedFiles: [],
                deletedFiles: [],
                skippedUnchangedFiles: diff.unchanged,
                skippedExcludedFiles: excluded,
                changed: false
            )
        }
        return WorldHubUploadResult(
            commitOID: result.commitOID,
            commitURL: result.commitURL,
            pullRequestURL: result.pullRequestURL,
            uploadedFiles: execution.uploadedPaths,
            deletedFiles: diff.deleted,
            skippedUnchangedFiles: diff.unchanged,
            skippedExcludedFiles: excluded,
            changed: true
        )
    }

    // MARK: - Upload helpers

    private struct LocalFile {
        let relativePath: String
        let url: URL
        let size: Int
    }

    private struct FolderScan {
        var included: [LocalFile] = []
        var excluded: [String] = []
        var lowercasedPaths: Set<String> = []
    }

    private struct UploadDiff {
        let operations: [CommitOperation]
        let added: [String]
        let deleted: [String]
        let unchanged: [String]
    }

    private static func ensureRepositoryAccess(
        repo: RepoID,
        client: HubClient,
        options: WorldHubUploadOptions
    ) async throws {
        if options.createPR {
            if options.isPrivate {
                try await client.requirePrivateDataset(repo)
            }
            return
        }
        if options.createRepositoryIfMissing {
            try await client.createRepo(repo, private: options.isPrivate, existOK: true)
        } else if options.isPrivate {
            try await client.requirePrivateDataset(repo)
        }
    }

    private static func resolveBaseCommit(
        repo: RepoID,
        client: HubClient,
        options: WorldHubUploadOptions
    ) async throws -> String {
        guard let expected = options.expectedParentCommit else {
            return try await client.revisionSHA(repo: repo, revision: options.revision, kind: .dataset)
        }
        guard !options.createPR else { return expected }
        let remoteHead = try await client.revisionSHA(repo: repo, revision: options.revision, kind: .dataset)
        guard remoteHead == expected else {
            throw HubError.conflict(
                expected: expected,
                actual: remoteHead,
                message: "The remote repository changed on Hugging Face before upload "
                    + "(expected commit \(expected), found \(remoteHead)). "
                    + "Refresh before committing so nothing is overwritten."
            )
        }
        return expected
    }

    private static func scanLocalFolder(_ folder: URL, includeRefPackSources: Bool) throws -> FolderScan {
        let manager = FileManager.default
        let canonical = folder.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: canonical.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw HubError.malformed("World folder does not exist or is not a directory: '\(folder.path)'.")
        }
        var scan = FolderScan()
        try walkLocalDirectory(
            canonical, relativePrefix: "", canonicalRoot: canonical,
            includeRefPackSources: includeRefPackSources, scan: &scan
        )
        scan.included.sort { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        scan.excluded.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        try validateNoCaseCollisions(paths: scan.included.map(\.relativePath), context: "World folder")
        return scan
    }

    private static func walkLocalDirectory(
        _ directory: URL,
        relativePrefix: String,
        canonicalRoot: URL,
        includeRefPackSources: Bool,
        scan: inout FolderScan
    ) throws {
        let manager = FileManager.default
        let children: [URL]
        do {
            children = try manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: []
            )
        } catch {
            throw HubError.transport("could not read '\(directory.path)': \(ProviderHTTP.describe(error))")
        }
        for child in children {
            let name = child.lastPathComponent
            let relative = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            if shouldIgnoreLocalNoise(name: name, relativePath: relative) {
                continue
            }
            let values = try child.resourceValues(
                forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            )
            if values.isSymbolicLink == true {
                throw HubError.malformed(
                    "World folder contains a symbolic link at '\(relative)', which cannot be uploaded."
                )
            }
            if isExcludedByPolicy(relativePath: relative, includeRefPackSources: includeRefPackSources) {
                if values.isDirectory == true {
                    try collectExcludedFiles(under: child, relativePrefix: relative, into: &scan.excluded)
                } else {
                    scan.excluded.append(relative)
                }
                continue
            }
            if values.isDirectory == true {
                try walkLocalDirectory(
                    child, relativePrefix: relative, canonicalRoot: canonicalRoot,
                    includeRefPackSources: includeRefPackSources, scan: &scan
                )
            } else if values.isRegularFile == true {
                _ = try confinedTargetURL(relativePath: relative, in: canonicalRoot)
                guard scan.lowercasedPaths.insert(relative.lowercased()).inserted else {
                    throw HubError.malformed("World folder has case-colliding paths at '\(relative)'.")
                }
                let size = values.fileSize ?? 0
                scan.included.append(LocalFile(relativePath: relative, url: child, size: size))
            }
        }
    }

    private static func collectExcludedFiles(
        under directory: URL,
        relativePrefix: String,
        into excluded: inout [String]
    ) throws {
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: []
        )
        for child in children {
            let name = child.lastPathComponent
            let relative = "\(relativePrefix)/\(name)"
            if shouldIgnoreLocalNoise(name: name, relativePath: relative) { continue }
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { continue }
            if values.isDirectory == true {
                try collectExcludedFiles(under: child, relativePrefix: relative, into: &excluded)
            } else if values.isRegularFile == true {
                excluded.append(relative)
            }
        }
    }

    static func shouldIgnoreLocalNoise(name: String, relativePath: String) -> Bool {
        if relativePath == ".conceptstudio" {
            return false
        }
        return name.hasPrefix(".") || name.hasSuffix(".partial")
    }

    static func isExcludedByPolicy(relativePath: String, includeRefPackSources: Bool) -> Bool {
        guard !includeRefPackSources else { return false }
        return relativePath == ".conceptstudio/reference-assets/sources"
            || relativePath.hasPrefix(".conceptstudio/reference-assets/sources/")
    }

    private static func isProtectedRemotePath(_ path: String) -> Bool {
        protectedRepoFiles.contains(path) || path.hasPrefix(".huggingface/")
            || path.split(separator: "/").enumerated().contains { index, segment in
                !(index == 0 && segment == ".conceptstudio")
                    && (segment.hasPrefix(".") || segment.hasSuffix(".partial"))
            }
    }

    private static func isManagedWorldPath(_ path: String) -> Bool {
        path.hasPrefix("entries/")
            || path.hasPrefix("Cast & World/")
            || path.hasPrefix(".conceptstudio/reference-assets/")
    }

    private static func validateExplicitDeletes(
        _ paths: [String],
        local: [LocalFile]
    ) throws -> Set<String> {
        let localPaths = Set(local.map(\.relativePath))
        var validated: Set<String> = []
        for path in paths {
            guard HubArtifactLocation.validPath(path), !isProtectedRemotePath(path) else {
                throw HubError.malformed("Cannot explicitly delete protected or invalid path '\(path)'.")
            }
            guard !localPaths.contains(path) else {
                throw HubError.malformed(
                    "Path '\(path)' is present in the local folder and cannot also be explicitly deleted."
                )
            }
            validated.insert(path)
        }
        return validated
    }

    private static func computeDiff(
        local: [LocalFile],
        remote: [HubFile],
        includeRefPackSources: Bool,
        deletionScope: WorldHubDeletionScope,
        explicitDeletes: Set<String>
    ) throws -> UploadDiff {
        let remoteByPath = Dictionary(remote.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let localPaths = Set(local.map(\.relativePath))
        var operations: [CommitOperation] = []
        var added: [String] = []
        var unchanged: [String] = []

        for file in local {
            if let existing = remoteByPath[file.relativePath],
               try fileMatchesHubEntry(url: file.url, size: file.size, entry: existing) {
                unchanged.append(file.relativePath)
                continue
            }
            operations.append(.addFile(path: file.relativePath, url: file.url))
            added.append(file.relativePath)
        }

        var deleted: [String] = []
        let sortedRemote = remote.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
        for entry in sortedRemote where !localPaths.contains(entry.path) {
            if isProtectedRemotePath(entry.path) {
                continue
            }
            let explicit = explicitDeletes.contains(entry.path)
            let excluded = isExcludedByPolicy(
                relativePath: entry.path, includeRefPackSources: includeRefPackSources
            )
            let allowedByScope = deletionScope == .managedWorldPathsOnly && !excluded && isManagedWorldPath(entry.path)
            if allowedByScope || explicit {
                operations.append(.delete(path: entry.path))
                deleted.append(entry.path)
            }
        }
        let deletedSet = Set(deleted)
        let resultingPaths = Set(remote.map(\.path))
            .subtracting(deletedSet)
            .union(localPaths)
            .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        try validateNoCaseCollisions(paths: resultingPaths, context: "Resulting World commit")
        return UploadDiff(operations: operations, added: added, deleted: deleted, unchanged: unchanged)
    }
}
