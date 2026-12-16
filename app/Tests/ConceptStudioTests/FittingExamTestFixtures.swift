import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization

/// Wraps `CockpitRentalWire` to also acknowledge `PUT /watchdog` job budget approvals during
/// managed H3 fitting-exam render tests.
actor FittingExamRentalWire: HTTPTransport {
    // The simulated rental and its watchdog share an instant, independent of time in the test runner.
    let now = Date()
    let inner = CockpitRentalWire()
    private(set) var watchdogApprovals: [JSONObject] = []
    private var policy: CockpitPodProtection?

    func setPolicy(_ updated: CockpitPodProtection?) {
        policy = updated
    }

    var requests: [URLRequest] {
        get async { await inner.requests }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        if request.httpMethod == "PUT", request.url?.path == "/watchdog",
           let data = request.httpBody,
           let body = try? JSONValue(parsing: data).objectValue {
            watchdogApprovals.append(body)
            let podID = body["pod_id"]?.stringValue ?? "exact123"
            let startsAt = body["starts_at_ms"]?.intValue ?? Int(policy?.startsAtMilliseconds ?? 0)
            let runBudgetID = body["run_budget_id"]?.stringValue ?? ""
            let stopAt = body["run_stop_at_usd"]?.doubleValue ?? policy?.spendingLimitUSD ?? 20
            let rentalCap = policy?.spendingLimitUSD ?? stopAt
            let rate = policy?.hourlyRateUSD ?? 1.5
            let idle = policy?.idleMinutes ?? 15
            let spent = policy?.minimumSpentUSD ?? 0
            let nowMs = Int(now.timeIntervalSince1970 * 1000)
            let reply: JSONObject = [
                "pod_id": .string(podID),
                "starts_at_ms": .int(startsAt),
                "observed_at_ms": .int(nowMs),
                "state": .string("armed"),
                "spent_usd": .double(spent),
                "spending_limit_usd": .double(rentalCap),
                "hourly_rate_usd": .double(rate),
                "idle_minutes": .int(idle),
                "watchdog": .object([
                    "armed": .bool(true),
                    "state": .string("armed"),
                    "pod_id": .string(podID),
                    "can_self_stop_pod": .bool(true),
                    "budget_usd": .double(stopAt),
                    "rental_budget_usd": .double(rentalCap),
                    "run_stop_at_usd": .double(stopAt),
                    "run_budget_id": .string(runBudgetID),
                    "keep_running_when_idle": .bool(policy?.keepsRunningWhenIdle ?? false),
                ]),
            ]
            return HTTPResponse(status: 200, body: JSONValue.object(reply).pythonDumpsData())
        }
        return try await inner.send(request)
    }
}

final class FittingExamMockComfy: Sendable {
    struct SubmittedRecord {
        let promptID: String
        let clientID: String
    }

    struct State {
        var uploadedImages: [String] = []
        var submittedGraphs: [JSONObject] = []
        var submittedRecords: [SubmittedRecord] = []
        var expectedLoRA: String
        var outputFiles: [Data]
        var failOnSubmitIndex: Int?
        var dropReplyOnSubmitIndex: Int?
        var blockRecoveryQueries = false
        var failDownloadOnPromptID: String?
        var completedPrompts: [String: Data] = [:]
    }

    let state: Mutex<State>
    let id = UUID().uuidString
    private static let registry = Mutex<[String: FittingExamMockComfy]>([:])

    init(
        expectedLoRA: String,
        outputFiles: [Data],
        failOnSubmitIndex: Int? = nil,
        dropReplyOnSubmitIndex: Int? = nil,
        blockRecoveryQueries: Bool = false,
        failDownloadOnPromptID: String? = nil
    ) {
        state = Mutex(State(
            expectedLoRA: expectedLoRA,
            outputFiles: outputFiles,
            failOnSubmitIndex: failOnSubmitIndex,
            dropReplyOnSubmitIndex: dropReplyOnSubmitIndex,
            blockRecoveryQueries: blockRecoveryQueries,
            failDownloadOnPromptID: failDownloadOnPromptID
        ))
    }

    deinit {
        let key = id
        Self.registry.withLock { _ = $0.removeValue(forKey: key) }
    }

    func makeSession() -> URLSession {
        Self.registry.withLock { $0[id] = self }
        let config = URLSessionConfiguration.ephemeral
        config.httpAdditionalHeaders = ["X-Fitting-Mock-ID": id]
        config.protocolClasses = [ProtocolHandler.self]
        return URLSession(configuration: config)
    }

