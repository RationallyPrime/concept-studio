import Foundation

public extension HubClient {
    /// GET /api/{models|datasets}/{repo}/tree/{revision}?recursive=true, following the Link next cursor.
    /// Directory entries (which a recursive listing may still include) are dropped.
    func listFiles(
        repo: RepoID, revision: String = "main", kind: HubRepositoryKind = .dataset
    ) async throws -> [HubFile] {
        var next: URL? = try url(
            "/api/\(kind.apiPath)/\(HubClient.encodePath(repo.id))/tree/\(HubClient.encodeSegment(revision))",
            query: "recursive=true"
        )
        var files: [HubFile] = []
        while let page = next {
            let response = try await send(request("GET", page, authorized: isOwnHost(page)))
            guard let items = try parseJSON(response.body).arrayValue else {
                throw HubError.malformed("tree listing is not a JSON array")
            }
            for item in items {
                if let file = try HubFile(treeItem: item) {
                    files.append(file)
                }
            }
            next = try HubClient.nextLink(in: response.headers)
        }
        return files
    }

    func revisionSHA(repo: RepoID, revision: String, kind: HubRepositoryKind) async throws -> String {
        let info = try url(
            "/api/\(kind.apiPath)/\(Self.encodePath(repo.id))/revision/\(Self.encodeSegment(revision))"
        )
        let response = try await send(request("GET", info))
        guard let sha = try parseJSON(response.body).field("sha")?.stringValue,
              sha.range(of: #"^(?:[0-9a-f]{40}|[0-9a-f]{64})$"#, options: .regularExpression) != nil else {
            throw HubError.malformed("Hugging Face did not return a commit SHA for this revision.")
        }
        return sha
    }

    private func downloadURL(repo: RepoID, path: String, revision: String, kind: HubRepositoryKind) throws -> URL {
        try url(
            "\(kind.downloadPrefix)/\(Self.encodePath(repo.id))/resolve/\(Self.encodeSegment(revision))/"
                + Self.encodePath(path)
        )
    }

    func download(
        repo: RepoID, path: String, revision: String = "main", kind: HubRepositoryKind = .dataset
    ) async throws -> Data {
        let target = try downloadURL(repo: repo, path: path, revision: revision, kind: kind)
        return try await send(request("GET", target)).body
    }

    func download(
        repo: RepoID, path: String, revision: String, kind: HubRepositoryKind, to destination: URL
    ) async throws {
        guard let downloader = transport as? any HTTPDownloadTransport else {
            throw HubError.transport("This connection does not support file downloads.")
        }
        let target = try downloadURL(repo: repo, path: path, revision: revision, kind: kind)
        let status = try await downloader.download(request("GET", target), to: destination)
        guard status == 200 else { throw HubError.http(status: status, body: "Hugging Face file download failed.") }
    }
}
