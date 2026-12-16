import ConceptCore
import CryptoKit
import Foundation
import Network

struct CockpitComfyMovie: Sendable, Equatable, Codable {
    let filename: String
    let subfolder: String
    let type: String
}

struct CockpitSubmission: Sendable {
    let id: String
    let warning: String?
}

struct CockpitPromptRejection: LocalizedError {
    let reason: String
    var errorDescription: String? {
        reason
    }
}

struct MissingSubmittedTake: LocalizedError {
    var errorDescription: String? {
        "The submitted take is missing from this server. Check its original pod."
    }
}

enum CockpitComfyHistory: Sendable, Equatable {
    case pending
    case failed(String)
    case completed(CockpitComfyMovie)
    case partial(files: [CockpitComfyMovie], reason: String, runNumber: Int?)
    case stageOutput(files: [CockpitComfyMovie], message: String, runNumber: Int?)
}

struct CockpitComfyClient: Sendable {
    private static let queueAction = "queue the take"
    private let baseURL: URL
    private let session: URLSession

    init(baseURL: URL, session: URLSession = .shared) throws {
        guard let host = baseURL.host()?.lowercased(), !host.isEmpty,
              baseURL.user() == nil, baseURL.password() == nil,
              baseURL.query() == nil, baseURL.fragment() == nil,
              baseURL.scheme?.lowercased() == "https"
              || (baseURL.scheme?.lowercased() == "http" && Self.isLocal(host)) else {
            throw StudioError.message(
                "Use an HTTPS ComfyUI URL or a local HTTP URL such as http://127.0.0.1:8188. "
                    + "Enter the base URL without a username, password, query, or fragment."
            )
        }
        self.baseURL = baseURL
        self.session = session
    }

    func submit(graph: JSONObject, clientID: UUID? = nil) async throws -> CockpitSubmission {
        try await submit(body: Self.body(graph: graph, clientID: clientID))
    }

    static func body(graph: JSONObject, clientID: UUID?) -> Data {
        var payload: JSONObject = ["prompt": .object(graph)]
        if let clientID { payload["client_id"] = .string(clientID.uuidString) }
        return JSONValue.object(payload).pythonDumpsData()
    }

