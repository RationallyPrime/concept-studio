import ConceptCore
import Foundation

struct TrainingPlan: Decodable {
    struct Assignment: Decodable { let gpus: [Int] }
    let mode: String
    let caption: Assignment?
    let train: Assignment?
}

struct AgentService: Decodable {
    let name: String
    let state: String
    let groupAlive: Bool?
    var runID: String?
    /// Whether this image carries the program; nil means the agent has not reported installation.
    var available: Bool?
    /// Missing on older agents: never assume a transient credential is accepted.
    var supportsHFToken: Bool?
    var refreshesCheckpointHFToken: Bool?
    var capabilities: [String]?
    var activity: String?
    var versions: [String: String]?

    /// An idle Comfy server holds model memory but has no queued or running prompt.
    var hasGPUWork: Bool {
        active && !["tensorboard", "vllm"].contains(name) && !(name == "comfy" && activity == "idle")
    }

    enum CodingKeys: String, CodingKey {
        case name, state, available, capabilities, activity, versions
        case groupAlive = "group_alive"
        case runID = "run_id"
        case supportsHFToken = "supports_hf_token"
        case refreshesCheckpointHFToken = "refreshes_checkpoint_hf_token"
    }

    var active: Bool {
        state == "running" || state == "stuck" || groupAlive == true
    }
}

struct TrainingPoint: Identifiable, Codable, Equatable {
    var id: Int {
        step
    }

    let step: Int
    let loss: Double
}

/// One file of a finished run, as the agent's `GET /runs/{id}/files` lists it (POD-SPEC 2.10):
/// `{"path", "size", "sha256", "modified_at"}`, with `modified_at` an ISO 8601 UTC timestamp.
struct RunFile: Codable, Equatable {
    /// Relative to the run's output directory (`/workspace/runs/<id>/output/`), `/`-separated.
    let path: String
    let size: Int
    let sha256: String
    var modifiedAt: Date?

    enum CodingKeys: String, CodingKey {
        case path, size, sha256
        case modifiedAt = "modified_at"
    }

    init(path: String, size: Int, sha256: String, modifiedAt: Date? = nil) {
        self.path = path
        self.size = size
        self.sha256 = sha256
        self.modifiedAt = modifiedAt
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        path = try values.decode(String.self, forKey: .path)
        size = try values.decode(Int.self, forKey: .size)
        sha256 = try values.decode(String.self, forKey: .sha256)
        let stamp = try values.decodeIfPresent(String.self, forKey: .modifiedAt)
        modifiedAt = stamp.flatMap { try? Date($0, strategy: .iso8601) }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(path, forKey: .path)
        try values.encode(size, forKey: .size)
        try values.encode(sha256, forKey: .sha256)
        try values.encodeIfPresent(modifiedAt?.formatted(.iso8601), forKey: .modifiedAt)
    }
}

private struct RunInventory: Decodable {
    let files: [RunFile]
    let hasPendingCheckpoints: Bool?

    enum CodingKeys: String, CodingKey {
        case files
        case hasPendingCheckpoints = "has_pending_checkpoints"
    }
}

struct AgentStorageUsage: Codable, Equatable {
    let totalBytes: Int64
    let usedBytes: Int64
    let freeBytes: Int64
    let datasetsBytes: Int64
    let reclaimableDatasetBytes: Int64
    var workspaceScoped: Bool?

    enum CodingKeys: String, CodingKey {
        case totalBytes = "total_bytes", usedBytes = "used_bytes", freeBytes = "free_bytes"
        case datasetsBytes = "datasets_bytes", reclaimableDatasetBytes = "reclaimable_dataset_bytes"
        case workspaceScoped = "workspace_scoped"
    }
}

struct AgentRunConfiguration {
    let config: JSONObject
    let dataset: JSONObject
}

struct AgentGPU: Decodable {
    let index: Int
    let name: String
    let memoryTotalMiB: Int
    enum CodingKeys: String, CodingKey {
        case index, name
        case memoryTotalMiB = "memory_total_mib"
    }
}

