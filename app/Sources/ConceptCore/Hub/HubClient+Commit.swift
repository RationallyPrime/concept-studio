// Hugging Face Hub NDJSON commits, pull requests, atomic parentCommit checks, and LFS uploads.

import Foundation

extension HubClient {
    enum UploadMode: String {
        case regular
        case lfs
    }

    struct CommitParameters {
        let repo: RepoID
        let operations: [CommitOperation]
        let message: String
        let description: String
        let revision: String
        let expectedParentCommit: String?
        let createPR: Bool
        let skipPreflight: Bool
    }

    struct CommitExecution {
        let result: CommitResult?
        let uploadedPaths: [String]
        let ignoredPaths: [String]
    }

    /// An LFS batch action `{href, header?}`.
    struct LFSAction {
        let href: URL
        let headers: [String: String]

        init(_ action: JSONObject, named name: String, in entry: JSONValue) throws {
            guard let href = action["href"]?.stringValue, let url = URL(string: href) else {
                throw HubError.malformed("LFS \(name) action has no usable href: \(entry.pythonDumps())")
            }
            self.href = url
            var headers: [String: String] = [:]
            for pair in (action["header"]?.objectValue ?? [:]).pairs {
                headers[pair.key] = pair.value.stringValue ?? pair.value.pythonDumps()
            }
            self.headers = headers
        }
    }

    struct LFSUpload {
        let oid: String
        let href: URL
        let headers: [String: String]
        /// The `verify` action of the same batch entry; the Hub sends one, a bare LFS server may not.
        let verify: LFSAction?
    }

    func executeCommit(
        _ params: CommitParameters,
        onProgress: @escaping HubProgressHandler
    ) async throws -> CommitResult {
        let execution = try await executeCommitDetailed(
            params, skipIfEmptyAfterIgnore: false, onProgress: onProgress
        )
        guard let result = execution.result else {
            throw HubError.malformed("commit produced no result")
        }
        return result
    }

    func executeCommitDetailed(
        _ params: CommitParameters,
        skipIfEmptyAfterIgnore: Bool,
        onProgress: @escaping HubProgressHandler
    ) async throws -> CommitExecution {
        guard !params.operations.isEmpty else {
            throw HubError.malformed("a commit needs at least one operation")
        }
        try await validateCommitTarget(params)
        let adds = try params.operations.compactMap(CommitSource.init)
        let modes = try await preupload(
            repo: params.repo, revision: params.revision, adds: adds, createPR: params.createPR
        )
        let payload = try buildCommitPayload(
            params: params, adds: adds, modes: modes, onProgress: onProgress
        )
        if skipIfEmptyAfterIgnore, payload.lines.count <= 1 {
            return CommitExecution(
                result: nil,
                uploadedPaths: payload.uploadedPaths,
                ignoredPaths: payload.ignoredPaths
            )
        }
        try await uploadLFS(repo: params.repo, objects: payload.lfsObjects, onProgress: onProgress)
        onProgress(HubProgress(phase: .committing, total: payload.lines.count - 1))
        let result = try await sendCommit(params, lines: payload.lines)
        return CommitExecution(
            result: result,
            uploadedPaths: payload.uploadedPaths,
            ignoredPaths: payload.ignoredPaths
        )
    }

    private func validateCommitTarget(_ params: CommitParameters) async throws {
        if params.createPR, params.revision.hasPrefix("refs/pr/") {
            throw HubError.malformed("cannot open a new pull request from pull request ref '\(params.revision)'")
        }
        guard let expectedParentCommit = params.expectedParentCommit else { return }
        guard Self.isCommitSHA(expectedParentCommit) else {
            throw HubError.malformed(
                "expectedParentCommit must be a 40- or 64-character lowercase commit SHA, got '\(expectedParentCommit)'"
            )
        }
        guard !params.createPR, !params.skipPreflight else { return }
        let remoteHead = try await revisionSHA(repo: params.repo, revision: params.revision, kind: .dataset)
        guard remoteHead == expectedParentCommit else {
            throw HubError.conflict(
                expected: expectedParentCommit,
                actual: remoteHead,
                message: "The remote repository changed on Hugging Face before upload "
                    + "(expected commit \(expectedParentCommit), found \(remoteHead)). "
                    + "Refresh before committing so nothing is overwritten."
            )
        }
    }

