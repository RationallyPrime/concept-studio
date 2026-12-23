import ConceptCore
import Foundation

/// Where a World lives on Hugging Face, and which commit holds each version this Mac knows.
struct WorldHubLink: Codable, Equatable, Sendable {
    let repo: String
    /// The dataset as this Mac last sent or fetched it. A publish goes through only on top of this.
    var head: String?
    var commits: [String: String] = [:]
    /// The version last sent as a pull request, and where to read it.
    var proposed: [String: URL] = [:]
}

/// One exact commit of a World, so a film moved to another Mac can fetch the version it uses.
struct WorldHubCommit: Codable, Equatable, Sendable {
    let repo: String
    let commit: String
}

extension WorldLibrary.World {
    /// The newest version isn't what the dataset holds, and hasn't been proposed either. Going back to an older
    /// version counts, even one that was published once.
    var isUnsent: Bool {
        guard let latest = versions.last?.id else { return false }
        guard let hub, let head = hub.head else { return true }
        return hub.commits[latest] != head && hub.proposed[latest] == nil
    }

    func commit(for version: String) -> WorldHubCommit? {
        guard let hub, let commit = hub.commits[version] else { return nil }
        return WorldHubCommit(repo: hub.repo, commit: commit)
    }
}

extension WorldLibrary {
    enum Sending: Sendable { case commit, pullRequest }

    /// Sends the newest version to its private dataset. A commit goes through only if nobody else has changed the
    /// dataset since the version this Mac last had. A pull request leaves the merging to whoever reads it.
    @discardableResult
    func publish(
        _ id: UUID, to repository: String, as sending: Sending, client: HubClient,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> URL? {
        guard let world = world(id), let latest = world.versions.last else {
            throw StudioError.message("This World isn’t on this Mac.")
        }
        let repo = try Self.repo(repository)
        var link = world.hub ?? WorldHubLink(repo: repo.id)
        guard link.repo == repo.id else { throw StudioError.message("“\(world.name)” is published at \(link.repo).") }
        guard sending == .commit || link.head != nil else {
            throw StudioError.message("Publish “\(world.name)” before proposing a change to it.")
        }
        let folder = try open(latest.id, of: id).folder
        let parent = if let head = link.head { head } else { try await makeRoom(in: repo, client: client) }
        let result: WorldHubUploadResult
        do {
            result = try await WorldHubSync.uploadFolder(
                folder, to: repo, client: client,
                options: WorldHubUploadOptions(
                    expectedParentCommit: parent, createPR: sending == .pullRequest, createRepositoryIfMissing: false,
                    message: latest.note.isEmpty ? "Update \(world.name)" : latest.note
                ),
                onProgress: onProgress
            )
        } catch HubError.conflict where link.head == nil {
            throw StudioError.message("Someone else just changed \(repo.id). Nothing was uploaded. Publish again.")
        }
        if sending == .commit {
            link.head = result.commitOID
            try save(link, for: id)
        }
        // Training pictures behind a RefPack stay here on purpose. Anything else left out makes the version incomplete.
        let missing = result.skippedExcludedFiles.filter { !$0.hasPrefix(".conceptstudio/reference-assets/sources/") }
        guard missing.isEmpty else {
            throw StudioError.message(
                "\(repo.id) is set up to ignore \(missing[0]), so this version isn’t complete there. Remove that rule "
                    + "from its .gitignore, then publish again."
            )
        }
        let address = result.pullRequestURL.flatMap(URL.init(string:))
        if sending == .pullRequest, result.changed {
            guard let address else {
                throw StudioError.message("Hugging Face didn’t say where the pull request is. Look in \(repo.id).")
            }
            link.proposed = [latest.id: address]
        } else {
            link.commits[latest.id] = result.commitOID
            link.proposed = [:]
        }
        try save(link, for: id)
        return address
    }

    /// Fetches the newest version of a World, or one exact commit, and files it. An exact commit joins the versions
    /// already here without becoming the newest. It returns the World it belongs to.
    func download(
        from repository: String, commit: String? = nil, client: HubClient,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> UUID {
        let repo = try Self.repo(repository)
        let exact = if let commit { commit } else {
            try await client.revisionSHA(repo: repo, revision: "main", kind: .dataset)
        }
        let known = worlds().first { world in
            guard let hub = world.hub, hub.repo == repo.id else { return false }
            return world.versions.contains { hub.commits[$0.id] == exact }
        }
        if let known {
            if commit == nil { try catchUp(known, to: exact) }
            return known.id
        }
        let staged = try staging()
        defer { try? FileManager.default.removeItem(at: staged) }
        _ = try await WorldHubSync.downloadCommit(
            client: client, repo: repo, commit: exact, into: staged, onProgress: onProgress
        )
        let opened = try WorldVersion.load(from: staged)
        try opened.requireMedia()
        let id = opened.manifest.worldID, here = world(id)
        if let here, here.hub?.repo != repo.id {
            throw StudioError.message("“\(here.name)” on this Mac came from somewhere else than \(repo.id).")
        }
        let version = try opened.contentID()
        if let here, commit != nil {
            try add(staged, as: version, note: "Downloaded from \(repo.id)", asOldest: true)
            var link = here.hub ?? WorldHubLink(repo: repo.id)
            // The same content can be in several commits. The one the dataset holds now matters most.
            link.commits[version] = link.commits[version] ?? exact
            try save(link, for: id)
            return id
        }
        // A newer version from someone else must not bury one that only this Mac has.
        if let here { try requireSent(here) }
        try add(staged, as: version, note: "Downloaded from \(repo.id)")
        var link = here?.hub ?? WorldHubLink(repo: repo.id)
        link.commits[version] = exact
        link.head = exact
        link.proposed = [:]
        try save(link, for: id)
        return id
    }

    /// The dataset's newest commit is a version already here, perhaps fetched for one film. It becomes the newest here.
    private func catchUp(_ world: World, to commit: String) throws {
        guard var link = world.hub, link.head != commit,
              let version = link.commits.first(where: { $0.value == commit })?.key else { return }
        try requireSent(world)
        try promote(version, of: world.id)
        link.head = commit
        link.proposed = [:]
        try save(link, for: world.id)
    }

    private func requireSent(_ world: World) throws {
        guard world.isUnsent else { return }
        throw StudioError.message("Publish “\(world.name)” or propose it as a pull request before downloading.")
    }

    /// The commit to publish a World on for the first time. A dataset that already holds a World is never overwritten
    /// by another one.
    private func makeRoom(in repo: RepoID, client: HubClient) async throws -> String {
        try await client.createRepo(repo, private: true)
        let head = try await client.revisionSHA(repo: repo, revision: "main", kind: .dataset)
        let files = try await client.listFiles(repo: repo, revision: head, kind: .dataset)
        guard !files.contains(where: { $0.path == "world.json" || $0.path.hasPrefix("entries/") }) else {
            throw StudioError.message("\(repo.id) already holds a World. Download it, or choose another name.")
        }
        return head
    }

    private static func repo(_ text: String) throws -> RepoID {
        do {
            return try RepoID(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch { throw StudioError.message("Write the dataset as account/name.") }
    }
}

extension ProductionProject {
    /// Remembers where the exact version this film uses can be fetched again.
    mutating func rememberWorldCommit(in library: WorldLibrary) throws {
        guard isWritable, let commit = library.world(world.worldID)?.commit(for: world.version),
              commit != world.hub else { return }
        var updated = world
        updated.hub = commit
        try saveWorld(entries: entries, materials: materials, pin: updated)
    }
}
