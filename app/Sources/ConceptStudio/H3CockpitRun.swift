import ConceptCore
import Foundation

/// Keep the queue receipt with the project. Losing the Mac connection must not enqueue another take.
private struct CockpitReceipt: Codable {
    let takeID: UUID
    var promptID: String?
    let server: URL
    var movieExtension: String?
}

@MainActor @Observable
final class H3CockpitRun {
    let project: URL
    var server: String
    var inputs: H3CockpitGraph.Inputs?
    var status = ""
    var problem = ""
    private(set) var working = false
    private var graph: H3CockpitGraph?
    private var receipt: CockpitReceipt?
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    private var detached = false
    private let preferences: UserDefaults
    private let graphURL: URL
    private let session: URLSession
    private static let serverKey = "ConceptStudio.cockpitServer"

    init(
        project: URL,
        preferences: UserDefaults,
        session: URLSession = .shared,
        graphURL: URL = H3CockpitGraph.fileURL
    ) {
        self.graphURL = graphURL
        self.project = project
        self.preferences = preferences
        self.session = session
        server = preferences.string(forKey: Self.serverKey) ?? ""
        if FileManager.default.fileExists(atPath: graphURL.path) {
            do { try setGraph(H3CockpitGraph.load(from: graphURL)) } catch { problem = error.localizedDescription }
        }
        if FileManager.default.fileExists(atPath: receiptURL.path) {
            do {
                receipt = try JSONDecoder().decode(CockpitReceipt.self, from: Data(contentsOf: receiptURL))
                if hasPending { status = "Check the pending take on its original ComfyUI server." }
            } catch { problem = "The saved Cockpit receipt could not be read. \(error.localizedDescription)" }
        }
    }

    var hasPending: Bool {
        receipt != nil && receipt?.movieExtension == nil
    }

    var promptID: String? {
        hasPending ? receipt?.promptID : nil
    }

    var pendingServer: String? {
        hasPending ? receipt?.server.absoluteString : nil
    }

    var movie: URL? {
        guard let receipt, let ext = receipt.movieExtension,
              ["mp4", "mov"].contains(ext) else { return nil }
        return movieURL(id: receipt.takeID, ext: ext)
    }

    private var receiptURL: URL {
        project.appendingPathComponent(".conceptstudio/cockpit/latest.json")
    }

    private func movieURL(id: UUID, ext: String) -> URL {
        project.appendingPathComponent("renders/cockpit").appendingPathComponent(id.uuidString)
            .appendingPathExtension(ext)
    }

    private func setGraph(_ graph: H3CockpitGraph) {
        self.graph = graph
        inputs = graph.defaults
    }

    func installGraph(_ source: URL) {
        do {
            try setGraph(H3CockpitGraph.install(from: source, to: graphURL))
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    func render() {
        guard !working, !hasPending, let inputs, let graph else { return }
        do {
            let (url, client) = try connection()
            let prompt = try graph.prompt(for: inputs)
            if let existing = try readReceipt(), existing.movieExtension == nil {
                receipt = existing
                throw StudioError.message("Check the existing take before submitting another.")
            }
            // Persist the attempt before the POST. A reopened project can see it while the reply is in flight.
            let attempt = CockpitReceipt(takeID: UUID(), server: url)
            try save(attempt)
            receipt = attempt
            preferences.set(url.absoluteString, forKey: Self.serverKey)
            start("Submitting take…") {
                let id = try await client.submit(graph: prompt)
                try self.requireCurrent(attempt)
                var job = attempt
                job.promptID = id
                self.receipt = job
                try self.save(job)
                if !self.detached { try await self.follow(job, promptID: id, client: client) }
            }
        } catch { problem = error.localizedDescription }
    }

    func resume() {
        guard !working, hasPending else { return }
        do {
            if receipt?.promptID == nil { receipt = try readReceipt() }
            guard let job = receipt, job.movieExtension == nil else { status = ""; return }
            guard let id = job.promptID else {
                throw StudioError
                    .message(
                        "No prompt ID yet. Check the ComfyUI queue before starting another take."
                    )
            }
            let (url, client) = try connection()
            guard url == job.server else {
                throw StudioError.message("Enter the ComfyUI URL used for this take to check its result.")
            }
            start("Checking take…") {
                try self.requireCurrent(job)
                try self.save(job)
                try await self.follow(job, promptID: id, client: client)
            }
        } catch { problem = error.localizedDescription }
    }

    private func connection() throws -> (URL, CockpitComfyClient) {
        guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw StudioError.message("Enter the URL of your running ComfyUI server.")
        }
        return try (url, CockpitComfyClient(baseURL: url, session: session))
    }

    private func start(_ message: String, _ action: @escaping @MainActor () async throws -> Void) {
        status = message
        problem = ""
        working = true
        let scoped = project.startAccessingSecurityScopedResource()
        task = Task {
            defer {
                if scoped { project.stopAccessingSecurityScopedResource() }
                working = false
                task = nil
            }
            do { try await action() } catch {
                status = ""
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }

    private func follow(_ job: CockpitReceipt, promptID: String, client: CockpitComfyClient) async throws {
        status = "Waiting for ComfyUI to finish the take…"
        while !detached {
            try Task.checkCancellation()
            switch try await client.history(promptID: promptID) {
            case .pending: try await Task.sleep(for: .seconds(3))
            case let .failed(reason):
                try requireCurrent(job)
                try removeReceipt()
                throw StudioError.message(reason)
            case let .completed(output):
                status = "Saving movie to the project…"
                let ext = (output.filename as NSString).pathExtension.lowercased()
                let destination = movieURL(id: job.takeID, ext: ext)
                try FileManager.default.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try await client.download(output, to: destination)
                }
                var finished = job
                finished.movieExtension = ext
                try requireCurrent(job)
                try save(finished)
                receipt = finished
                status = "Take saved in renders/cockpit."
                return
            }
        }
    }

    private func requireCurrent(_ job: CockpitReceipt) throws {
        guard try readReceipt()?.takeID == job.takeID else { throw CancellationError() }
    }

    private func readReceipt() throws -> CockpitReceipt? {
        guard FileManager.default.fileExists(atPath: receiptURL.path) else { return nil }
        return try JSONDecoder().decode(CockpitReceipt.self, from: Data(contentsOf: receiptURL))
    }

    private func save(_ receipt: CockpitReceipt) throws {
        try AtomicFile.write(JSONEncoder().encode(receipt), to: receiptURL)
    }

    private func removeReceipt() throws {
        if FileManager.default.fileExists(atPath: receiptURL.path) {
            try FileManager.default.removeItem(at: receiptURL)
        }
        receipt = nil
    }

    func pause() {
        if promptID != nil { task?.cancel() }
    }

    func forget() {
        guard !working, hasPending, let job = receipt else { return }
        do {
            try requireCurrent(job)
            try removeReceipt()
            problem = ""
            status = "Tracking ended on this Mac."
        } catch { problem = error.localizedDescription }
    }

    func detach() {
        detached = true
        pause()
    }
}