    private struct BuiltCommitPayload {
        let lines: [JSONValue]
        let lfsObjects: [(oid: String, source: CommitSource)]
        let uploadedPaths: [String]
        let ignoredPaths: [String]
    }

    private func buildCommitPayload(
        params: CommitParameters,
        adds: [CommitSource],
        modes: [String: UploadMode],
        onProgress: HubProgressHandler
    ) throws -> BuiltCommitPayload {
        var headerValue: JSONObject = [
            "summary": .string(params.message),
            "description": .string(params.description),
        ]
        if let expectedParentCommit = params.expectedParentCommit {
            headerValue["parentCommit"] = .string(expectedParentCommit)
        }
        var lines: [JSONValue] = [.object(["key": .string("header"), "value": .object(headerValue)])]
        // Files the preupload told us to ignore (.gitignore'd) are left out of the commit.
        let lfsAdds = adds.filter { modes[$0.path] == .lfs }
        // In operation order, so upload progress walks the files the way the caller listed them.
        var lfsObjects: [(oid: String, source: CommitSource)] = []
        var lfsOIDs: Set<String> = []
        var uploadedPaths: [String] = []
        var ignoredPaths: [String] = []
        var hashed = 0
        var next = adds.startIndex // `adds` holds the add operations in order
        for operation in params.operations {
            switch operation {
            case .add, .addFile:
                let add = adds[next]
                next += 1
                guard let mode = modes[add.path] else {
                    ignoredPaths.append(add.path)
                    continue
                }
                uploadedPaths.append(add.path)
                switch mode {
                case .regular:
                    try lines.append(.object(["key": .string("file"), "value": .object([
                        "path": .string(add.path), "content": .string(add.bytes().base64EncodedString()),
                        "encoding": .string("base64"),
                    ])]))
                case .lfs:
                    onProgress(HubProgress(
                        phase: .hashing, path: add.path, completed: hashed, total: lfsAdds.count, bytes: add.size
                    ))
                    let oid = try add.sha256Hex()
                    hashed += 1
                    if lfsOIDs.insert(oid).inserted {
                        lfsObjects.append((oid, add))
                    }
                    lines.append(.object(["key": .string("lfsFile"), "value": .object([
                        "path": .string(add.path), "algo": .string("sha256"), "oid": .string(oid),
                        "size": .int(add.size),
                    ])]))
                }
            case let .delete(path):
                lines.append(.object(["key": .string("deletedFile"), "value": .object(["path": .string(path)])]))
            }
        }
        return BuiltCommitPayload(
            lines: lines,
            lfsObjects: lfsObjects,
            uploadedPaths: uploadedPaths,
            ignoredPaths: ignoredPaths
        )
    }

    package func commitWorkerFile(repo: RepoID, file: HubFile) async throws -> String {
        try await requirePrivateDataset(repo)
        let params = CommitParameters(
            repo: repo, operations: [], message: "Save private render preparation", description: "",
            revision: "main", expectedParentCommit: nil, createPR: false, skipPreflight: false
        )
        return try await sendCommit(params, lines: [
            .object(["key": .string("header"), "value": .object(["summary": .string(params.message)])]),
            .object(["key": .string("lfsFile"), "value": .object([
                "path": .string(file.path), "algo": .string("sha256"), "oid": .string(file.oid),
                "size": .int(file.size),
            ])]),
        ]).commitOID
    }

