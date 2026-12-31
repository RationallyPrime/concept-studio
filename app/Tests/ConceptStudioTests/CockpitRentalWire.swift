import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

actor CockpitRentalWire: HTTPTransport {
    private var stagedPacks = Set<String>()
    static let proGPU = "NVIDIA RTX PRO 6000 Blackwell Server Edition"
    static let emptyPage = #"{"pods":[],"pagination":{"hasNextPage":false}}"#
    private(set) var requests: [URLRequest] = []
    private var name: String?
    private var status = "RUNNING"
    var startedAt: String?
    func reportStart(_ date: Date) {
        startedAt = date.ISO8601Format()
    }

    private(set) var stopAt: JSONValue = .null
    func dropStopTime() {
        stopAt = .null
    }

    private var lostCreateResponse = false
    private var removed = false
    private var price = 1.39
    private var actualRate = 1.39
    private var podPages: [String] = []
    private var podsStatus = 200
    private var podListError: URLError.Code?
    private var stopStatus = 200
    private var startRefusal: String?
    private var lostStartResponse = false
    private var holdStatus = false
    private var statusStarted: CheckedContinuation<Void, Never>?
    private var statusRelease: CheckedContinuation<Void, Never>?

    private var takeInputChunk: (@Sendable () async -> Void)?

    func onTakeInputChunk(_ handler: @escaping @Sendable () async -> Void) {
        takeInputChunk = handler
    }

    func loseCreateResponse() {
        lostCreateResponse = true
    }

    func updatePrice(_ updated: Double) {
        price = updated
    }

    func updateActualRate(_ updated: Double) {
        actualRate = updated
    }

    func setPodPages(_ pages: [String]) {
        podPages = pages
    }

    func setPodListStatus(_ updated: Int) {
        podsStatus = updated
    }

    func setPodListError(_ error: URLError.Code?) {
        podListError = error
    }

    func matchingPodPage() -> String {
        """
        {"pods":[{"name":"unrelated-cpu"},\(pod)],"pagination":{"hasNextPage":false}}
        """
    }

    /// RunPod's answer when a stopped pod's host machine has no GPU free.
    func refuseStartsForFullHost() {
        startRefusal = #"{"error":"There are not enough free GPUs on the host machine to start this pod."}"#
    }

    /// The start reply never arrives, and the pod still reads back as its old stopped row.
    func loseStartResponse() {
        lostStartResponse = true
    }

    func removeOutsideTheApp() {
        removed = true
    }

    func setStopStatus(_ updated: Int) {
        stopStatus = updated
    }

    func holdNextStatusRead() {
        holdStatus = true
    }

    func waitForHeldStatusRead() async {
        if statusRelease == nil { await withCheckedContinuation { statusStarted = $0 } }
    }

    func releaseStatusRead() {
        statusRelease?.resume()
        statusRelease = nil
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        let path = request.url?.path
        switch (request.httpMethod, path) {
        case ("PUT", "/take-input"):
            await takeInputChunk?()
            return try stagedModel(request)
        case ("GET", "/v2/templates/\(CockpitPodInventory.templateID)"):
            return json("""
            {"name":"H3 Lab (boot-v2)","disk":500,"ports":["8188/http"],
             "env":{"HF_TOKEN":"{{ RUNPOD_SECRET_hf_token }}","H3_PROFILE":"render"},
             "entrypoint":["/bin/bash","-lc"],
             "cmd":["curl -fsSL https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh -o /tmp/boot.sh && exec bash /tmp/boot.sh"],
             "mounts":{"persistent":{"size":20,"path":"/outputs"}}}
            """)
        case ("GET", "/v2/catalog/gpus"):
            let offers = [
                gpu(CockpitPodInventory.compactGPU, memory: 32, rate: price),
                gpu(Self.proGPU, memory: 96, rate: 2.69),
                gpu("NVIDIA H100 80GB HBM3", memory: 80, rate: 2.25),
                gpu("NVIDIA RTX PRO 6000 Blackwell Workstation Edition", memory: 96, rate: 2.29, stock: "NONE"),
            ]
            return json("{\"gpus\":[\(offers.joined(separator: ","))]}")
        case ("POST", "/v2/pods"):
            let body = try JSONValue(parsing: #require(request.httpBody)).objectValue
            name = body?["name"]?.stringValue
            stopAt = body?["stopAt"] ?? .null
            if lostCreateResponse { throw URLError(.networkConnectionLost) }
            return json(pod, status: 201)
        case ("GET", "/v2/pods"):
            if let podListError { throw URLError(podListError) }
            if podsStatus != 200 { return json("{}", status: podsStatus) }
            if !podPages.isEmpty { return json(podPages.removeFirst()) }
            return json(matchingPodPage())
        case ("GET", "/v2/pods/exact123"):
            if holdStatus {
                holdStatus = false
                await withCheckedContinuation {
                    statusRelease = $0
                    statusStarted?.resume()
                    statusStarted = nil
                }
            }
            return removed ? HTTPResponse(status: 404) : json(pod)
        case ("PATCH", "/v2/pods/exact123"):
            return try update(#require(request.httpBody))
        case ("DELETE", "/v2/pods/exact123"):
            removed = true
            return HTTPResponse(status: 204)
        case ("POST", "/v2/pods/exact123/action"):
            let body = try JSONValue(parsing: #require(request.httpBody)).objectValue
            return try action(body)
        default:
            Issue.record("Unexpected \(request.httpMethod ?? "") \(path ?? "")")
            return HTTPResponse(status: 500)
        }
    }

    private func stagedModel(_ request: URLRequest) throws -> HTTPResponse {
        let digest = try #require(request.value(forHTTPHeaderField: "X-Input-Digest"))
        let offset = try #require(request.value(forHTTPHeaderField: "X-Input-Offset").flatMap(Int.init))
        let total = try #require(request.value(forHTTPHeaderField: "X-Input-Bytes").flatMap(Int.init))
        let end = try offset + #require(request.httpBody).count
        if request.value(forHTTPHeaderField: "X-Input-Role") == "refpack" {
            if end == total { stagedPacks.insert(digest) }
            if stagedPacks.contains(digest) {
                let name = "conceptstudio/" + digest + ".references.safetensors"
                return json(#"{"received":\#(total),"digest":"\#(digest)","name":"\#(name)"}"#)
            }
        }
        if end < total { return json(#"{"received":\#(end)}"#) }
        let ext = request.value(forHTTPHeaderField: "X-Input-Format") ?? "safetensors"
        return json(#"{"received":\#(end),"digest":"\#(digest)","name":"conceptstudio/\#(digest).\#(ext)"}"#)
    }

    /// A new stop time leaves the pod running; anything else prepares a stopped one, as RunPod does.
    private func update(_ data: Data) throws -> HTTPResponse {
        var document = try #require(JSONValue(parsing: data).objectValue)
        if let moved = document["stopAt"] {
            stopAt = moved
            return json(pod)
        }
        document["id"] = .string("exact123")
        document["status"] = .string(status)
        return json(JSONValue.object(document).pythonDumps())
    }

    private func action(_ body: JSONObject?) throws -> HTTPResponse {
        if stopStatus != 200, body?["action"]?.stringValue == "stop" { return json("{}", status: stopStatus) }
        if let startRefusal, body?["action"]?.stringValue == "start" { return json(startRefusal, status: 400) }
        if lostStartResponse, body?["action"]?.stringValue == "start" { throw URLError(.networkConnectionLost) }
        if status == "EXITED", body?["action"]?.stringValue == "stop" {
            return json(#"{"error":"action \"stop\" is not valid for status \"EXITED\""}"#, status: 409)
        }
        status = body?["action"]?.stringValue == "stop" ? "EXITED" : "RUNNING"
        stopAt = body?["stopAt"] ?? .null
        return json(pod)
    }

    private var pod: String {
        """
        {"id":"exact123", "name":"\(name ?? "")", "status":"\(status)",
         "cloud":"SECURE", "startedAt":\(startedAt.map { JSONValue.string($0).pythonDumps() } ?? "null"),
         "gpu":{"count":1,"id":"\(CockpitPodInventory.compactGPU)"}, "cost":\(actualRate),
         "stopAt":\(stopAt.pythonDumps())}
        """
    }

    private func gpu(_ id: String, memory: Int, rate: Double, stock: String = "LOW") -> String {
        """
        {"id":"\(id)","name":"\(id)","memory":\(memory),"secure":true,"price":{"secure":\(rate)},
         "maxCount":{"secure":1},"dataCenters":[{"id":"US-TX-3","availability":"\(stock)"}]}
        """
    }

    private func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(text.utf8))
    }
}