protocol PodAgent: Sendable {
    func health() async throws -> AgentHealth
    func watchdogStatus() async throws -> PodWatchdogStatus
    func configureWatchdog(_ request: PodWatchdogRequest) async throws -> PodWatchdogStatus
    func disarmWatchdog() async throws -> PodWatchdogStatus
    func gpus() async throws -> [AgentGPU]
    func upload(name: String, fileName: String, from file: URL, size: Int64) async throws
    func plan() async throws -> TrainingPlan
    func services() async throws -> [AgentService]
    func start(_ service: String, gpus: [Int], params: JSONObject) async throws
    func stop(_ service: String) async throws
    func refreshCheckpointHubToken(_ token: String, service: String, runID: String) async throws
    func runLog(runID: String) async throws -> String
    func latest(runID: String) async throws -> TrainingPoint?
    func history(runID: String) async throws -> [TrainingPoint]
    func runFiles(runID: String) async throws -> [RunFile]
    func sampleGrid(runID: String) async throws -> SampleGrid
    /// Protects one checkpoint from the trainer's own pruning; returns where it is kept.
    func keepCheckpoint(runID: String, path: String) async throws -> String
    /// Nil when this agent does not report checkpoint custody.
    func hasPendingCheckpoints(runID: String) async throws -> Bool?
    func download(runID: String, path: String, to destination: URL) async throws
    func runLogFiles(runID: String) async throws -> [RunFile]
    func downloadLogFile(runID: String, path: String, to destination: URL) async throws
    func runConfiguration(runID: String) async throws -> AgentRunConfiguration
    func storageUsage() async throws -> AgentStorageUsage
    func serviceLog(_ name: String) async throws -> String
}

/// A structured agent refusal before spawning a new service. Transport errors and an
/// existing run ID retain the uncertain-submission recovery path.
struct AgentStartRefused: LocalizedError {
    let reason: String
    var errorDescription: String? {
        reason
    }
}

struct AgentCannotReportGPUMemory: Error, LocalizedError {
    var errorDescription: String? {
        "This agent cannot report GPU memory. Update its training image."
    }
}

extension PodAgent {
    func sampleGrid(runID _: String) async throws -> SampleGrid {
        throw StudioError.message("This cloud GPU cannot list training samples.")
    }

    func keepCheckpoint(runID _: String, path _: String) async throws -> String {
        throw StudioError.message("This cloud GPU cannot keep a checkpoint.")
    }

    func health() async throws -> AgentHealth {
        AgentHealth(watchdog: false)
    }

    func refreshCheckpointHubToken(_: String, service _: String, runID _: String) async throws {
        throw StudioError.message("This cloud GPU image cannot renew checkpoint credentials.")
    }

    func watchdogStatus() async throws -> PodWatchdogStatus {
        throw StudioError.message("This cloud GPU image does not support the cloud-side watchdog.")
    }

    func configureWatchdog(_: PodWatchdogRequest) async throws -> PodWatchdogStatus {
        throw StudioError.message("This cloud GPU image does not support the cloud-side watchdog.")
    }

    func disarmWatchdog() async throws -> PodWatchdogStatus {
        throw StudioError.message("This cloud GPU image does not support the cloud-side watchdog.")
    }

    func serviceLog(_: String) async throws -> String {
        ""
    }

    func gpus() async throws -> [AgentGPU] {
        throw AgentCannotReportGPUMemory()
    }

    func upload(name: String, fileName: String, from file: URL, size: Int64) async throws {
        throw StudioError.message("This cloud GPU does not support direct training uploads. Update its training image.")
    }

    func storageUsage() async throws -> AgentStorageUsage {
        throw StudioError.message("This agent does not expose workspace storage usage.")
    }

    func runConfiguration(runID: String) async throws -> AgentRunConfiguration {
        throw StudioError.message("This agent does not expose saved run configuration.")
    }

    func hasPendingCheckpoints(runID _: String) async throws -> Bool? {
        nil
    }

    func runLogFiles(runID: String) async throws -> [RunFile] {
        []
    }

    func downloadLogFile(runID: String, path: String, to destination: URL) async throws {
        throw StudioError.message("This cloud GPU does not serve training logs. Update its training image.")
    }
}

/// Streams a response body to disk. The seam exists so tests never touch the network.
protocol FileDownloading: Sendable {
    /// Writes the body to `destination` on a 2xx reply and returns the HTTP status either way.
    func download(_ request: URLRequest, to destination: URL) async throws -> Int
}