    func submit(body: Data) async throws -> CockpitSubmission {
        var request = request(to: baseURL.appendingPathComponent("prompt"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let response = try await json(request, action: Self.queueAction)
        // ComfyUI can accept a valid output even when its reply lists errors for another output.
        if let id = response["prompt_id"]?.stringValue, Self.validPromptID(id) {
            return CockpitSubmission(id: id, warning: Self.validationError(response))
        }
        if let error = Self.validationError(response) {
            throw CockpitPromptRejection(reason: "ComfyUI rejected the job. \(error)")
        }
        throw StudioError.message("ComfyUI did not return a prompt ID. Check its queue before sending this take again.")
    }

    func stop(promptID: String) async throws -> Bool {
        guard Self.validPromptID(promptID) else { throw StudioError.message("This take has no valid job ID.") }
        let url = baseURL.appendingPathComponent("api/jobs").appendingPathComponent(promptID)
            .appendingPathComponent("cancel")
        var command = request(to: url)
        command.httpMethod = "POST"
        let reply = try await json(command, action: "stop this take")
        guard case let .bool(cancelled) = reply["cancelled"] else {
            throw StudioError.message("The GPU did not confirm the stop request.")
        }
        return cancelled
    }

    func recoverPromptID(clientID: UUID) async throws -> String? {
        let client = clientID.uuidString
        var queueError: (any Error)?
        do {
            if let job = try await queuedPrompts().first(where: { $0.clientID == client }) { return job.id }
        } catch {
            queueError = error
        }
        // A take that was running can have moved to history by the time the queue is read.
        let url = baseURL.appendingPathComponent("history")
        let history = try await json(request(to: url), action: "find the original take in history")
        if let match = history.pairs.first(where: { id, record in
            guard let entry = record.objectValue?["prompt"], let job = Self.queueEntry(entry) else { return false }
            return job.id == id && job.clientID == client
        }) { return match.key }
        if let queueError { throw queueError }
        return nil
    }

    func hasQueuedWork() async throws -> Bool {
        try await !queuedPrompts().isEmpty
    }

    private func queuedPrompts() async throws -> [(id: String, clientID: String?)] {
        let url = baseURL.appendingPathComponent("queue")
        let queue = try await json(request(to: url), action: "read the render queue")
        guard let running = queue["queue_running"]?.arrayValue, let pending = queue["queue_pending"]?.arrayValue else {
            throw StudioError.message("ComfyUI returned an unreadable render queue.")
        }
        return (running + pending).compactMap(Self.queueEntry)
    }

    private static func queueEntry(_ entry: JSONValue) -> (id: String, clientID: String?)? {
        // ComfyUI uses [number, prompt_id, graph, extra_data, outputs_to_execute] in queue and history.
        guard let values = entry.arrayValue, values.count >= 4, let id = values[1].stringValue, validPromptID(id)
        else { return nil }
        return (id, values[3].objectValue?["client_id"]?.stringValue)
    }

    func isH3Ready() async throws -> Bool {
        guard let className = H3CockpitGraph.stationNodeClasses[H3CockpitGraph.Stage.generateOnly.outputNodeID]
        else { return false }
        let url = baseURL.appendingPathComponent("object_info").appendingPathComponent(className)
        let info = try await json(request(to: url, timeout: 5), action: "check H3 Lab startup")
        return info[className]?.objectValue != nil
    }

    func isLTXReady() async throws -> Bool {
        let className = "LTXVDualCFGGuider"
        let url = baseURL.appendingPathComponent("object_info").appendingPathComponent(className)
        let info = try await json(request(to: url, timeout: 5), action: "check LTX-2.5 startup")
        return info[className]?.objectValue != nil
    }

    func isReady(for profile: CockpitRentalProfile) async throws -> Bool {
        switch profile {
        case .h3Only:
            try await isH3Ready()
        case .h3AndLTX:
            if try await isH3Ready() { try await isLTXReady() } else { false }
        case .ltxOnly:
            try await isLTXReady()
        }
    }

    func podGuardStatus() async throws -> CockpitPodGuardStatus {
        let endpoint = baseURL.appendingPathComponent("view")
        guard var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw StudioError.message("The H3 Lab spending and idle guard URL is invalid.")
        }
        url.queryItems = [
            URLQueryItem(name: "filename", value: ".conceptstudio-h3-guard.json"),
            URLQueryItem(name: "type", value: "output"),
        ]
        guard let resolved = url.url else {
            throw StudioError.message("The H3 Lab spending and idle guard URL is invalid.")
        }
        let (data, response) = try await transfer(action: "check H3 Lab spending and idle protection") {
            try await session.data(for: request(to: resolved, timeout: 5), delegate: NoRedirect())
        }
        try Self.check(response, action: "check H3 Lab spending and idle protection")
        guard data.count <= 4096 else {
            throw StudioError.message("The H3 Lab guard returned an invalid heartbeat.")
        }
        return try JSONDecoder().decode(CockpitPodGuardStatus.self, from: data)
    }

    func checkProductionGraph(_ take: TakeRecord) async throws {
        // Reveals are ordinary generated H3 takes with an approved lease. The cockpit graph includes
        // dynamic sockets and UI metadata that Comfy omits from the repair and finish schema check.
        if take.reveal != nil, take.request.renderModel != .ltx25, take.repair == nil, take.finish == nil { return }
        try await ProductionGraphCapabilities.validate(take, info: installedNodes())
    }

    /// Every node this server offers, with its inputs and the model files it can load.
    func installedNodes() async throws -> JSONObject {
        try await json(
            request(to: baseURL.appendingPathComponent("object_info")), action: "check the installed render nodes"
        )
    }

    /// ComfyUI inventories local models and uploaded inputs in its widget definitions.
    func installedChoices(classes: Set<String>) async throws -> CockpitPodCatalog {
        let info = try await json(
            request(to: baseURL.appendingPathComponent("object_info")),
            action: "read available controls"
        )
        var catalog = CockpitPodCatalog(info, classes: classes)
        // LoraManager's structured widget does not carry the server's file menu.
        if let (data, response) = try? await session.data(
               for: request(to: baseURL.appendingPathComponent("models/loras")),
               delegate: NoRedirect()
           ),
           (response as? HTTPURLResponse)?.statusCode == 200 {
            catalog.loras = (try? JSONValue(parsing: data).arrayValue?.compactMap(\.stringValue)) ?? []
        }
        return catalog
    }

    func uploadInput(_ url: URL, digest: String? = nil) async throws -> String {
        let boundary = UUID().uuidString
        let body = FileManager.default.temporaryDirectory.appendingPathComponent(boundary)
        defer { try? FileManager.default.removeItem(at: body) }
        // ComfyUI's upload endpoint stores arbitrary input media; use a unique filename to avoid collisions.
        let name = (digest ?? UUID().uuidString) + "." + url.pathExtension.lowercased()
        let prefix = "--\(boundary)\r\nContent-Disposition: form-data; name=\"image\"; filename=\"\(name)\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n"
        try Data(prefix.utf8).write(to: body)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: body)
        do {
            var checksum = SHA256()
            try output.seekToEnd()
            while let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                if digest != nil { checksum.update(data: chunk) }
                try output.write(contentsOf: chunk)
            }
            if let digest, checksum.finalize().map({ String(format: "%02x", $0) }).joined() != digest {
                throw StudioError.message("The render input changed while staging. Restore its original bytes.")
            }
            try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            try output.close()
        } catch { try? output.close(); throw error }
        var upload = request(to: baseURL.appendingPathComponent("upload/image"), timeout: 600)
        upload.httpMethod = "POST"
        upload.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await session.upload(for: upload, fromFile: body, delegate: NoRedirect())
        try Self.check(response, action: "upload the selected input")
        guard let file = try JSONValue(parsing: data).objectValue,
              let savedName = file["name"]?.stringValue, !savedName.isEmpty else {
            throw StudioError.message("ComfyUI did not return a name for the uploaded input.")
        }
        let folder = file["subfolder"]?.stringValue ?? ""
        if digest != nil, savedName != name || !folder.isEmpty {
            throw StudioError.message("The server could not retain the content-addressed input name.")
        }
        return folder.isEmpty ? savedName : folder + "/" + savedName
    }
}

