import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization
import Testing

class CockpitComfyTestProtocol: URLProtocol {
    struct Reply {
        let status: Int
        let headers: [String: String]
        let body: Data
        var failure: URLError.Code?

        init(_ json: String, status: Int = 200) {
            self.init(status: status, headers: ["Content-Type": "application/json"], body: Data(json.utf8))
        }

        init(status: Int, headers: [String: String], body: Data = Data()) {
            self.status = status
            self.headers = headers
            self.body = body
        }

        init(failure: URLError.Code) {
            self.init(status: 0, headers: [:])
            self.failure = failure
        }
    }

    struct Script {
        var requests: [URLRequest] = []
        var replies: [Reply] = []
    }

    static let script = Mutex(Script())

    static func session(replies: [Reply]) -> URLSession {
        script.withLock { $0 = Script(replies: replies) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        var captured = request
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            let size = 4096
            var bytes = [UInt8](repeating: 0, count: size)
            var body = Data()
            while case let count = stream.read(&bytes, maxLength: size), count > 0 {
                body.append(contentsOf: bytes.prefix(count))
            }
            captured.httpBody = body
        }
        let reply: Reply? = Self.script.withLock {
            $0.requests.append(captured)
            return $0.replies.isEmpty ? nil : $0.replies.removeFirst()
        }
        if let failure = reply?.failure {
            client.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        guard let reply, let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers
        ) else {
            client.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: reply.body)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("ComfyUI Cockpit client", .serialized)
struct CockpitComfyClientTests {
    private let proxy = "https://gpu.invalid/reverse/comfy/"
    private let movie = CockpitComfyMovie(
        filename: "take + final & cut.mp4", subfolder: "production/Scene+ A", type: "output"
    )

    @Test func acceptsCredentialFreeHTTPSAndLoopbackHTTP() throws {
        for address in [proxy, "http://localhost:8188", "http://127.0.0.2:8188/comfy", "http://[::1]:8188"] {
            _ = try CockpitComfyClient(baseURL: #require(URL(string: address)))
        }
        for address in [
            "http://gpu.invalid", "file:///tmp/comfy", "https://user:secret@gpu.invalid",
            "https://gpu.invalid/?token=test", "https://gpu.invalid/#secret",
        ] {
            let url = try #require(URL(string: address))
            #expect(throws: (any Error).self) { try CockpitComfyClient(baseURL: url) }
        }
    }

    @Test func submitsOnceAndSelectsThePrimaryAssembledMovie() async throws {
        let accepted = """
        {"prompt_id":"job-1","number":3,"node_errors":{"203":{"errors":[{"message":"Preview is unavailable"}]}}}
        """
        let finished = """
        {"job-1":{"status":{"status_str":"success","completed":true},"outputs":{
          "203":{"images":[{"filename":"first.mp4","subfolder":"","type":"output"}]},
          "86":{"images":[
            {"filename":"\(movie.filename)","subfolder":"\(movie.subfolder)","type":"output"},
            {"filename":"compare.mp4","subfolder":"","type":"output"}]}}}}
        """
        let running = #"{"queue_running":[[3,"job-1",{},{},["86"]]],"queue_pending":[]}"#
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(accepted), .init("{}"), .init(running), .init(finished),
        ])
        defer { session.invalidateAndCancel() }
        let client = try CockpitComfyClient(baseURL: #require(URL(string: proxy)), session: session)
        let graph: JSONObject = ["86": .object(["class_type": .string("MMH3AssembleScene"), "inputs": .object([:])])]
        let submission = try await client.submit(graph: graph)
        let id = submission.id
        #expect(submission.warning?.contains("Preview is unavailable") == true)
        #expect(id == "job-1")
        #expect(try await client.history(promptID: id) == .pending)
        #expect(try await client.history(promptID: id) == .completed(movie))
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(requests.map(\.httpMethod) == ["POST", "GET", "GET", "GET"])
        #expect(requests.compactMap { $0.url?.path() }
            == [
                "/reverse/comfy/prompt",
                "/reverse/comfy/history/job-1",
                "/reverse/comfy/queue",
                "/reverse/comfy/history/job-1",
            ])
        let post = try #require(requests.first)
        let body = try #require(post.httpBody)
        #expect(try JSONValue(parsing: body) == .object(["prompt": .object(graph)]))
        #expect(!post.httpShouldHandleCookies)
        #expect(post.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(!((post.value(forHTTPHeaderField: "User-Agent") ?? "").isEmpty))
    }

    @Test func followsNeitherRedirectsNorAnotherSubmissionAfterAnHTTPError() async throws {
        let redirect = CockpitComfyTestProtocol.Reply(
            status: 307, headers: ["Location": "https://second.invalid/prompt"]
        )
        let session = CockpitComfyTestProtocol.session(replies: [redirect])
        defer { session.invalidateAndCancel() }
        let client = try CockpitComfyClient(baseURL: #require(URL(string: proxy)), session: session)
        do {
            _ = try await client.submit(graph: [:])
            Issue.record("ComfyUI unexpectedly accepted a redirected submission")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 307"))
        }
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(requests.count == 1)
    }

    @Test func historyReportsExecutionFailureAndMissingAssembly() async throws {
        let failed = """
        {"job-1":{"status":{"status_str":"error","completed":false,"messages":[
          ["execution_error",{"node_id":"86","exception_message":"Missing an enhanced take"}]
        ]}}}
        """
        let missing = """
        {"job-1":{"status":{"status_str":"success","completed":true},"outputs":{
          "203":{"images":[{"filename":"wrong.mp4","subfolder":"","type":"output"}]}}}}
        """
        let session = CockpitComfyTestProtocol.session(replies: [.init(failed), .init(missing)])
        defer { session.invalidateAndCancel() }
        let client = try CockpitComfyClient(baseURL: #require(URL(string: proxy)), session: session)
        #expect(try await client.history(promptID: "job-1") == .failed(
            "ComfyUI failed at node 86. Missing an enhanced take"
        ))
        guard case let .failed(message) = try await client.history(promptID: "job-1") else {
            Issue.record("The movie from another node was mistaken for an assembly")
            return
        }
        #expect(message.contains("node 86"))
    }

    @Test func surfacesTheServerValidationMessage() async throws {
        let rejected = """
        {"error":{"message":"Prompt outputs failed validation"},"node_errors":{"86":{"errors":[
          {"message":"Required input is missing","details":"run"}
        ]}}}
        """
        let session = CockpitComfyTestProtocol.session(replies: [.init(rejected, status: 400)])
        defer { session.invalidateAndCancel() }
        let client = try CockpitComfyClient(baseURL: #require(URL(string: proxy)), session: session)
        do {
            _ = try await client.submit(graph: [:])
            Issue.record("ComfyUI unexpectedly accepted an invalid graph")
        } catch {
            #expect(error.localizedDescription.contains("HTTP 400"))
            #expect(error.localizedDescription.contains("Node 86 · Required input is missing run"))
        }
    }

    @Test func streamsToDiskAndKeepsAnExistingDestinationOnFailure() async throws {
        let bytes = Data([1, 2, 3, 4])
        let reply = CockpitComfyTestProtocol.Reply(status: 200, headers: ["Content-Type": "video/mp4"], body: bytes)
        let html = CockpitComfyTestProtocol.Reply(status: 200, headers: ["Content-Type": "text/html"], body: bytes)
        let session = CockpitComfyTestProtocol.session(replies: [
            reply,
            reply,
            html,
            .init(#"{"error":"missing movie"}"#),
        ])
        defer { session.invalidateAndCancel() }
        let client = try CockpitComfyClient(baseURL: #require(URL(string: proxy)), session: session)
        let directory = temporaryTestDirectory("comfy-client")
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("saved take.mp4")
        try await client.download(movie, to: destination)
        #expect(try Data(contentsOf: destination) == bytes)
        await #expect(throws: (any Error).self) { try await client.download(movie, to: destination) }
        #expect(try Data(contentsOf: destination) == bytes)
        await #expect(throws: (any Error).self) {
            try await client.download(movie, to: directory.appendingPathComponent("invalid.mp4"))
        }
        await #expect(throws: StudioError.self) {
            try await client.download(movie, to: directory.appendingPathComponent("error.mp4"))
        }
        #expect(try files.contentsOfDirectory(atPath: directory.path()) == ["saved take.mp4"])

        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        let url = try #require(requests.first?.url)
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.path() == "/reverse/comfy/view")
        #expect(url.absoluteString.contains("%2B"))
        #expect(query == [
            URLQueryItem(name: "filename", value: movie.filename),
            URLQueryItem(name: "subfolder", value: movie.subfolder),
            URLQueryItem(name: "type", value: "output"),
        ])
    }
}