struct URLSessionDownloader: FileDownloading {
    func download(_ request: URLRequest, to destination: URL) async throws -> Int {
        let (temporary, response) = try await URLSession.shared.download(for: request, delegate: NoRedirects())
        defer { try? FileManager.default.removeItem(at: temporary) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200 ..< 300).contains(status) {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
        return status
    }

    /// The agent never redirects; refusing keeps its bearer token on its own host.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _: URLSession, task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }
}

struct NoRedirectHTTPTransport: HTTPTransport {
    let session: URLSession
    let timeout: TimeInterval

    init(session: URLSession = .shared, timeout: TimeInterval = 45) {
        self.session = session
        self.timeout = timeout
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        var request = request
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            guard let name = name as? String, let value = value as? String else { continue }
            headers[name.lowercased()] = value
        }
        return HTTPResponse(status: http.statusCode, headers: headers, body: data)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _: URLSession, task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }
}

struct PodAgentClient: PodAgent {
    let baseURL: URL
    let token: String
    let transport: any HTTPTransport
    var downloader: any FileDownloading = URLSessionDownloader()
    var uploader: any FileUploading = URLSessionUploader()
    var beforeRequest: @MainActor @Sendable () throws -> Void = {}
    var onResponse: @Sendable () async throws -> Void = {}

    private var agentTransport: any HTTPTransport {
        if let urlTransport = transport as? URLSessionTransport {
            return NoRedirectHTTPTransport(session: urlTransport.session, timeout: urlTransport.timeout)
        }
        return transport
    }

    func health() async throws -> AgentHealth {
        try await JSONDecoder().decode(AgentHealth.self, from: call("health"))
    }

    func watchdogStatus() async throws -> PodWatchdogStatus {
        try await JSONDecoder().decode(PodWatchdogStatus.self, from: call("watchdog"))
    }

    func configureWatchdog(_ request: PodWatchdogRequest) async throws -> PodWatchdogStatus {
        let reply = try await response("watchdog", method: "PUT", body: request.jsonObject(), accepting: [400, 409])
        let code = (try? JSONValue(parsing: reply.body))?.objectValue?["error"]?.objectValue?["code"]?.stringValue
        if reply.status == 409, code == "watchdog_stopping" { throw PodWatchdogStoppingError() }
        if reply.status == 400, code == "pod_id_mismatch" { throw PodWatchdogPodIDMismatchError() }
        guard (200 ..< 300).contains(reply.status) else {
            throw Self.failure(reply.status, body: reply.body)
        }
        return try JSONDecoder().decode(PodWatchdogStatus.self, from: reply.body)
    }

    func disarmWatchdog() async throws -> PodWatchdogStatus {
        try await JSONDecoder().decode(PodWatchdogStatus.self, from: call("watchdog", method: "DELETE"))
    }

    func gpus() async throws -> [AgentGPU] {
        struct Result: Decodable { let gpus: [AgentGPU] }
        return try await JSONDecoder().decode(Result.self, from: call("gpus")).gpus
    }

    func plan() async throws -> TrainingPlan {
        try await JSONDecoder().decode(TrainingPlan.self, from: call(
            "plan", method: "POST", body: ["caption": .bool(true), "train": .bool(true)]
        ))
    }

    func services() async throws -> [AgentService] {
        struct Result: Decodable { let services: [AgentService] }
        return try await JSONDecoder().decode(Result.self, from: call("services")).services
    }

    func storageUsage() async throws -> AgentStorageUsage {
        try await JSONDecoder().decode(AgentStorageUsage.self, from: call("storage"))
    }

    func start(_ service: String, gpus: [Int], params: JSONObject) async throws {
        let reply = try await response(
            "services/\(service)/start",
            method: "POST",
            body: ["gpus": .array(gpus.map(JSONValue.int)), "params": .object(params)],
            accepting: [409, 422, 500, 503]
        )
        guard !(200 ..< 300).contains(reply.status) else { return }
        let error = (try? JSONValue(parsing: reply.body))?.objectValue?["error"]?.objectValue
        let code = error?["code"]?.stringValue
        let failure = Self.failure(reply.status, body: reply.body)
        switch (reply.status, code) {
        case (409, "watchdog_triggered"):
            // A staged-input collision leaves an existing run directory to reconcile.
            if error?["detail"]?.objectValue?["run_id"] != nil { throw failure }
            throw AgentStartRefused(
                reason: "The cloud GPU watchdog blocked starting " + service +
                    ". Check its spending limit."
            )
        case (409, "gpu_busy"):
            // The supervisor checks GPU holders before checking whether this very service
            // is running. A repeated start can report gpu_busy for its own accepted run.
            if let holder = error?["detail"]?.objectValue?["service"]?.stringValue, holder != service {
                throw AgentStartRefused(reason: "GPU in use by " + holder + ".")
            }
        case (500, "spawn_failed"):
            throw AgentStartRefused(reason: "The pod could not start " + service + ". Check its service log.")
        case (409, "unavailable"), (422, "gpu_count"), (422, "unknown_gpu"), (503, "gpu_inventory_unavailable"),
             (422, "validation"):
            throw AgentStartRefused(reason: failure.localizedDescription)
        case (422, "invalid_params"):
            // run_state includes an existing output directory. Reconcile its files first.
            if let issues = error?["detail"]?.arrayValue, !issues.isEmpty,
               issues.allSatisfy({ $0.objectValue?["type"]?.stringValue.map { $0 != "run_state" } == true }) {
                throw AgentStartRefused(reason: failure.localizedDescription)
            }
        default: break
        }
        throw failure
    }

