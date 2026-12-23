// Hugging Face Hub HTTP API with an injected token: list, download, create, commit (with LFS).
// Python counterpart: huggingface_hub as used by sources/hf.py. Dataset commits and read-only model files.

import CryptoKit
import Foundation

public struct RepoID: Sendable, Equatable, Hashable, CustomStringConvertible {
    public let namespace: String?
    public let name: String

    /// "ns/name" or "name"; HubError.malformed otherwise. Each component uses the characters the
    /// Hub allows in repo names (ASCII letters, digits, `-`, `_`, `.`) and never contains `..`.
    public init(_ id: String) throws {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(parts.count), parts.allSatisfy(RepoID.isComponent) else {
            throw HubError.malformed("repo id must look like 'namespace/name' or 'name', got '\(id)'")
        }
        namespace = parts.count == 2 ? String(parts[0]) : nil
        name = String(parts[parts.count - 1])
    }

    public var id: String {
        if let namespace { return "\(namespace)/\(name)" }
        return name
    }

    public var description: String {
        id
    }

    private static let componentScalars = CharacterSet(charactersIn: "a" ... "z")
        .union(CharacterSet(charactersIn: "A" ... "Z"))
        .union(CharacterSet(charactersIn: "0" ... "9"))
        .union(CharacterSet(charactersIn: "-_."))

    private static func isComponent(_ component: Substring) -> Bool {
        !component.isEmpty && !component.contains("..")
            && component.unicodeScalars.allSatisfy { componentScalars.contains($0) }
    }
}

public struct HubFile: Sendable, Equatable {
    public let path: String
    public let size: Int
    /// Git blob sha, or the LFS sha256 for LFS files.
    public let oid: String
    public let isLFS: Bool

    public init(path: String, size: Int, oid: String, isLFS: Bool) {
        self.path = path
        self.size = size
        self.oid = oid
        self.isLFS = isLFS
    }

    /// A tree item `{type, path, size, oid, lfs?: {oid, size}}`; nil for a directory entry.
    /// For an LFS file `oid` and `size` describe the object, not the pointer.
    init?(treeItem: JSONValue) throws {
        guard let object = treeItem.objectValue, let type = object["type"]?.stringValue else {
            throw HubError.malformed("tree entry is not an object with a type: \(treeItem.pythonDumps())")
        }
        guard type == "file" else { return nil }
        guard let path = object["path"]?.stringValue, let oid = object["oid"]?.stringValue else {
            throw HubError.malformed("tree file entry needs path and oid: \(treeItem.pythonDumps())")
        }
        let lfs = object["lfs"]?.objectValue
        self.path = path
        isLFS = lfs != nil
        self.oid = lfs?["oid"]?.stringValue ?? oid
        size = HubClient.integer(lfs?["size"]) ?? HubClient.integer(object["size"]) ?? 0
    }
}

public enum CommitOperation: Sendable {
    /// Bytes already in memory (metadata.jsonl, a job file). The client decides regular vs LFS via preupload.
    case add(path: String, data: Data)
    /// A file on disk. It is sampled, hashed and uploaded by reading through it when its turn
    /// comes, so a commit of many images never holds more than one of them in memory.
    case addFile(path: String, url: URL)
    case delete(path: String)

    /// The repo path this operation touches.
    public var path: String {
        switch self {
        case let .add(path, _), let .addFile(path, _), let .delete(path): path
        }
    }
}

public struct CommitResult: Sendable, Equatable {
    public let commitOID: String
    public let commitURL: String
    public let pullRequestURL: String?

    public init(commitOID: String, commitURL: String, pullRequestURL: String? = nil) {
        self.commitOID = commitOID
        self.commitURL = commitURL
        self.pullRequestURL = pullRequestURL
    }
}

public struct HubClient: Sendable {
    public static let defaultEndpoint = URL(string: "https://huggingface.co")!

    /// Error bodies are truncated to this many bytes in `HubError.http`.
    static let errorBodyLimit = 4096
    /// Leading bytes of each file the preupload call samples (huggingface_hub sends the same).
    static let preuploadSampleBytes = 512
    /// Files per preupload and per LFS batch request, the Hub's limit as huggingface_hub applies it.
    static let batchSize = 256
    static let lfsMediaType = "application/vnd.git-lfs+json"

