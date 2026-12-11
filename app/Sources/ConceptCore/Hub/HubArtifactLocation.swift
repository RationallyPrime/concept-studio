import Foundation

public enum HubRepositoryKind: String, Codable, Sendable {
    case model, dataset

    var apiPath: String {
        self == .model ? "models" : "datasets"
    }

    var downloadPrefix: String {
        self == .model ? "" : "/datasets"
    }
}

public struct HubArtifactLocation: Sendable, Equatable {
    public let repo: RepoID
    public let kind: HubRepositoryKind
    public let revision: String
    public let folder: String
    public let file: String?

    public init(_ input: String) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address: String = if text.contains("://") {
            text
        } else if text.hasPrefix("huggingface.co/") || text.hasPrefix("hf.co/") {
            "https://" + text
        } else {
            "https://huggingface.co/" + text
        }
        guard let url = URLComponents(string: address), url.scheme == "https", url.port == nil,
              url.user == nil, url.password == nil,
              ["huggingface.co", "www.huggingface.co", "hf.co"].contains(url.host?.lowercased() ?? "") else {
            throw HubError.malformed("Paste a Hugging Face repo or file link.")
        }
        var parts = try url.percentEncodedPath.split(separator: "/").map { part in
            guard let decoded = part.removingPercentEncoding, !decoded.isEmpty else {
                throw HubError.malformed("The Hugging Face link has an invalid path.")
            }
            return decoded
        }
        kind = parts.first == "datasets" ? .dataset : .model
        if kind == .dataset { parts.removeFirst() }
        guard parts.count >= 2 else { throw HubError.malformed("Enter a Hugging Face repo as owner/name.") }
        repo = try RepoID(parts[0] + "/" + parts[1])
        guard repo.namespace != nil, !parts[0].contains("/"), !parts[1].contains("/") else {
            throw HubError.malformed("Enter a Hugging Face repo as owner/name.")
        }
        if parts.count == 2 {
            revision = "main"
            folder = ""
            file = nil
            return
        }
        let mode = parts[2]
        guard parts.count >= 4, ["tree", "blob", "resolve"].contains(mode), mode == "tree" || parts.count > 4,
              Self.validPath(parts[3]),
              parts.dropFirst(4).allSatisfy({ Self.validPath($0) && !$0.contains("/") }) else {
            throw HubError.malformed("Use the repo, Files and versions, or individual file link.")
        }
        revision = parts[3]
        let path = parts.dropFirst(4).joined(separator: "/")
        folder = mode == "tree" ? path : parts.dropFirst(4).dropLast().joined(separator: "/")
        file = mode == "tree" ? nil : path
    }

    public static func validPath(_ path: String) -> Bool {
        !path.contains("\\") && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

/// Immutable remote file identity and the SHA-256 of the retrieved bytes.
public struct HubArtifactOrigin: Codable, Equatable, Sendable {
    public let kind: HubRepositoryKind
    public let repo: String
    public let commit: String
    public let path: String
    public let sha256: String

    public init(kind: HubRepositoryKind, repo: String, commit: String, path: String, sha256: String) {
        self.kind = kind
        self.repo = repo
        self.commit = commit
        self.path = path
        self.sha256 = sha256
    }
}
