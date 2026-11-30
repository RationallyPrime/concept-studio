import ConceptCore
import CryptoKit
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
    enum CodingKeys: String, CodingKey {
        case name, state, available
        case groupAlive = "group_alive"
        case runID = "run_id"
        case supportsHFToken = "supports_hf_token"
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
    func runLog(runID: String) async throws -> String
    func latest(runID: String) async throws -> TrainingPoint?
    func history(runID: String) async throws -> [TrainingPoint]
    func runFiles(runID: String) async throws -> [RunFile]
    func download(runID: String, path: String, to destination: URL) async throws
    func runLogFiles(runID: String) async throws -> [RunFile]
    func downloadLogFile(runID: String, path: String, to destination: URL) async throws
    func runConfiguration(runID: String) async throws -> AgentRunConfiguration
    func storageUsage() async throws -> AgentStorageUsage
    func serviceLog(_ name: String) async throws -> String
}

struct AgentCannotReportGPUMemory: Error, LocalizedError {
    var errorDescription: String? {
        "This agent cannot report GPU memory. Update its training image."
    }
}

extension PodAgent {
    func health() async throws -> AgentHealth {
        AgentHealth(watchdog: false)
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
            accepting: [409]
        )
        if reply.status == 409 {
            let code = (try? JSONValue(parsing: reply.body))?.objectValue?["error"]?.objectValue?["code"]?.stringValue
            if code == "watchdog_triggered" {
                throw StudioError.message(
                    "The cloud GPU watchdog triggered at your spending limit and blocked starting \(service). "
                        + "Raise the spending limit or stop the cloud GPU."
                )
            }
            throw Self.failure(reply.status, body: reply.body)
        }
    }

    func stop(_ service: String) async throws {
        _ = try await call("services/\(service)/stop", method: "POST", body: ["timeout_s": .int(30)])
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

    func runFiles(runID: String) async throws -> [RunFile] {
        struct Result: Decodable { let files: [RunFile] }
        return try await JSONDecoder().decode(Result.self, from: call("runs/\(runID)/files")).files
    }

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
        var request = URLRequest(url: url, timeoutInterval: 120)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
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

actor DemoPodAgent: PodAgent {
    func gpus() -> [AgentGPU] {
        (0 ..< count).map { AgentGPU(index: $0, name: "Simulated 96 GB GPU", memoryTotalMiB: 97887) }
    }

    let count: Int
    private var states: [String: String] = [:]
    private var runIDs: [String: String] = [:]
    private var ticks = 0
    private let lora = Data("demo LoRA weights".utf8)
    private var watchdog = PodWatchdogStatus.disarmed

    init(count: Int) {
        self.count = count
    }

    func health() -> AgentHealth {
        AgentHealth(watchdog: true, renewableOutputHold: true, scopedBudgets: true)
    }

    func watchdogStatus() -> PodWatchdogStatus {
        watchdog
    }

    func configureWatchdog(_ request: PodWatchdogRequest) -> PodWatchdogStatus {
        guard request.enabled else {
            watchdog = .disarmed
            return watchdog
        }
        if !request.preservesRunCeiling, request.runStopAtUSD == nil, let id = request.runBudgetID,
           id != watchdog.runBudgetID { return watchdog }
        if let claim = request.runClaim, claim.previousRunID != watchdog.runBudgetID { return watchdog }
        if !request.preservesRunCeiling, request.runClaim == nil, request.runStopAtUSD != nil,
           watchdog.runStopAtUSD != nil, request.runBudgetID != watchdog.runBudgetID { return watchdog }
        let spent = max(watchdog.estimatedSpentUSD, request.spentBeforeArmUSD ?? 0)
        let requested = request.budgetUSD ?? watchdog.rentalBudgetUSD ?? 0
        let rental = request.allowRentalBudgetIncrease ? requested : min(
            watchdog.rentalBudgetUSD ?? requested,
            requested
        )
        let runCeiling = request.preservesRunCeiling ? watchdog.runStopAtUSD : request.runStopAtUSD
        let budget = min(rental, runCeiling ?? rental)
        watchdog = PodWatchdogStatus(
            armed: true,
            state: "armed",
            budgetUSD: budget,
            rentalBudgetUSD: rental,
            runStopAtUSD: runCeiling,
            runBudgetID: request.preservesRunCeiling ? watchdog
                .runBudgetID : (runCeiling == nil ? nil : request.runBudgetID),
            spentBeforeArmUSD: request.spentBeforeArmUSD ?? watchdog.spentBeforeArmUSD,
            hourlyRateUSD: request.hourlyRateUSD ?? watchdog.hourlyRateUSD,
            estimatedSpentUSD: spent,
            remainingUSD: max(0, budget - spent),
            idleSeconds: request.resetIdle == true ? 0 : watchdog.idleSeconds,
            idleMinutes: request.idleMinutes ?? watchdog.idleMinutes ?? 15,
            keepRunningWhenIdle: request.keepRunningWhenIdle ?? watchdog.keepRunningWhenIdle,
            outputsUnsettled: request.outputsUnsettled ?? watchdog.outputsUnsettled,
            renewOutputHold: request.renewOutputHold == true,
            podID: request.podID ?? watchdog.podID,
            canSelfStopPod: false
        )
        return watchdog
    }

    func disarmWatchdog() -> PodWatchdogStatus {
        watchdog = .disarmed
        return watchdog
    }

    func storageUsage() -> AgentStorageUsage {
        AgentStorageUsage(
            totalBytes: 100_000_000_000,
            usedBytes: 25_000_000_000,
            freeBytes: 75_000_000_000,
            datasetsBytes: 2_000_000_000,
            reclaimableDatasetBytes: 0
        )
    }

    func plan() -> TrainingPlan {
        TrainingPlan(
            mode: count == 1 ? "sequential" : "concurrent",
            caption: .init(gpus: [0]),
            train: .init(gpus: count == 1 ? [0] : Array(1 ..< count))
        )
    }

    func services() -> [AgentService] {
        GPUWorkspace.serviceTitles.keys.sorted().map {
            AgentService(name: $0, state: states[$0] ?? "idle", groupAlive: false, runID: runIDs[$0], available: true)
        }
    }

    func start(_ service: String, gpus: [Int], params: JSONObject) {
        states[service] = ["pull-dataset", "push-lora", "cleanup-datasets"].contains(service) ? "exited" : "running"
        runIDs[service] = params["run_id"]?.stringValue
        if service.hasPrefix("trainer-") { ticks = 0 }
    }

    func stop(_ service: String) {
        states[service] = "stopped"
    }

    func runLog(runID: String) -> String {
        let trainer = states.first { $0.key.hasPrefix("trainer-") }
        return "Demo · \(runID): \(trainer?.value ?? "idle")\nNo cloud GPU is being billed."
    }

    func latest(runID: String) -> TrainingPoint? {
        guard states.contains(where: { $0.key.hasPrefix("trainer-") && $0.value == "running" }) else { return nil }
        ticks += 1
        if ticks >= 8 {
            for name in states.keys where name.hasPrefix("trainer-") {
                states[name] = "exited"
            }
        }
        return TrainingPoint(step: ticks * 25, loss: 1 / Double(ticks + 1))
    }

    func history(runID: String) -> [TrainingPoint] {
        (0 ..< ticks).map { TrainingPoint(step: ($0 + 1) * 25, loss: 1 / Double($0 + 2)) }
    }

    func runFiles(runID: String) -> [RunFile] {
        let digest = SHA256.hash(data: lora).map { String(format: "%02x", $0) }.joined()
        return [RunFile(path: "\(runID)/\(runID).safetensors", size: lora.count, sha256: digest, modifiedAt: Date())]
    }

    func download(runID: String, path: String, to destination: URL) throws {
        try lora.write(to: destination)
    }
}