    public let endpoint: URL
    /// The constant token supplied by the manual-token initializer. OAuth credentials are resolved per request.
    public let token: String?
    public let transport: any HTTPTransport
    private let tokenProvider: @Sendable () async throws -> String?

    public init(token: String?, endpoint: URL = defaultEndpoint, transport: any HTTPTransport = URLSessionTransport()) {
        self.token = token
        self.endpoint = endpoint
        self.transport = transport
        tokenProvider = { token }
    }

    public init(
        tokenProvider: @escaping @Sendable () async throws -> String?,
        endpoint: URL = defaultEndpoint,
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        token = nil
        self.tokenProvider = tokenProvider
        self.endpoint = endpoint
        self.transport = transport
    }

    // MARK: - Public API

    /// A 409 can reuse a repository, but it does not change that repository's visibility.
    public func createRepo(_ repo: RepoID, private isPrivate: Bool = false, existOK: Bool = true) async throws {
        var body: JSONObject = ["type": .string("dataset"), "name": .string(repo.name)]
        if let namespace = repo.namespace {
            body["organization"] = .string(namespace)
        }
        body["private"] = .bool(isPrivate)
        _ = try await send(jsonRequest("POST", url("/api/repos/create"), body: body), accepting: existOK ? [409] : [])
        if isPrivate { try await requirePrivateDataset(repo) }
    }

    /// Verify an existing destination before sending private project media.
    public func requirePrivateDataset(_ repo: RepoID) async throws {
        let response = try await send(request("GET", url("/api/datasets/\(HubClient.encodePath(repo.id))")))
        guard let isPrivate = try parseJSON(response.body).objectValue?["private"]?.boolValue else {
            throw ConfigurationError(
                "Hugging Face did not confirm whether \(repo.id) is private. Nothing was uploaded."
            )
        }
        guard isPrivate else {
            throw ConfigurationError(
                "\(repo.id) is public. Choose a private dataset or make it private on Hugging Face."
            )
        }
    }

    /// preupload -> lfs batch -> PUT each LFS object -> one NDJSON commit (or pull request).
    ///
    /// LFS objects are hashed and uploaded one at a time; a `.addFile` operation is read from
    /// disk for each step and never kept whole between steps. `onProgress` sees `.hashing` and
    /// `.uploading` once per LFS file and `.committing` once.
    ///
    /// When `expectedParentCommit` is supplied on a direct commit (`createPR == false`), the client
    /// verifies the remote revision before uploading any LFS objects and sends `parentCommit` in the
    /// NDJSON header so the Hub rejects concurrent pushes atomically with HTTP 412 (`HubError.conflict`).
    /// When `createPR == true`, `create_pr=1` is passed to preupload and commit, `parentCommit`
    /// branches the pull request from that commit when supplied, and `CommitResult.pullRequestURL`
    /// returns the opened pull request URL.
    public func commit(
        repo: RepoID,
        operations: [CommitOperation],
        message: String,
        description: String = "",
        revision: String = "main",
        expectedParentCommit: String? = nil,
        createPR: Bool = false,
        onProgress: @escaping HubProgressHandler = { _ in }
    ) async throws -> CommitResult {
        try await executeCommit(
            CommitParameters(
                repo: repo,
                operations: operations,
                message: message,
                description: description,
                revision: revision,
                expectedParentCommit: expectedParentCommit,
                createPR: createPR,
                skipPreflight: false
            ),
            onProgress: onProgress
        )
    }

    /// Single-file convenience (push_job parity; path "concept-captioner/job.yaml").
    public func uploadFile(repo: RepoID, path: String, data: Data, message: String) async throws -> CommitResult {
        try await commit(repo: repo, operations: [.add(path: path, data: data)], message: message)
    }

    // MARK: - Requests

