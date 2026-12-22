// Pinned Hugging Face commit downloads (repo + exact commit SHA -> verified local folder)
// and Git blob / LFS cryptographic digest verification helpers.

import CryptoKit
import Foundation

public extension WorldHubSync {
    /// Downloads every file of an exact pinned commit into an empty or not-yet-existing `destination` folder.
    ///
    /// Every file is verified against the tree's recorded byte size and cryptographic digest
    /// (SHA-256 for LFS files, Git blob SHA-1/SHA-256 for regular files). Any disconnect, HTTP error,
    /// cancellation, or integrity mismatch removes all partial files before rethrowing.
    static func downloadCommit(
        client: HubClient,
        repo: RepoID,
        commit: String,
        kind: HubRepositoryKind = .dataset,
        into destination: URL,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> DownloadedHubCommit {
        guard HubClient.isCommitSHA(commit) else {
            throw HubError.malformed(
                "A pinned download requires a full 40- or 64-character lowercase commit SHA, got '\(commit)'."
            )
        }
        let prepared = try prepareDestination(destination)
        let remoteFiles = try await client.listFiles(repo: repo, revision: commit, kind: kind)
        let sorted = try validateRemoteTree(remoteFiles)

        do {
            try FileManager.default.createDirectory(at: prepared.canonical, withIntermediateDirectories: true)
            for (index, file) in sorted.enumerated() {
                try Task.checkCancellation()
                onProgress(HubProgress(
                    phase: .downloading, path: file.path, completed: index, total: sorted.count, bytes: file.size
                ))
                try await downloadAndVerify(
                    file, client: client, repo: repo, commit: commit, kind: kind, into: prepared.canonical
                )
            }
            return DownloadedHubCommit(
                repo: repo, kind: kind, commit: commit, directory: prepared.canonical, files: sorted
            )
        } catch {
            cleanupDestination(prepared.canonical, createdDirectory: prepared.created)
            throw error
        }
    }

    static func gitBlobSHA1Hex(fileAt url: URL, size: Int) throws -> String {
        try CommitSource.read(url) { handle in
            var hasher = Insecure.SHA1()
            hasher.update(data: Data("blob \(size)\0".utf8))
            var readBytes = 0
            while let chunk = try handle.read(upToCount: CommitSource.hashChunkBytes), !chunk.isEmpty {
                readBytes += chunk.count
                hasher.update(data: chunk)
            }
            guard readBytes == size else {
                throw HubError.transport("file '\(url.path)' changed size while hashing")
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    static func gitBlobSHA256Hex(fileAt url: URL, size: Int) throws -> String {
        try CommitSource.read(url) { handle in
            var hasher = SHA256()
            hasher.update(data: Data("blob \(size)\0".utf8))
            var readBytes = 0
            while let chunk = try handle.read(upToCount: CommitSource.hashChunkBytes), !chunk.isEmpty {
                readBytes += chunk.count
                hasher.update(data: chunk)
            }
            guard readBytes == size else {
                throw HubError.transport("file '\(url.path)' changed size while hashing")
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}

extension WorldHubSync {
    static func confinedTargetURL(relativePath: String, in canonicalRoot: URL) throws -> URL {
        guard HubArtifactLocation.validPath(relativePath) else {
            throw HubError.malformed("Invalid relative path '\(relativePath)'.")
        }
        let manager = FileManager.default
        var current = canonicalRoot
        for segment in relativePath.split(separator: "/") {
            current.appendPathComponent(String(segment))
            if (try? manager.destinationOfSymbolicLink(atPath: current.path)) != nil {
                throw HubError.malformed("Refused symbolic link along '\(relativePath)'.")
            }
        }
        let resolved = current.resolvingSymlinksInPath().standardizedFileURL
        let prefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        guard resolved.path.hasPrefix(prefix) else {
            throw HubError.malformed("Path '\(relativePath)' escapes destination root.")
        }
        return resolved
    }

    static func fileMatchesHubEntry(url: URL, size: Int, entry: HubFile) throws -> Bool {
        guard size == entry.size else { return false }
        let expected = entry.oid.lowercased()
        if entry.isLFS {
            return try CommitSource.sha256Hex(fileAt: url) == expected
        }
        if expected.count == 64 {
            return try gitBlobSHA256Hex(fileAt: url, size: size) == expected
        }
        return try gitBlobSHA1Hex(fileAt: url, size: size) == expected
    }

    private static func prepareDestination(_ destination: URL) throws -> (canonical: URL, created: Bool) {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        let exists = manager.fileExists(atPath: destination.path, isDirectory: &isDirectory)
        if exists {
            guard isDirectory.boolValue else {
                throw HubError.malformed("Destination path is not a directory: '\(destination.path)'.")
            }
            let existing = try manager.contentsOfDirectory(atPath: destination.path)
            guard existing.isEmpty else {
                throw HubError.malformed("Destination directory must be empty before downloading a pinned commit.")
            }
            return (destination.resolvingSymlinksInPath().standardizedFileURL, false)
        }
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return (parent.appendingPathComponent(destination.lastPathComponent, isDirectory: true), true)
    }

    static func validateNoCaseCollisions(paths: [String], context: String) throws {
        var seenFiles: Set<String> = []
        var directorySpellings: [String: String] = [:]
        for path in paths {
            guard seenFiles.insert(path.lowercased()).inserted else {
                throw HubError.malformed("\(context) contains duplicate or case-colliding path '\(path)'.")
            }
            let segments = path.split(separator: "/").map(String.init)
            var prefix = ""
            for segment in segments.dropLast() {
                prefix = prefix.isEmpty ? segment : "\(prefix)/\(segment)"
                let lowerPrefix = prefix.lowercased()
                if let existing = directorySpellings[lowerPrefix], existing != prefix {
                    throw HubError.malformed(
                        "\(context) has case-colliding directories '\(existing)' and '\(prefix)'."
                    )
                }
                directorySpellings[lowerPrefix] = prefix
            }
        }
        for path in paths where directorySpellings[path.lowercased()] != nil {
            throw HubError.malformed("\(context) has a file/directory path collision at '\(path)'.")
        }
    }

    private static func validateRemoteTree(_ files: [HubFile]) throws -> [HubFile] {
        for file in files {
            guard HubArtifactLocation.validPath(file.path) else {
                throw HubError.malformed("Remote commit contains an unsafe file path '\(file.path)'.")
            }
            let segments = file.path.split(separator: "/")
            guard !segments.contains(".git") else {
                throw HubError.malformed("Remote commit contains a reserved '.git' path '\(file.path)'.")
            }
            guard file.size >= 0 else {
                throw HubError.malformed("Remote file '\(file.path)' has a negative size (\(file.size)).")
            }
            let oid = file.oid.lowercased()
            let validOID = file.isLFS ? oid.count == 64 && HubClient.isCommitSHA(oid) : HubClient.isCommitSHA(oid)
            guard validOID else {
                throw HubError.malformed("Remote file '\(file.path)' has an invalid digest '\(file.oid)'.")
            }
        }
        try validateNoCaseCollisions(paths: files.map(\.path), context: "Remote commit")
        return files.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }
    }

    private static func downloadAndVerify(
        _ file: HubFile,
        client: HubClient,
        repo: RepoID,
        commit: String,
        kind: HubRepositoryKind,
        into canonicalRoot: URL
    ) async throws {
        let target = try confinedTargetURL(relativePath: file.path, in: canonicalRoot)
        let parent = target.deletingLastPathComponent()
        let manager = FileManager.default
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let partURL = parent.appendingPathComponent(".\(UUID().uuidString).part")
        defer { try? manager.removeItem(at: partURL) }

        do {
            if client.transport is any HTTPDownloadTransport {
                try await client.download(repo: repo, path: file.path, revision: commit, kind: kind, to: partURL)
            } else {
                let data = try await client.download(repo: repo, path: file.path, revision: commit, kind: kind)
                try data.write(to: partURL, options: .atomic)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HubError {
            throw error
        } catch {
            throw HubError.transport("Failed downloading '\(file.path)': \(HubClient.describe(error))")
        }

        let actualSize = try CommitSource.fileSize(partURL)
        guard actualSize == file.size else {
            throw HubError.malformed(
                "Downloaded '\(file.path)' at commit \(commit) has \(actualSize) bytes, expected \(file.size)."
            )
        }
        guard try fileMatchesHubEntry(url: partURL, size: actualSize, entry: file) else {
            throw HubError.malformed(
                "Integrity check failed for '\(file.path)' at commit \(commit) (expected \(file.oid))."
            )
        }
        try manager.moveItem(at: partURL, to: target)
    }

    private static func cleanupDestination(_ canonical: URL, createdDirectory: Bool) {
        let manager = FileManager.default
        if createdDirectory {
            try? manager.removeItem(at: canonical)
            return
        }
        let items = (try? manager.contentsOfDirectory(at: canonical, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            try? manager.removeItem(at: item)
        }
    }
}