extension CockpitComfyClient {
    func history(
        promptID: String,
        outputNode: String = H3CockpitGraph.assemblyNodeID,
        validating: Bool = false,
        keepStageOutputs: Bool = false
    ) async throws -> CockpitComfyHistory {
        try await reportedHistory(
            promptID: promptID,
            outputNode: outputNode,
            validating: validating,
            keepStageOutputs: keepStageOutputs,
            production: false
        ).result
    }

    func reportedHistory(
        promptID: String,
        outputNode: String,
        validating: Bool = false,
        keepStageOutputs: Bool,
        production: Bool
    ) async throws
        -> (result: CockpitComfyHistory, record: JSONObject?) {
        guard Self.validPromptID(promptID) else { throw StudioError.message("The ComfyUI prompt ID is invalid.") }
        let url = baseURL.appendingPathComponent("history").appendingPathComponent(promptID)
        func readEntry() async throws -> JSONValue? {
            let response = try await json(request(to: url), action: "read take history")
            if let error = Self.validationError(response) {
                throw StudioError.message("ComfyUI history failed. \(error)")
            }
            return response[promptID]
        }
        var entry = try await readEntry()
        if entry == nil {
            if try await queuedPrompts().contains(where: { $0.id == promptID }) { return (.pending, nil) }
            // Check history again so a take that just finished is not mistaken for a lost one.
            entry = try await readEntry()
        }
        guard let entry else {
            if production {
                throw MissingSubmittedTake()
            }
            return (.failed(
                "ComfyUI no longer has this take in its queue or history. The render pod may have restarted."
            ), nil)
        }
        guard let record = entry.objectValue else {
            throw StudioError.message("ComfyUI returned an unreadable take history entry.")
        }

        let result = Self.historyResult(
            record,
            outputNode: outputNode,
            validating: validating,
            keepStageOutputs: keepStageOutputs,
            production: production
        )
        return (result, record)
    }

