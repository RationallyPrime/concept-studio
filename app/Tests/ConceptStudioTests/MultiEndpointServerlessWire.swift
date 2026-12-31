import ConceptCore
@testable import ConceptStudio
import Foundation

/// Multi-endpoint RunPod wire that records which endpoint each status/cancel/run request hit.
actor MultiEndpointServerlessWire: HTTPTransport {
    private(set) var runPaths: [String] = []
    private(set) var statusPaths: [String] = []
    private(set) var cancelPaths: [String] = []
    private var statusByEndpoint: [String: (state: String, executionTime: Int?)] = [:]
    private var holdStreams = false
    private var streamEntered: AsyncStream<Void>.Continuation?
    private var uploaded = false
    private(set) var committedPaths: [String] = []
    private let digest = String(repeating: "a", count: 64)

    func finishEncoder(receiptSent: Bool) {
        holdStreams = false
        uploaded = !receiptSent
        setStatus("COMPLETED", executionTime: 18000, forEndpoint: "ep-h3-encoder")
    }

    func setStatus(_ state: String, executionTime: Int? = nil, forEndpoint endpointID: String) {
        statusByEndpoint[endpointID] = (state, executionTime)
    }

    func holdStream(notifying continuation: AsyncStream<Void>.Continuation, afterReceipt: Bool) {
        holdStreams = true
        uploaded = afterReceipt
        streamEntered = continuation
    }

    private var runCounter = 0

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let method = request.httpMethod ?? "GET"
        let host = request.url?.host ?? ""
        let path = request.url?.path ?? ""
        if host == "huggingface.co" {
            if path.hasSuffix("/commit/main"), let body = request.httpBody {
                let lines = body.split(separator: 10)
                guard lines.count == 2 else { throw CancellationError() }
                let item = try JSONValue(parsing: Data(lines[1])).objectValue?["value"]?.objectValue
                guard let file = item?["path"]?.stringValue, item?["oid"] == .string(digest),
                      item?["size"] == .int(128) else { throw CancellationError() }
                committedPaths.append(file)
                let reply = #"{"commitOid":"0123456789abcdef0123456789abcdef01234567","commitUrl":"https://example.invalid"}"#
                return HTTPResponse(status: 200, body: Data(reply.utf8))
            }
            return handleHuggingFace(method: method, path: path)
        }
        if let response = handleRunPodControl(method: method, path: path) { return response }
        return try await handleRunPodQueue(method: method, path: path)
    }

    private func handleHuggingFace(method: String, path: String) -> HTTPResponse {
        if method == "GET", path.hasSuffix("/xet-write-token/main") {
            return HTTPResponse(
                status: 200,
                headers: [
                    "x-xet-cas-url": "https://cas-server.xethub.hf.co",
                    "x-xet-access-token": "xet-ticket-1",
                    "x-xet-token-expiration": "\(Int(Date().timeIntervalSince1970) + 3600)",
                ],
                body: Data("{}".utf8)
            )
        }
        if method == "GET", path.contains("/revision/") {
            return HTTPResponse(
                status: 200,
                body: Data(#"{"sha":"0123456789abcdef0123456789abcdef01234567"}"#.utf8)
            )
        }
        if method == "POST", path.contains("/paths-info/") {
            if let file = committedPaths.last {
                let rows: JSONValue = .array([.object([
                    "type": .string("file"), "path": .string(file), "oid": .string("blob"),
                    "lfs": .object(["oid": .string(digest), "size": .int(128)]),
                ])])
                return HTTPResponse(status: 200, body: rows.pythonDumpsData())
            }
            return HTTPResponse(status: 200, body: Data("[]".utf8))
        }
        if method == "GET", path.hasPrefix("/api/datasets/") {
            return HTTPResponse(
                status: 200,
                body: Data(#"{"private":true,"sha":"0123456789abcdef0123456789abcdef01234567"}"#.utf8)
            )
        }
        if method == "HEAD" { return HTTPResponse(status: 404, body: Data()) }
        if method == "POST", path.contains("/preupload/") {
            return HTTPResponse(
                status: 200,
                body: Data(#"{"files":[{"path":"c.bin","uploadMode":"lfs","shouldIgnore":false}]}"#.utf8)
            )
        }
        if method == "POST", path.contains("/info/lfs/objects/batch") {
            let body = #"{"objects":[{"oid":"abc","size":1,"actions":{"upload":"#
                + #"{"href":"https://example.invalid/upload"}}}]}"#
            return HTTPResponse(status: 200, body: Data(body.utf8))
        }
        return HTTPResponse(status: 200, body: Data("{}".utf8))
    }

    private func handleRunPodControl(method: String, path: String) -> HTTPResponse? {
        if path.hasSuffix("/catalog/gpus") {
            let body = #"""
            {"gpus":[
                {"id":"rtx4090","pool":"ADA_24","price":{"serverless":1.34}},
                {"id":"rtx5090","pool":"ADA_32_PRO","price":{"serverless":1.89}}
            ]}
            """#
            return HTTPResponse(status: 200, body: Data(body.utf8))
        }
        if method == "POST", path.hasSuffix("/graphql") {
            func row(_ id: String, _ templateID: String, _ route: ServerlessRenderRoute) -> JSONValue {
                let image = (try? route.image()) ?? "img-\(id)"
                return .object([
                    "id": .string(id), "name": .string(route.name), "templateId": .string(templateID),
                    "modelReferences": .array([.string(route.reference)]),
                    "template": .object([
                        "id": .string(templateID), "isPublic": .bool(false), "imageName": .string(image),
                    ]),
                ])
            }
            let endpoints = [row("ep-h3-encoder", "tpl-enc", .h3Encoder), row("ep-h3-renderer", "tpl-ren", .h3Renderer)]
            let body: JSONValue = .object(["data": .object(["myself": .object(["endpoints": .array(endpoints)])])])
            return HTTPResponse(status: 200, body: body.pythonDumpsData())
        }
        if method == "GET", path.hasSuffix("/serverless/ep-h3-encoder")
            || path.hasSuffix("/serverless/ep-h3-renderer") {
            let route: ServerlessRenderRoute = path.hasSuffix("ep-h3-encoder") ? .h3Encoder : .h3Renderer
            let img = (try? route.image()) ?? "img"
            let config: JSONValue = .object([
                "image": .string(img),
                "env": .object(route.environment(readsHub: true)),
                "timeout": .int(Int(route.timeout * 1000)),
                "gpu": .object(["count": .int(1), "pools": .array([.string(route.pool)])]),
                "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
                "dataCenterIds": .array(NativeH3Shot.locations.map(JSONValue.string)),
            ])
            return HTTPResponse(status: 200, body: config.pythonDumpsData())
        }
        return nil
    }

    private func handleRunPodQueue(method: String, path: String) async throws -> HTTPResponse {
        if method == "POST", path.hasSuffix("/run") {
            runPaths.append(path)
            runCounter += 1
            return HTTPResponse(status: 200, body: Data(#"{"id":"rp-run-\#(runCounter)"}"#.utf8))
        }
        if method == "POST", path.contains("/cancel/") {
            cancelPaths.append(path)
            return HTTPResponse(status: 200, body: Data(#"{"status":"CANCELLED"}"#.utf8))
        }
        if method == "GET", path.contains("/stream/") {
            if uploaded {
                uploaded = false
                let receipt: JSONObject = [
                    "sha256": .string(digest), "size": .int(128), "path": .string("conditioning.safetensors"),
                ]
                let response: JSONValue = .object([
                    "status": .string(holdStreams ? "IN_PROGRESS" : "COMPLETED"),
                    "stream": .array([.object(["output": .object(["uploaded": .object(receipt)])])]),
                ])
                return HTTPResponse(status: 200, body: response.pythonDumpsData())
            }
            if holdStreams {
                let held = AsyncStream<Void>.makeStream()
                streamEntered?.yield(())
                var events = held.stream.makeAsyncIterator()
                _ = await events.next()
                try Task.checkCancellation()
            }
            return HTTPResponse(status: 200, body: Data(#"{"status":"COMPLETED","stream":[]}"#.utf8))
        }
        if method == "GET", path.contains("/status/") {
            statusPaths.append(path)
            let parts = path.split(separator: "/").map(String.init)
            let endpointID = parts.count >= 3 ? parts[1] : ""
            let reply = statusByEndpoint[endpointID] ?? ("IN_PROGRESS", nil)
            var payload: JSONObject = ["status": .string(reply.state)]
            if let executionTime = reply.executionTime { payload["executionTime"] = .int(executionTime) }
            return HTTPResponse(status: 200, body: JSONValue.object(payload).pythonDumpsData())
        }
        return HTTPResponse(status: 200, body: Data("{}".utf8))
    }
}
