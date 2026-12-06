import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

actor FakeReferenceAssetAgent: PodAgent {
    private(set) var uploads: [(stage: String, name: String, data: Data)] = []
    private(set) var starts: [(service: String, gpus: [Int], params: JSONObject)] = []
    private(set) var stops: [String] = []
    private var guardAgent: (any PodAgent)?
    private let outputs: [String: Data]
    private let logText: String
    private let stayRunning: Bool
    private let reportedRun: String?
    private let cancelStartReply: Bool

    init(
        outputs: [String: Data], logText: String, stayRunning: Bool = false,
        reportedRun: String? = nil, cancelStartReply: Bool = false
    ) {
        self.outputs = outputs
        self.logText = logText
        self.stayRunning = stayRunning
        self.reportedRun = reportedRun
        self.cancelStartReply = cancelStartReply
    }

    func useGuard(_ guardAgent: any PodAgent) {
        self.guardAgent = guardAgent
    }

    func health() async throws -> AgentHealth {
        try await guardAgent?.health() ?? AgentHealth(watchdog: false)
    }

    func watchdogStatus() async throws -> PodWatchdogStatus {
        try await #require(guardAgent).watchdogStatus()
    }

    func configureWatchdog(_ request: PodWatchdogRequest) async throws -> PodWatchdogStatus {
        try await #require(guardAgent).configureWatchdog(request)
    }

    func upload(name: String, fileName: String, from file: URL, size: Int64) async throws {
        try uploads.append((name, fileName, Data(contentsOf: file)))
    }

    func plan() -> TrainingPlan {
        TrainingPlan(mode: "sequential", caption: .init(gpus: [0]), train: .init(gpus: [0]))
    }

    func services() -> [AgentService] {
        GPUWorkspace.serviceTitles.keys.sorted().map { name in
            let started = starts.last { $0.service == name }
            let state = started == nil ? "idle" : (stayRunning && !stops.contains(name) ? "running" : "exited")
            return AgentService(
                name: name, state: state, groupAlive: false,
                runID: started.flatMap { reportedRun ?? $0.params["run_id"]?.stringValue }, available: true,
                supportsHFToken: true
            )
        }
    }

    func start(_ service: String, gpus: [Int], params: JSONObject) throws {
        starts.append((service, gpus, params))
        if cancelStartReply { throw URLError(.cancelled) }
    }

    func stop(_ service: String) async throws {
        try Task.checkCancellation()
        stops.append(service)
    }

    func runLog(runID: String) -> String {
        logText
    }

    func latest(runID: String) -> TrainingPoint? {
        nil
    }

    func history(runID: String) -> [TrainingPoint] {
        []
    }

    func runFiles(runID: String) -> [RunFile] {
        outputs.keys.sorted().map { path in
            let data = outputs[path]!
            return RunFile(path: path, size: data.count, sha256: sha256(data), modifiedAt: Date())
        }
    }

    func download(runID: String, path: String, to destination: URL) throws {
        guard let data = outputs[path] else { throw StudioError.message("Missing test file \(path)") }
        try data.write(to: destination)
    }
}
