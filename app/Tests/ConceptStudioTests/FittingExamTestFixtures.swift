import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization

/// Wraps `CockpitRentalWire` to also acknowledge `PUT /watchdog` job budget approvals during
/// managed H3 fitting-exam render tests.
actor FittingExamRentalWire: HTTPTransport {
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
            let nowMs = Int(Date().timeIntervalSince1970 * 1000)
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
    struct State {
        var uploadedImages: [String] = []
        var submittedGraphs: [JSONObject] = []
        var expectedLoRA: String
        var outputFiles: [Data]
        var failOnSubmitIndex: Int?
        var completedPrompts: [String: Data] = [:]
    }

    let state: Mutex<State>
    private static let active = Mutex<FittingExamMockComfy?>(nil)

    init(expectedLoRA: String, outputFiles: [Data], failOnSubmitIndex: Int? = nil) {
        state = Mutex(State(expectedLoRA: expectedLoRA, outputFiles: outputFiles, failOnSubmitIndex: failOnSubmitIndex))
    }

    func makeSession() -> URLSession {
        Self.active.withLock { $0 = self }
        let config = URLSessionConfiguration.ephemeral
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
            guard let mock = FittingExamMockComfy.active.withLock({ $0 }), let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let (status, data) = mock.handle(path: url.path, query: url.query, body: requestBody(request))
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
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

    private func handle(path: String, query: String?, body: Data) -> (Int, Data) {
        if path == "/upload/image" {
            let text = String(data: body, encoding: .isoLatin1) ?? ""
            let name = text.firstMatch(of: /filename="([^"]+)"/).map { String($0.output.1) } ?? "upload.png"
            state.withLock { $0.uploadedImages.append(name) }
            return (200, Data(#"{"name":"\#(name)","subfolder":"","type":"input"}"#.utf8))
        }
        if path == "/object_info" { return (200, Data(#"{"MMH3References":{"input":{"required":{}}}}"#.utf8)) }
        if path == "/models/loras" {
            let lora = state.withLock { $0.expectedLoRA }
            return (200, Data("[\"\(lora)\"]".utf8))
        }
        if path == "/prompt" {
            return state.withLock { s in
                let index = s.submittedGraphs.count
                if let failIndex = s.failOnSubmitIndex, index == failIndex {
                    return (400, Data(#"{"error":{"message":"Simulated GPU failure on second take"}}"#.utf8))
                }
                if let parsed = try? JSONValue(parsing: body).objectValue?["prompt"]?.objectValue {
                    s.submittedGraphs.append(parsed)
                }
                let id = "prompt-\(index + 1)"
                s.completedPrompts[id] = index < s.outputFiles.count ? s.outputFiles[index] : Data()
                return (200, Data(#"{"prompt_id":"\#(id)"}"#.utf8))
            }
        }
        if path.hasPrefix("/history/") {
            let id = String(path.dropFirst("/history/".count))
            let reply = """
            {"\(id)":{"status":{"completed":true,"messages":[["execution_success",{"timestamp":2000}]]},
             "outputs":{"71":{"images":[{"filename":"\(id).png","subfolder":"","type":"output"}]}}}}
            """
            return (200, Data(reply.utf8))
        }
        if path == "/view", let query {
            let filename = query.firstMatch(of: /filename=([^&]+)/).map { String($0.output.1) } ?? ""
            let id = filename.replacingOccurrences(of: ".png", with: "")
            return (200, state.withLock { $0.completedPrompts[id] ?? Data() })
        }
        return (404, Data())
    }
}