    private func sendCommit(_ params: CommitParameters, lines: [JSONValue]) async throws -> CommitResult {
        var request = try await request(
            "POST",
            url(
                "/api/datasets/\(HubClient.encodePath(params.repo.id))/commit/"
                    + "\(HubClient.encodeSegment(params.revision))",
                query: params.createPR ? "create_pr=1" : nil
            )
        )
        request.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(lines.map { $0.pythonDumps() }.joined(separator: "\n").utf8)
        let response: HTTPResponse
        do {
            response = try await send(request)
        } catch let HubError.http(status, body) where status == 412 && params.expectedParentCommit != nil {
            let parent = params.expectedParentCommit ?? ""
            let detail = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = detail.isEmpty ? "" : " (\(detail))"
            throw HubError.conflict(
                expected: parent,
                actual: nil,
                message: "The remote repository changed on Hugging Face before the commit finished "
                    + "(expected parent commit \(parent)). Nothing was overwritten; refresh and try again.\(suffix)"
            )
        }
        let reply = try parseJSON(response.body)
        guard let oid = reply.objectValue?["commitOid"]?.stringValue,
              let rawCommitURL = reply.objectValue?["commitUrl"]?.stringValue
        else {
            throw HubError.malformed("commit reply has no commitOid/commitUrl: \(reply.pythonDumps())")
        }
        let rawPullRequestURL = reply.objectValue?["pullRequestUrl"]?.stringValue
        let pullRequestURL = rawPullRequestURL.flatMap { $0.isEmpty ? nil : resolveHubURL($0) }
        if params.createPR, pullRequestURL == nil {
            throw HubError.malformed("pull request reply has no pullRequestUrl: \(reply.pythonDumps())")
        }
        return CommitResult(
            commitOID: oid,
            commitURL: resolveHubURL(rawCommitURL),
            pullRequestURL: pullRequestURL
        )
    }

    /// POST /api/datasets/{repo}/preupload/{revision}: the Hub decides, from a 512-byte sample and
    /// the size, which files are LFS. Files it flags `shouldIgnore` are absent from the result.
    func preupload(
        repo: RepoID,
        revision: String,
        adds: [CommitSource],
        createPR: Bool = false
    ) async throws -> [String: UploadMode] {
        var modes: [String: UploadMode] = [:]
        var start = 0
        while start < adds.count {
            let batch = adds[start ..< min(start + HubClient.batchSize, adds.count)]
            start += HubClient.batchSize
            let files = try batch.map { add in
                try JSONValue.object([
                    "path": .string(add.path),
                    "sample": .string(add.sample().base64EncodedString()),
                    "size": .int(add.size),
                ])
            }
            let target = try url(
                "/api/datasets/\(HubClient.encodePath(repo.id))/preupload/\(HubClient.encodeSegment(revision))",
                query: createPR ? "create_pr=1" : nil
            )
            let reply = try await parseJSON(send(jsonRequest("POST", target, body: ["files": .array(files)])).body)
            guard let entries = reply.objectValue?["files"]?.arrayValue else {
                throw HubError.malformed("preupload reply has no files: \(reply.pythonDumps())")
            }
            var answered: Set<String> = []
            for entry in entries {
                guard let object = entry.objectValue, let path = object["path"]?.stringValue,
                      let modeName = object["uploadMode"]?.stringValue, let mode = UploadMode(rawValue: modeName)
                else {
                    throw HubError.malformed("preupload entry needs path and uploadMode: \(entry.pythonDumps())")
                }
                answered.insert(path)
                if object["shouldIgnore"]?.boolValue != true {
                    modes[path] = mode
                }
            }
            if let missing = batch.first(where: { !answered.contains($0.path) }) {
                throw HubError.malformed("preupload did not answer for '\(missing.path)'")
            }
        }
        return modes
    }

    /// POST the LFS batches, then PUT every object the Hub does not have yet to the href it
    /// hands back, with the headers it names and without the Hub token (that host is a CDN, not
    /// the Hub), and POST the batch's `verify` action (when it names one) so the Hub registers
    /// the object before the commit references it, as huggingface_hub does. Uploads follow
    /// `objects` order; each object's bytes are read for its PUT alone, so one object is in
    /// memory at a time.
    func uploadLFS(
        repo: RepoID,
        objects: [(oid: String, source: CommitSource)],
        onProgress: HubProgressHandler = { _ in }
    ) async throws {
        guard !objects.isEmpty else { return }
        var actions: [String: LFSUpload] = [:]
        var start = 0
        while start < objects.count {
            let batch = objects[start ..< min(start + HubClient.batchSize, objects.count)]
            start += HubClient.batchSize
            for action in try await lfsBatch(repo: repo, objects: batch.map { ($0.oid, $0.source.size) }) {
                actions[action.oid] = action
            }
        }
        let pending = objects.filter { actions[$0.oid] != nil }
        for (index, object) in pending.enumerated() {
            let action = actions[object.oid]!
            onProgress(HubProgress(
                phase: .uploading, path: object.source.path, completed: index, total: pending.count,
                bytes: object.source.size
            ))
            var put = URLRequest(url: action.href)
            put.httpMethod = "PUT"
            for (name, value) in action.headers {
                put.setValue(value, forHTTPHeaderField: name)
            }
            put.httpBody = try object.source.bytes()
            _ = try await send(put)
            if let verify = action.verify {
                try await verifyLFS(verify, oid: object.oid, size: object.source.size)
            }
        }
    }