    func stop(_ service: String) async throws {
        _ = try await call("services/\(service)/stop", method: "POST", body: ["timeout_s": .int(30)])
    }

    func refreshCheckpointHubToken(_ token: String, service: String, runID: String) async throws {
        _ = try await call(
            "services/\(service)/checkpoint-token", method: "PUT",
            body: ["run_id": .string(runID), "hf_token": .string(token)]
        )
    }

    func serviceLog(_ name: String) async throws -> String {
        let json = try await JSONValue(parsing: call("services/\(name)/logs", query: [
            URLQueryItem(name: "tail", value: "12"),
        ]))
        return (json.objectValue?["lines"]?.arrayValue ?? []).compactMap(\.stringValue).joined(separator: "\n")
    }

    func runLog(runID: String) async throws -> String {
        let json = try await JSONValue(parsing: call("runs/\(runID)/log", query: [
            URLQueryItem(name: "tail", value: "200"),
        ]))
        let lines = json.objectValue?["lines"]?.arrayValue ?? []
        return lines.compactMap(\.stringValue).joined(separator: "\n")
    }

    func latest(runID: String) async throws -> TrainingPoint? {
        // 404 until the trainer creates the run's directory: no measurement yet, not a failure.
        let reply = try await response("runs/\(runID)/events", accepting: [404])
        guard reply.status != 404 else { return nil }
        let json = try JSONValue(parsing: reply.body)
        let scalars = json.objectValue?["scalars"]?.objectValue
        let loss = scalars?["loss"]?.objectValue ?? scalars?["scraped/loss"]?.objectValue
        guard let step = loss?["step"]?.intValue, let value = loss?["value"]?.doubleValue else { return nil }
        return TrainingPoint(step: step, loss: value)
    }

    func history(runID: String) async throws -> [TrainingPoint] {
        // TensorBoard names each event directory under /workspace/runs as a run: `<id>/tensorboard`,
        // plus `<id>/tensorboard/<name>_<timestamp>` for ai-toolkit's native files.
        let tags = try await JSONValue(parsing: call("tensorboard/data/plugin/scalars/tags")).objectValue ?? [:]
        let runs = tags.keys.filter { $0.hasPrefix(runID + "/") }.sorted()
        for tag in ["loss", "scraped/loss"] {
            guard let run = runs.first(where: { tags[$0]?.objectValue?[tag] != nil }) else { continue }
            let rows = try await JSONValue(parsing: call("tensorboard/data/plugin/scalars/scalars", query: [
                URLQueryItem(name: "run", value: run), URLQueryItem(name: "tag", value: tag),
            ])).arrayValue ?? []
            // Each row is [wall_time, step, value].
            return rows.compactMap { row in
                guard let values = row.arrayValue, values.count == 3, let step = values[1].intValue,
                      let loss = values[2].doubleValue ?? values[2].intValue.map(Double.init) else { return nil }
                return TrainingPoint(step: step, loss: loss)
            }
        }
        return []
    }

    private func runInventory(runID: String) async throws -> RunInventory {
        try await JSONDecoder().decode(RunInventory.self, from: call("runs/\(runID)/files"))
    }

    func runFiles(runID: String) async throws -> [RunFile] {
        try await runInventory(runID: runID).files
    }

    func hasPendingCheckpoints(runID: String) async throws -> Bool? {
        try await runInventory(runID: runID).hasPendingCheckpoints
    }