    private final class ProtocolHandler: URLProtocol {
        override static func canInit(with _: URLRequest) -> Bool {
            true
        }

        override static func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func stopLoading() {}

        override func startLoading() {
            let mockID = request.value(forHTTPHeaderField: "X-Fitting-Mock-ID") ?? ""
            guard let mock = FittingExamMockComfy.registry.withLock({ $0[mockID] }), let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            switch mock.handle(path: url.path, query: url.query, body: requestBody(request)) {
            case let .error(code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case let .reply(status, data):
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        private func requestBody(_ req: URLRequest) -> Data {
            if let data = req.httpBody { return data }
            guard let stream = req.httpBodyStream else { return Data() }
            stream.open(); defer { stream.close() }
            var out = Data(), buf = [UInt8](repeating: 0, count: 65536)
            while stream.hasBytesAvailable {
                let count = stream.read(&buf, maxLength: buf.count)
                if count > 0 { out.append(buf, count: count) } else { break }
            }
            return out
        }
    }

    private enum Outcome {
        case reply(Int, Data)
        case error(URLError.Code)
    }

    private func handle(path: String, query: String?, body: Data) -> Outcome {
        if path == "/upload/image" {
            let text = String(data: body, encoding: .isoLatin1) ?? ""
            let name = text.firstMatch(of: /filename="([^"]+)"/).map { String($0.output.1) } ?? "upload.png"
            state.withLock { $0.uploadedImages.append(name) }
            return .reply(200, Data(#"{"name":"\#(name)","subfolder":"","type":"input"}"#.utf8))
        }
        if path == "/object_info" { return .reply(200, Data(#"{"MMH3References":{"input":{"required":{}}}}"#.utf8)) }
        if path == "/models/loras" {
            let lora = state.withLock { $0.expectedLoRA }
            return .reply(200, Data("[\"\(lora)\"]".utf8))
        }
        if path == "/queue" {
            return state.withLock { s in
                if s.blockRecoveryQueries { return .error(.networkConnectionLost) }
                return .reply(200, Data(#"{"queue_running":[],"queue_pending":[]}"#.utf8))
            }
        }
        if path == "/history" {
            return state.withLock { s in
                if s.blockRecoveryQueries { return .error(.networkConnectionLost) }
                var entries: JSONObject = [:]
                for (index, record) in s.submittedRecords.enumerated() {
                    entries[record.promptID] = .object([
                        "prompt": .array([
                            .int(index), .string(record.promptID), .object([:]),
                            .object(["client_id": .string(record.clientID)]), .array([]),
                        ]),
                    ])
                }
                return .reply(200, JSONValue.object(entries).pythonDumpsData())
            }
        }
        if path == "/prompt" {
            return state.withLock { s in
                let index = s.submittedGraphs.count
                if let failIndex = s.failOnSubmitIndex, index == failIndex {
                    return .reply(400, Data(#"{"error":{"message":"Simulated GPU rejection on second take"}}"#.utf8))
                }
                let parsedBody = try? JSONValue(parsing: body).objectValue
                if let parsed = parsedBody?["prompt"]?.objectValue {
                    s.submittedGraphs.append(parsed)
                }
                let clientID = parsedBody?["client_id"]?.stringValue ?? ""
                let id = "prompt-\(index + 1)"
                s.submittedRecords.append(SubmittedRecord(promptID: id, clientID: clientID))
                s.completedPrompts[id] = index < s.outputFiles.count ? s.outputFiles[index] : Data()
                if let dropIndex = s.dropReplyOnSubmitIndex, index == dropIndex {
                    return .error(.networkConnectionLost)
                }
                return .reply(200, Data(#"{"prompt_id":"\#(id)"}"#.utf8))
            }
        }
        if path.hasPrefix("/history/") {
            let id = String(path.dropFirst("/history/".count))
            let reply = """
            {"\(id)":{"status":{"completed":true,"messages":[["execution_success",{"timestamp":2000}]]},
             "outputs":{"71":{"images":[{"filename":"\(id).png","subfolder":"","type":"output"}]}}}}
            """
            return .reply(200, Data(reply.utf8))
        }
        if path == "/view", let query {
            let filename = query.firstMatch(of: /filename=([^&]+)/).map { String($0.output.1) } ?? ""
            let id = filename.replacingOccurrences(of: ".png", with: "")
            return state.withLock { s in
                if s.failDownloadOnPromptID == id { return .error(.networkConnectionLost) }
                return .reply(200, s.completedPrompts[id] ?? Data())
            }
        }
        return .reply(404, Data())
    }
}