    /// POST {oid, size} to the batch reply's verify href with the LFS media types, the headers
    /// the action names, and the Hub token when the href is on the Hub (it normally is; the
    /// upload href is not). A non-2xx reply is `HubError.http`: the object is not registered.
    private func verifyLFS(_ verify: LFSAction, oid: String, size: Int) async throws {
        var request = try await request("POST", verify.href, authorized: isOwnHost(verify.href))
        request.setValue(HubClient.lfsMediaType, forHTTPHeaderField: "Accept")
        request.setValue(HubClient.lfsMediaType, forHTTPHeaderField: "Content-Type")
        for (name, value) in verify.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.httpBody = JSONValue.object(["oid": .string(oid), "size": .int(size)]).pythonDumpsData()
        _ = try await send(request)
    }

    /// One LFS batch call; returns the upload actions for objects the server still needs.
    private func lfsBatch(repo: RepoID, objects: [(oid: String, size: Int)]) async throws -> [LFSUpload] {
        var request = try await request(
            "POST",
            url("/datasets/\(HubClient.encodePath(repo.id)).git/info/lfs/objects/batch")
        )
        request.setValue(HubClient.lfsMediaType, forHTTPHeaderField: "Accept")
        request.setValue(HubClient.lfsMediaType, forHTTPHeaderField: "Content-Type")
        request.httpBody = JSONValue.object([
            "operation": .string("upload"),
            // Only single-request uploads: the Hub then answers every object below its 5 GB
            // single-PUT ceiling with a basic upload. Advertising multipart made it hand back
            // chunked uploads for ordinary files (a 16 MB photo), which this client does not do.
            "transfers": .array([.string("basic")]),
            "objects": .array(objects.map { .object(["oid": .string($0.oid), "size": .int($0.size)]) }),
            "hash_algo": .string("sha256"),
        ]).pythonDumpsData()
        let reply = try await parseJSON(send(request).body)
        guard let entries = reply.objectValue?["objects"]?.arrayValue else {
            throw HubError.malformed("LFS batch reply has no objects: \(reply.pythonDumps())")
        }
        var uploads: [LFSUpload] = []
        for entry in entries {
            guard let object = entry.objectValue, let oid = object["oid"]?.stringValue else {
                throw HubError.malformed("LFS batch entry needs an oid: \(entry.pythonDumps())")
            }
            if let error = object["error"]?.objectValue {
                throw HubError.http(
                    status: HubClient.integer(error["code"]) ?? 0,
                    body: error["message"]?.stringValue ?? entry.pythonDumps()
                )
            }
            // No actions: the server already stores this object.
            guard let upload = object["actions"]?.objectValue?["upload"]?.objectValue else { continue }
            if upload["header"]?.objectValue?["chunk_size"] != nil {
                throw HubError.unsupported("multipart upload requested; only files under 5 GB are supported")
            }
            let uploadAction = try LFSAction(upload, named: "upload", in: entry)
            var verifyAction: LFSAction?
            if let verify = object["actions"]?.objectValue?["verify"]?.objectValue {
                verifyAction = try LFSAction(verify, named: "verify", in: entry)
            }
            uploads.append(
                LFSUpload(
                    oid: oid, href: uploadAction.href, headers: uploadAction.headers, verify: verifyAction
                )
            )
        }
        return uploads
    }
}