    public static func isCommitSHA(_ value: String) -> Bool {
        value.range(of: #"^(?:[0-9a-f]{40}|[0-9a-f]{64})$"#, options: .regularExpression) != nil
    }

    func resolveHubURL(_ raw: String) -> String {
        guard raw.hasPrefix("/") else { return raw }
        var base = endpoint.absoluteString
        while base.hasSuffix("/") {
            base.removeLast()
        }
        return base + raw
    }

    func url(_ path: String, query: String? = nil) throws -> URL {
        var base = endpoint.absoluteString
        while base.hasSuffix("/") {
            base.removeLast()
        }
        let text = base + path + (query.map { "?\($0)" } ?? "")
        guard let url = URL(string: text) else { throw HubError.malformed("could not build URL '\(text)'") }
        return url
    }

    func isOwnHost(_ url: URL) -> Bool {
        url.host()?.lowercased() == endpoint.host()?.lowercased()
    }

    func request(_ method: String, _ url: URL, authorized: Bool = true) async throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if authorized, let token = try await tokenProvider(), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    func jsonRequest(_ method: String, _ url: URL, body: JSONObject) async throws -> URLRequest {
        var request = try await request(method, url)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = JSONValue.object(body).pythonDumpsData()
        return request
    }

    /// Sends through the transport, mapping failures to `HubError`: thrown errors become
    /// `.transport`, non-2xx statuses outside `accepting` become `.http` with a truncated body.
    func send(_ request: URLRequest, accepting: Set<Int> = []) async throws -> HTTPResponse {
        let response: HTTPResponse
        do {
            response = try await transport.send(request)
        } catch let error as HubError {
            throw error
        } catch {
            throw HubError.transport(HubClient.describe(error))
        }
        guard (200 ..< 300).contains(response.status) || accepting.contains(response.status) else {
            throw HubError.http(status: response.status, body: HubClient.truncatedText(response.body))
        }
        return response
    }

    func parseJSON(_ data: Data) throws -> JSONValue {
        do {
            return try JSONValue(parsing: data)
        } catch {
            throw HubError.malformed("reply is not JSON: \(HubClient.truncatedText(data))")
        }
    }

    // MARK: - Helpers

    /// Characters kept verbatim inside one path segment: `.urlPathAllowed` without the separator.
    private static let segmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    /// Percent-encodes one segment; a `/` inside it (a revision like `refs/pr/1`) becomes `%2F`.
    static func encodeSegment(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: segmentAllowed) ?? segment
    }

    /// Percent-encodes each `/`-separated segment, keeping the separators.
    static func encodePath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false).map { encodeSegment(String($0)) }
            .joined(separator: "/")
    }

    /// The `rel="next"` target of a `Link` header (RFC 8288 `<url>; rel=next` entries), nil when absent.
    static func nextLink(in headers: [String: String]) throws -> URL? {
        guard let link = headers["link"] else { return nil }
        var rest = Substring(link)
        while let open = rest.firstIndex(of: "<") {
            guard let close = rest[open...].firstIndex(of: ">") else {
                throw HubError.malformed("unterminated Link header: \(link)")
            }
            let target = rest[rest.index(after: open) ..< close]
            let tail = rest[rest.index(after: close)...]
            let end = tail.firstIndex(of: ",") ?? tail.endIndex
            let isNext = tail[..<end].split(separator: ";").contains { parameter in
                let text = parameter.trimmingCharacters(in: .whitespaces).lowercased()
                return text == "rel=\"next\"" || text == "rel=next"
            }
            if isNext {
                guard let url = URL(string: String(target)) else {
                    throw HubError.malformed("Link next target is not a URL: \(target)")
                }
                return url
            }
            rest = tail[end...]
        }
        return nil
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// An integer field that the Hub may send as an int or (for very large sizes) a double.
    static func integer(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        if let int = value.intValue { return int }
        if let double = value.doubleValue, double.isFinite, double.magnitude < 9_007_199_254_740_992 {
            return Int(double)
        }
        return nil
    }

    /// UTF-8 text of at most `errorBodyLimit` bytes; a split multi-byte character shows as a replacement mark.
    static func truncatedText(_ data: Data) -> String {
        // swiftlint:disable:next optional_data_string_conversion
        String(decoding: data.prefix(errorBodyLimit), as: UTF8.self)
    }

    static func describe(_ error: any Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription {
            return text
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain || nsError.domain == NSCocoaErrorDomain {
            return nsError.localizedDescription
        }
        return String(describing: error)
    }
}