    private static func historyResult(
        _ record: JSONObject,
        outputNode: String,
        validating: Bool,
        keepStageOutputs: Bool,
        production: Bool
    ) -> CockpitComfyHistory {
        let status = record["status"]?.objectValue
        let failure = Self.executionFailure(status)
        if failure == nil, status?["completed"]?.boolValue == false { return .pending }
        let outputs = record["outputs"]?.objectValue
        let result = outputs?[outputNode]?.objectValue
        func artifacts(at node: String) -> [CockpitComfyMovie] {
            let channels = production ? ["images", "audio", "gifs", "files"] : ["images"]
            let images = channels.flatMap { outputs?[node]?.objectValue?[$0]?.arrayValue ?? [] }
            return images.compactMap { item in
                guard let file = item.objectValue, let name = file["filename"]?.stringValue,
                      let folder = file["subfolder"]?.stringValue, file["type"]?.stringValue == "output",
                      Self.validOutputName(name, production: production) else { return nil }
                return CockpitComfyMovie(filename: name, subfolder: folder, type: "output")
            }
        }
        let runNumber = outputs?["71"]?.objectValue?["mmh3_run"]?.arrayValue?.first?.objectValue?["number"]?.intValue
        func incomplete(_ reason: String) -> CockpitComfyHistory {
            guard keepStageOutputs else { return .failed(reason) }
            var saved: [CockpitComfyMovie] = []
            for node in production ? (outputs?.keys.sorted() ?? []) : ["86", "81", "71", "111"] {
                for file in artifacts(at: node) where !saved.contains(file) {
                    saved.append(file)
                }
            }
            return saved.isEmpty && runNumber == nil ? .failed(reason) : .partial(
                files: saved,
                reason: reason,
                runNumber: runNumber
            )
        }
        if let failure { return incomplete(failure) }
        let files = artifacts(at: outputNode)
        var plates = keepStageOutputs && outputNode != "111" ? artifacts(at: "111") : []
        if production {
            for node in outputs?.keys.sorted() ?? [] where node != outputNode {
                for file in artifacts(at: node) where !files.contains(file) && !plates.contains(file) {
                    plates.append(file)
                }
            }
        }
        let notes = result?["text"]?.arrayValue?.compactMap(\.stringValue).joined(separator: "\n") ?? ""
        if validating {
            let allNotes = outputs?.pairs
                .flatMap { $0.value.objectValue?["text"]?.arrayValue?.compactMap(\.stringValue) ?? [] } ?? []
            guard !allNotes.isEmpty else { return .failed("ComfyUI returned no validation report.") }
            return .stageOutput(files: plates, message: allNotes.joined(separator: "\n"), runNumber: nil)
        }
        if outputNode == H3CockpitGraph.assemblyNodeID {
            guard let first = files.first, Self.isMovie(first.filename) else {
                return incomplete("ComfyUI finished without an assembled movie from Cockpit node \(outputNode).")
            }
            if !keepStageOutputs, runNumber == nil { return .completed(first) }
            return .stageOutput(
                files: keepStageOutputs ? files + plates : [first],
                message: notes,
                runNumber: runNumber
            )
        }
        guard !files.isEmpty || !notes.isEmpty else {
            return incomplete("ComfyUI finished without a result for the selected stage (node \(outputNode)).")
        }
        return .stageOutput(files: files + plates, message: notes, runNumber: runNumber)
    }