    func sampleGrid(runID: String) async throws -> SampleGrid {
        let reply = try await response("runs/\(runID)/samples", accepting: [404])
        guard reply.status != 404 else { throw Self.noSampleGrid }
        return try JSONDecoder().decode(SampleGrid.self, from: reply.body)
    }

    func keepCheckpoint(runID: String, path: String) async throws -> String {
        let reply = try await response(
            "runs/\(runID)/kept-checkpoints", method: "POST", body: ["path": .string(path)], accepting: [404]
        )
        guard reply.status != 404, let kept = try JSONValue(parsing: reply.body).objectValue?["path"]?.stringValue
        else {
            throw StudioError.message(
                "That checkpoint is no longer on this cloud GPU, or its software is older than keeping "
                    + "checkpoints. Nothing was kept."
            )
        }
        return kept
    }

    private static let noSampleGrid = StudioError.message(
        "This cloud GPU has no sample pictures for this run: the run is on other storage, or the GPU's "
            + "software is older than sample pictures."
    )

    func runLogFiles(runID: String) async throws -> [RunFile] {
        struct Result: Decodable { let files: [RunFile] }
        return try await JSONDecoder().decode(Result.self, from: call("runs/\(runID)/log-files")).files
    }

    func runConfiguration(runID: String) async throws -> AgentRunConfiguration {
        let info = try await JSONValue(parsing: call("runs/\(runID)/config")).objectValue
        return AgentRunConfiguration(
            config: info?["config"]?.objectValue ?? [:],
            dataset: info?["dataset"]?.objectValue ?? [:]
        )
    }

    func download(runID: String, path: String, to destination: URL) async throws {
        try await fetch("runs/\(runID)/files", path: path, to: destination)
    }

    func downloadLogFile(runID: String, path: String, to destination: URL) async throws {
        try await fetch("runs/\(runID)/log-files", path: path, to: destination)
    }

    private func fetch(_ route: String, path: String, to destination: URL) async throws {
        var url = baseURL.appendingPathComponent(route)
        for component in path.split(separator: "/") {
            url.appendPathComponent(String(component))
        }
        try await fetch(url, to: destination)
    }

    func downloadComfyOutput(_ output: CockpitComfyMovie, to destination: URL) async throws {
        let url = try CockpitComfyClient.outputURL(for: output, at: baseURL.appendingPathComponent("comfy-output"))
        try await fetch(url, to: destination)
    }

    private func fetch(_ url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        try await beforeRequest()
        let status = try await downloader.download(request, to: destination)
        guard (200 ..< 300).contains(status) else { throw Self.failure(status) }
        try await onResponse()
    }

    private func call(
        _ path: String, method: String = "GET", body: JSONObject? = nil, query: [URLQueryItem] = []
    ) async throws -> Data {
        try await response(path, method: method, body: body, query: query).body
    }

    private func response(
        _ path: String, method: String = "GET", body: JSONObject? = nil, query: [URLQueryItem] = [],
        accepting accepted: Set<Int> = []
    ) async throws -> (status: Int, body: Data) {
        var url = baseURL.appendingPathComponent(path)
        if !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = query
            url = components.url ?? url
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = JSONValue.object(body).pythonDumpsData()
        }
        try await beforeRequest()
        let response = try await agentTransport.send(request)
        guard (200 ..< 300).contains(response.status) || accepted.contains(response.status) else {
            throw Self.failure(response.status, body: response.body)
        }
        if (200 ..< 300).contains(response.status) { try await onResponse() }
        return (response.status, response.body)
    }

    /// The agent answers every error with its JSON `{"error": {...}}` envelope. A 404 without one comes from
    /// RunPod's proxy before it routes to a pod that is still starting, so it reads as starting, not failed.
    /// A download has no body to read (`nil`), so its 404 keeps meaning the file is not there.
    static func failure(_ status: Int, body: Data? = nil) -> StudioError {
        let fromProxy = body.map { (try? JSONValue(parsing: $0))?.objectValue?["error"] == nil } ?? false
        if [502, 503, 504].contains(status) || (520 ... 526).contains(status) || (status == 404 && fromProxy) {
            return StudioError.message(
                "The cloud GPU is starting or unreachable. Refresh in a moment; you can still stop it."
            )
        }
        return StudioError.message(
            "The cloud GPU could not complete this action (\(status)). Check its status and logs."
        )
    }
}
