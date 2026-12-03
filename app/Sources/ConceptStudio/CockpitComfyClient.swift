import ConceptCore
import Foundation
import Network

struct CockpitComfyMovie: Sendable, Equatable {
    let filename: String
    let subfolder: String
    let type: String
}

enum CockpitComfyHistory: Sendable, Equatable {
    case pending
    case failed(String)
    case completed(CockpitComfyMovie)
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

    func submit(graph: JSONObject) async throws -> String {
        var request = request(to: baseURL.appendingPathComponent("prompt"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = JSONValue.object(["prompt": .object(graph)]).pythonDumpsData()
        let response = try await json(request, action: Self.queueAction)
        // ComfyUI can accept a valid output even when its reply lists errors for another output.
        if let id = response["prompt_id"]?.stringValue, Self.validPromptID(id) { return id }
        if let error = Self.validationError(response) {
            throw StudioError.message("ComfyUI could not \(Self.queueAction). \(error)")
        }
        throw StudioError.message("ComfyUI did not return a prompt ID. Check its queue before sending this take again.")
    }

    func history(promptID: String) async throws -> CockpitComfyHistory {
        guard Self.validPromptID(promptID) else { throw StudioError.message("The ComfyUI prompt ID is invalid.") }
        let url = baseURL.appendingPathComponent("history").appendingPathComponent(promptID)
        let response = try await json(request(to: url), action: "read take history")
        if let error = Self.validationError(response) { throw StudioError.message("ComfyUI history failed. \(error)") }
        guard let entry = response[promptID] else { return .pending }
        guard let record = entry.objectValue else {
            throw StudioError.message("ComfyUI returned an unreadable take history entry.")
        }

        let status = record["status"]?.objectValue
        if let failure = Self.executionFailure(status) { return .failed(failure) }
        if status?["completed"]?.boolValue == false { return .pending }
        let node = H3CockpitGraph.assemblyNodeID
        let assembly = record["outputs"]?.objectValue?[node]?.objectValue
        // MMH3AssembleScene returns its primary movie first, followed by any comparison movie.
        if let file = assembly?["images"]?.arrayValue?.first?.objectValue,
           let name = file["filename"]?.stringValue,
           let folder = file["subfolder"]?.stringValue,
           file["type"]?.stringValue == "output",
           Self.validMovieName(name) {
            return .completed(CockpitComfyMovie(filename: name, subfolder: folder, type: "output"))
        }
        return .failed("ComfyUI finished without an assembled movie from Cockpit node \(node). "
            + "Check the assembly node and its saved outputs.")
    }

    func download(_ movie: CockpitComfyMovie, to destination: URL) async throws {
        guard destination.isFileURL, movie.type == "output", Self.validMovieName(movie.filename),
              var components = URLComponents(
                  url: baseURL.appendingPathComponent("view"), resolvingAgainstBaseURL: false
              ) else { throw StudioError.message("The assembled movie or its save location is invalid.") }
        components.queryItems = [
            URLQueryItem(name: "filename", value: movie.filename),
            URLQueryItem(name: "subfolder", value: movie.subfolder),
            URLQueryItem(name: "type", value: movie.type),
        ]
        // ComfyUI decodes its query as form data, where an unescaped plus becomes a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw StudioError.message("The assembled movie URL is invalid.") }
        let (temporary, response) = try await transfer(action: "download the assembled movie") {
            try await session.download(for: request(to: url, timeout: 600), delegate: NoRedirect())
        }
        let files = FileManager.default
        defer { try? files.removeItem(at: temporary) }
        try Task.checkCancellation()
        try Self.check(response, action: "download the assembled movie")
        let mime = response.mimeType
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, mime == nil || mime == "application/octet-stream" || mime?.hasPrefix("video/") == true else {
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
            if name == "execution_interrupted" { return "ComfyUI interrupted the take." }
            if name == "execution_error", let error = event.last?.objectValue {
                let node = error["node_id"]?.stringValue.map { " at node \($0)" } ?? ""
                let reason = error["exception_message"]?.stringValue ?? "Read the ComfyUI log for the cause."
                return "ComfyUI failed\(node). \(reason.prefix(500))"
            }
        }
        let state = status?["status_str"]?.stringValue
        if state == "error" { return "ComfyUI failed to render the take. Read the ComfyUI log for the cause." }
        if state == "interrupted" { return "ComfyUI interrupted the take." }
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

    private static func validMovieName(_ name: String) -> Bool {
        !name.contains("/") && !name.contains("\\") &&
            ["mp4", "mov"].contains((name as NSString).pathExtension.lowercased())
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
