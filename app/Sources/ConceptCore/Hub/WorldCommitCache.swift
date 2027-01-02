// Offline cache for exact pinned Hugging Face commits (repo + commit SHA).
// Downloads into a staging directory, verifies every file's size and cryptographic digest,
// promotes atomically into the immutable cache slot, and opens offline with zero network calls.

import CryptoKit
import Foundation

/// Local offline cache failures distinct from Hugging Face network errors.
public enum WorldCacheError: Error, Equatable, LocalizedError, Sendable {
    case notCached(repo: String, commit: String)
    case corrupted(repo: String, commit: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .notCached(repo, commit):
            "Pinned version \(commit) of \(repo) is not in the local cache."
        case let .corrupted(repo, commit, reason):
            "Cached version \(commit) of \(repo) is damaged: \(reason)"
        }
    }
}

/// An offline-readable pinned Hugging Face commit stored inside `WorldCommitCache`.
public struct CachedHubCommit: Sendable, Equatable {
    public let repo: RepoID
    public let kind: HubRepositoryKind
    public let commit: String
    /// Pure repo-root folder containing the verified commit files (no cache metadata inside).
    public let filesDirectory: URL
    public let files: [HubFile]
    public let downloadedAt: Date

    public init(
        repo: RepoID,
        kind: HubRepositoryKind,
        commit: String,
        filesDirectory: URL,
        files: [HubFile],
        downloadedAt: Date
    ) {
        self.repo = repo
        self.kind = kind
        self.commit = commit
        self.filesDirectory = filesDirectory
        self.files = files
        self.downloadedAt = downloadedAt
    }
}

/// Manages immutable pinned `(repo, commit)` snapshots on disk for offline World opening.
///
/// Cache layout under `rootDirectory`:
/// - `staging/<UUID>/` — transient download staging, always removed on error or promoted on success.
/// - `commits/<repo-key>/<commit>/files/` — exact repo-root files of the verified commit.
/// - `commits/<repo-key>/<commit>/receipt.json` — recorded manifest used for offline verification.
public struct WorldCommitCache: Sendable {
    public let rootDirectory: URL

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    /// Ensures `(repo, commit)` is cached locally and verified, downloading only when missing or damaged.
    ///
    /// An intact cached entry returns immediately with zero network calls. Any disconnect, HTTP error,
    /// cancellation, or digest mismatch cleans up staging so partial versions never enter the cache.
    public func fetch(
        repo: RepoID,
        commit: String,
        kind: HubRepositoryKind = .dataset,
        client: HubClient,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> CachedHubCommit {
        guard HubClient.isCommitSHA(commit) else {
            throw HubError.malformed(
                "A pinned cache fetch requires a full 40- or 64-character lowercase commit SHA, got '\(commit)'."
            )
        }
        var replaceCorrupted = false
        do {
            return try openOffline(repo: repo, commit: commit, kind: kind, verifyDigests: true)
        } catch WorldCacheError.notCached {
            replaceCorrupted = false
        } catch WorldCacheError.corrupted {
            replaceCorrupted = true
        }

        let manager = FileManager.default
        let stagingParent = rootDirectory.appendingPathComponent("staging", isDirectory: true)
        try manager.createDirectory(at: stagingParent, withIntermediateDirectories: true)
        let stagingEntry = stagingParent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: stagingEntry) }

        let stagingFiles = stagingEntry.appendingPathComponent("files", isDirectory: true)
        let downloaded = try await WorldHubSync.downloadCommit(
            client: client, repo: repo, commit: commit, kind: kind, into: stagingFiles, onProgress: onProgress
        )
        let now = Date()
        let receipt = WorldCacheReceipt(
            format: 1,
            repo: repo.id,
            kind: kind,
            commit: commit,
            downloadedAt: now,
            files: downloaded.files.map(WorldCacheReceiptFile.init)
        )
        try writeReceipt(receipt, to: stagingEntry.appendingPathComponent("receipt.json"))