    func download(_ movie: CockpitComfyMovie, to destination: URL) async throws {
        guard destination.isFileURL else { throw StudioError.message("Choose a local output folder.") }
        let url = try Self.outputURL(for: movie, at: baseURL.appendingPathComponent("view"))
        let (temporary, response) = try await transfer(action: "download the assembled movie") {
            try await session.download(for: request(to: url, timeout: 600), delegate: NoRedirect())
        }
        let files = FileManager.default
        defer { try? files.removeItem(at: temporary) }
        try Task.checkCancellation()
        try Self.check(response, action: "download the assembled movie")
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, Self.accepts(response.mimeType, for: movie.filename) else {
            throw StudioError.message("ComfyUI did not serve the assembled movie. Check its output and proxy URL.")
        }

        // Stage alongside the destination so the final move is on one volume.
        let staging = destination.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).download")
        defer { try? files.removeItem(at: staging) }
        do {
            try files.moveItem(at: temporary, to: staging)
            try Task.checkCancellation()
            try files.moveItem(at: staging, to: destination)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw StudioError.message("Could not save the assembled movie. \(error.localizedDescription)")
        }
    }

    static func outputURL(for movie: CockpitComfyMovie, at endpoint: URL) throws -> URL {
        guard movie.type == "output", validOutputName(movie.filename, production: true),
              var components = URLComponents(
                  url: endpoint, resolvingAgainstBaseURL: false
              ) else { throw StudioError.message("The assembled movie or its save location is invalid.") }
        components.queryItems = [
            URLQueryItem(name: "filename", value: movie.filename),
            URLQueryItem(name: "subfolder", value: movie.subfolder),
            URLQueryItem(name: "type", value: movie.type),
        ]
        // ComfyUI decodes its query as form data, where an unescaped plus becomes a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw StudioError.message("The assembled movie URL is invalid.") }
        return url
    }

    private func request(to url: URL, timeout: TimeInterval = 30) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.setValue("ConceptStudio (ComfyUI client)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func json(_ request: URLRequest, action: String) async throws -> JSONObject {
        let (data, response) = try await transfer(action: action) {
            try await session.data(for: request, delegate: NoRedirect())
        }
        let object = (try? JSONValue(parsing: data))?.objectValue
        if action == Self.queueAction, (response as? HTTPURLResponse)?.statusCode == 400 {
            let details = Self.validationError(object) ?? "Check the render settings and ComfyUI's server log."
            throw CockpitPromptRejection(reason: "ComfyUI rejected the job (HTTP 400). " + details)
        }
        try Self.check(response, action: action, detail: Self.validationError(object))
        guard let object else {
            let recovery = action == Self.queueAction
                ? "Check its queue before sending this take again."
                : "Check its base URL and any proxy path."
            throw StudioError.message("ComfyUI returned an unreadable reply. \(recovery)")
        }
        return object
    }

    private func transfer<Value>(action: String, _ work: () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        do { return try await work() } catch {
            if Task.isCancelled { throw CancellationError() }
            DevTrace.shared.event("ComfyUI: could not \(action)", trace: baseURL.host(), level: .warn, [
                "action": action, "comfy.url": baseURL.absoluteString, "error.detail": String(describing: error),
            ])
            let recovery = action == Self.queueAction
                ? " Check ComfyUI’s queue before sending this take again."
                : " Check that ComfyUI is running at the configured URL."
            throw StudioError.message("Could not \(action). \(error.localizedDescription)\(recovery)")
        }
    }

    private static func check(_ response: URLResponse, action: String, detail: String? = nil) throws {
        guard let http = response as? HTTPURLResponse else {
            throw StudioError.message("ComfyUI did not return an HTTP response.")
        }
        guard (200 ..< 300).contains(http.statusCode) else {
            let name = "ComfyUI HTTP \(http.statusCode): \(action)"
            DevTrace.shared.event(name, trace: http.url?.host(), level: .warn, [
                "action": action, "http.status": http.statusCode, "http.path": http.url?.path(), "detail": detail,
            ])
            let recovery = detail ?? (
                action == queueAction && http.statusCode >= 500
                    ? "Check its queue before sending this take again."
                    : "Check that the ComfyUI URL, proxy path, and access are correct."
            )
            throw StudioError.message("ComfyUI could not \(action) (HTTP \(http.statusCode)). \(recovery)")
        }
    }

    private static func validationError(_ object: JSONObject?) -> String? {
        if let nodes = object?["node_errors"]?.objectValue {
            for (id, value) in nodes.pairs {
                let error = value.objectValue?["errors"]?.arrayValue?.first?.objectValue
                if let message = error?["message"]?.stringValue {
                    let detail = [message, error?["details"]?.stringValue].compactMap(\.self).joined(separator: " ")
                    return "Node \(id) · \(detail.prefix(500))"
                }
            }
        }
        if let error = object?["error"],
           let message = error.objectValue?["message"]?.stringValue ?? error.stringValue {
            return String(message.prefix(500))
        }
        return nil
    }

    private static func executionFailure(_ status: JSONObject?) -> String? {
        let messages = status?["messages"]?.arrayValue ?? []
        for message in messages.reversed() {
            guard let event = message.arrayValue, let name = event.first?.stringValue else { continue }
            if name == "execution_interrupted" { return TakeExecution.StopReason.interrupted.rawValue }
            if name == "execution_error", let error = event.last?.objectValue {
                let node = error["node_id"]?.stringValue.map { " at node \($0)" } ?? ""
                let reason = error["exception_message"]?.stringValue ?? "Read the ComfyUI log for the cause."
                return "ComfyUI failed\(node). \(reason.prefix(500))"
            }
        }
        let state = status?["status_str"]?.stringValue
        if state == "error" { return "ComfyUI failed to render the take. Read the ComfyUI log for the cause." }
        if state == "interrupted" { return TakeExecution.StopReason.interrupted.rawValue }
        return nil
    }

    private static func isLocal(_ host: String) -> Bool {
        host == "localhost" || IPv4Address(host)?.rawValue.first == 127 || IPv6Address(host)?.isLoopback == true
    }

    private static func validPromptID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
                || byte == 45 || byte == 95
        }
    }

    static func isMovie(_ name: String) -> Bool {
        ["mp4", "mov"]
            .contains((name as NSString).pathExtension.lowercased())
    }

    private static func validOutputName(_ name: String, production: Bool) -> Bool {
        let media = ["mp4", "mov", "png", "webp", "jpg", "jpeg"]
        let extensions = production ? media + ["wav", "mp3", "flac", "json", "txt"] : media
        return !name.contains("/") && !name.contains("\\") && extensions
            .contains((name as NSString).pathExtension.lowercased())
    }

    private static func accepts(_ mime: String?, for name: String) -> Bool {
        guard let mime, mime != "application/octet-stream" else { return true }
        switch (name as NSString).pathExtension.lowercased() {
        case "json": return mime == "application/json" || mime == "text/plain"
        case "txt": return mime == "text/plain"
        case "wav", "mp3", "flac": return mime.hasPrefix("audio/")
        default: return mime.hasPrefix("video/") || mime.hasPrefix("image/")
        }
    }

    /// In particular, following a 307/308 could submit the graph again.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _: URLSession, task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }
}
