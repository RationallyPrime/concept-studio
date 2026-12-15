import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization
import Testing

final class LTXReadinessTestProtocol: URLProtocol {
    struct Reply: Sendable {
        let body: String
        var status = 200
    }

    private struct State: Sendable {
        var replies: [Reply] = []
        var paths: [String] = []
    }

    private static let state = Mutex(State())

    static func session(replies: [Reply]) -> URLSession {
        state.withLock { $0 = State(replies: replies, paths: []) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Self.self]
        return URLSession(configuration: configuration)
    }

    static func recordedPaths() -> [String] {
        state.withLock(\.paths)
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let reply = Self.state.withLock { state -> Reply in
            state.paths.append(url.path)
            return state.replies.isEmpty ? Reply(body: "{}", status: 200) : state.replies.removeFirst()
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

actor LTXOnlyRentalWire: HTTPTransport {
    static let ltxTemplateID = "ltxrender01"
    private(set) var requests: [URLRequest] = []
    private var name: String?
    private var status = "RUNNING"
    private var removed = false
    private var ltxSecret: String? = "{{ RUNPOD_SECRET_hf_token }}"
    private var lostCreateResponse = false

    func setLTXSecret(_ value: String?) {
        ltxSecret = value
    }

    func setLostCreateResponse(_ value: Bool) {
        lostCreateResponse = value
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        let path = request.url?.path
        switch (request.httpMethod, path) {
        case ("GET", "/v2/templates/\(Self.ltxTemplateID)"):
            let env = ltxSecret.map { #"{"CONCEPTSTUDIO_HF_TOKEN":"\#($0)"}"# } ?? "{}"
            return json("""
            {"name":"LTX-2.5 Render (concept-studio-render)","disk":500,"ports":["8188/http"],
             "env":\(env),
             "entrypoint":["/opt/render/start-render.sh"],
             "mounts":{"persistent":{"size":20,"path":"/outputs"}}}
            """)
        case ("GET", "/v2/templates/\(CockpitPodInventory.templateID)"):
            let env = ltxSecret.map {
                #"{"HF_TOKEN":"{{ RUNPOD_SECRET_hf_token }}","CONCEPTSTUDIO_HF_TOKEN":"\#($0)","H3_PROFILE":"render"}"#
            } ?? #"{"HF_TOKEN":"{{ RUNPOD_SECRET_hf_token }}","H3_PROFILE":"render"}"#
            return json("""
            {"name":"H3 Lab (boot-v2)","disk":500,"ports":["8188/http"],
             "env":\(env),
             "entrypoint":["/bin/bash","-lc"],
             "cmd":["curl -fsSL https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh -o /tmp/boot.sh && exec bash /tmp/boot.sh"],
             "mounts":{"persistent":{"size":20,"path":"/outputs"}}}
            """)
        case ("GET", "/v2/catalog/gpus"):
            return json("""
            {"gpus":[{"id":"\(CockpitPodInventory.compactGPU)","name":"RTX 5090","memory":32,"secure":true,
              "price":{"secure":1.39},"maxCount":{"secure":1},
              "dataCenters":[{"id":"EU-RO-1","availability":"HIGH"}]}]}
            """)
        case ("POST", "/v2/pods"):
            let rawBody = try #require(request.httpBody)
            let body = try JSONValue(parsing: rawBody).objectValue
            name = body?["name"]?.stringValue
            status = "RUNNING"
            removed = false
            if lostCreateResponse { throw URLError(.networkConnectionLost) }
            return json(podJSON(), status: 201)
        case ("GET", "/v2/pods"):
            return json(removed
                ? #"{"pods":[],"pagination":{"hasNextPage":false}}"#
                : #"{"pods":[\#(podJSON())],"pagination":{"hasNextPage":false}}"#)
        case ("GET", "/v2/pods/ltxpod123"):
            return removed ? HTTPResponse(status: 404) : json(podJSON())
        case ("PATCH", "/v2/pods/ltxpod123"):
            let patchRaw = try #require(request.httpBody)
            var doc = try #require(JSONValue(parsing: patchRaw).objectValue)
            doc["id"] = .string("ltxpod123")
            doc["status"] = .string(status)
            return json(JSONValue.object(doc).pythonDumps())
        case ("POST", "/v2/pods/ltxpod123/action"):
            let actionRaw = try #require(request.httpBody)
            let body = try JSONValue(parsing: actionRaw).objectValue
            status = body?["action"]?.stringValue == "stop" ? "EXITED" : "RUNNING"
            return json(podJSON())
        case ("DELETE", "/v2/pods/ltxpod123"):
            removed = true
            return HTTPResponse(status: 204)
        default:
            Issue.record("Unexpected \(request.httpMethod ?? "") \(path ?? "")")
            return HTTPResponse(status: 500)
        }
    }

    private func podJSON() -> String {
        let podName = name ?? "ConceptStudioCockpit-ltx"
        return """
        {"id":"ltxpod123","name":"\(podName)","status":"\(status)","cost":1.39,
         "gpu":{"id":"\(CockpitPodInventory.compactGPU)","count":1}}
        """
    }

    private func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(text.utf8))
    }
}