        let target = entryDirectory(repo: repo, commit: commit, kind: kind)
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try promote(stagingEntry: stagingEntry, to: target, replaceExisting: replaceCorrupted)
        return try openOffline(repo: repo, commit: commit, kind: kind, verifyDigests: false)
    }

    /// Opens an already-cached pinned commit offline with zero network calls.
    ///
    /// Refuses missing, incomplete, symlink-escaping, extra-file, or hash-mismatched cache entries.
    public func openOffline(
        repo: RepoID,
        commit: String,
        kind: HubRepositoryKind = .dataset,
        verifyDigests: Bool = true
    ) throws -> CachedHubCommit {
        guard HubClient.isCommitSHA(commit) else {
            throw HubError.malformed(
                "Opening a cached version requires a full 40- or 64-character lowercase commit SHA, got '\(commit)'."
            )
        }
        let target = entryDirectory(repo: repo, commit: commit, kind: kind)
        let manager = FileManager.default
        guard manager.fileExists(atPath: target.path) else {
            throw WorldCacheError.notCached(repo: repo.id, commit: commit)
        }
        let receiptURL = target.appendingPathComponent("receipt.json")
        let filesURL = target.appendingPathComponent("files", isDirectory: true)
        guard manager.fileExists(atPath: receiptURL.path), manager.fileExists(atPath: filesURL.path),
              (try? manager.destinationOfSymbolicLink(atPath: receiptURL.path)) == nil,
              (try? manager.destinationOfSymbolicLink(atPath: filesURL.path)) == nil
        else {
            throw WorldCacheError.corrupted(repo: repo.id, commit: commit, reason: "Missing receipt or files folder.")
        }
        let receipt = try readReceipt(at: receiptURL, repo: repo, commit: commit, kind: kind)
        let canonicalFiles = filesURL.resolvingSymlinksInPath().standardizedFileURL
        let hubFiles = receipt.files.map(\.hubFile)
        try verifyCachedFiles(
            hubFiles, in: canonicalFiles, repo: repo, commit: commit, verifyDigests: verifyDigests
        )
        return CachedHubCommit(
            repo: repo, kind: kind, commit: commit,
            filesDirectory: canonicalFiles, files: hubFiles, downloadedAt: receipt.downloadedAt
        )
    }

    public func contains(repo: RepoID, commit: String, kind: HubRepositoryKind = .dataset) -> Bool {
        (try? openOffline(repo: repo, commit: commit, kind: kind, verifyDigests: false)) != nil
    }

    public func remove(repo: RepoID, commit: String, kind: HubRepositoryKind = .dataset) throws {
        guard HubClient.isCommitSHA(commit) else {
            throw HubError.malformed("commit must be a 40- or 64-character lowercase SHA, got '\(commit)'")
        }
        let target = entryDirectory(repo: repo, commit: commit, kind: kind)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }

    // MARK: - Internals

    private func entryDirectory(repo: RepoID, commit: String, kind: HubRepositoryKind) -> URL {
        rootDirectory
            .appendingPathComponent("commits", isDirectory: true)
            .appendingPathComponent(Self.repoKey(repo: repo, kind: kind), isDirectory: true)
            .appendingPathComponent(commit, isDirectory: true)
    }

    static func repoKey(repo: RepoID, kind: HubRepositoryKind) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
        let rawSlug = repo.id.lowercased().replacingOccurrences(of: "/", with: "_")
        let cleaned = String(String.UnicodeScalarView(rawSlug.unicodeScalars.filter { allowed.contains($0) }))
        let slug = cleaned.isEmpty ? "repo" : String(cleaned.prefix(48))
        let hash = SHA256.hash(data: Data("\(kind.rawValue):\(repo.id)".utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(slug)-\(hash)"
    }

    private func writeReceipt(_ receipt: WorldCacheReceipt, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(receipt)
        try data.write(to: url, options: .atomic)
    }

    private func readReceipt(
        at url: URL, repo: RepoID, commit: String, kind: HubRepositoryKind
    ) throws -> WorldCacheReceipt {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let receipt: WorldCacheReceipt
        do {
            receipt = try decoder.decode(WorldCacheReceipt.self, from: Data(contentsOf: url))
        } catch {
            throw WorldCacheError.corrupted(
                repo: repo.id, commit: commit, reason: "Unreadable receipt: \(ProviderHTTP.describe(error))"
            )
        }
        guard receipt.format == 1, receipt.repo == repo.id, receipt.kind == kind, receipt.commit == commit else {
            throw WorldCacheError.corrupted(
                repo: repo.id, commit: commit, reason: "Receipt does not match requested repository or commit."
            )
        }
        return receipt
    }

    private func promote(stagingEntry: URL, to target: URL, replaceExisting: Bool) throws {
        let manager = FileManager.default
        if replaceExisting, manager.fileExists(atPath: target.path) {
            _ = try manager.replaceItemAt(target, withItemAt: stagingEntry)
            return
        }
        do {
            try manager.moveItem(at: stagingEntry, to: target)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileWriteFileExistsError {
            // Another task concurrently promoted the exact same immutable (repo, commit) snapshot.
        }
    }

    private func verifyCachedFiles(
        _ expected: [HubFile],
        in canonicalFiles: URL,
        repo: RepoID,
        commit: String,
        verifyDigests: Bool
    ) throws {
        var expectedPaths: Set<String> = []
        for file in expected {
            expectedPaths.insert(file.path)
            let url: URL
            do {
                url = try WorldHubSync.confinedTargetURL(relativePath: file.path, in: canonicalFiles)
            } catch {
                throw WorldCacheError.corrupted(
                    repo: repo.id, commit: commit, reason: "Unsafe path '\(file.path)'."
                )
            }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else {
                throw WorldCacheError.corrupted(
                    repo: repo.id, commit: commit, reason: "Missing cached file '\(file.path)'."
                )
            }
            let actualSize = values?.fileSize ?? -1
            guard actualSize == file.size else {
                throw WorldCacheError.corrupted(
                    repo: repo.id, commit: commit,
                    reason: "Cached file '\(file.path)' has \(actualSize) bytes, expected \(file.size)."
                )
            }
            if verifyDigests {
                let matched = (try? WorldHubSync.fileMatchesHubEntry(url: url, size: actualSize, entry: file)) ?? false
                guard matched else {
                    throw WorldCacheError.corrupted(
                        repo: repo.id, commit: commit, reason: "Digest mismatch for '\(file.path)'."
                    )
                }
            }
        }
        let actualPaths = try collectRelativeFiles(
            in: canonicalFiles, prefix: "", expectedPaths: expectedPaths, repo: repo, commit: commit
        )
        if actualPaths != expectedPaths {
            throw WorldCacheError.corrupted(
                repo: repo.id, commit: commit, reason: "Cached folder contents do not match the commit receipt."
            )
        }
    }

    private func collectRelativeFiles(
        in directory: URL,
        prefix: String,
        expectedPaths: Set<String>,
        repo: RepoID,
        commit: String
    ) throws -> Set<String> {
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: []
        )
        var found: Set<String> = []
        for child in children {
            let relative = prefix.isEmpty ? child.lastPathComponent : "\(prefix)/\(child.lastPathComponent)"
            if child.lastPathComponent == ".DS_Store", !expectedPaths.contains(relative) {
                continue
            }
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw WorldCacheError.corrupted(
                    repo: repo.id, commit: commit, reason: "Unexpected symbolic link at '\(relative)'."
                )
            }
            if values.isDirectory == true {
                try found.formUnion(collectRelativeFiles(
                    in: child, prefix: relative, expectedPaths: expectedPaths, repo: repo, commit: commit
                ))
            } else if values.isRegularFile == true {
                found.insert(relative)
            }
        }
        return found
    }
}

private struct WorldCacheReceiptFile: Codable, Sendable {
    let path: String
    let size: Int
    let oid: String
    let isLFS: Bool

    init(_ file: HubFile) {
        path = file.path
        size = file.size
        oid = file.oid
        isLFS = file.isLFS
    }

    var hubFile: HubFile {
        HubFile(path: path, size: size, oid: oid, isLFS: isLFS)
    }
}

private struct WorldCacheReceipt: Codable, Sendable {
    let format: Int
    let repo: String
    let kind: HubRepositoryKind
    let commit: String
    let downloadedAt: Date
    let files: [WorldCacheReceiptFile]
}
