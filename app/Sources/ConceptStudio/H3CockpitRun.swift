import ConceptCore
import Foundation

@MainActor @Observable
final class H3CockpitRun {
    var renderBudget = GPUWorkspace.defaultRentalBudget
    @ObservationIgnored var computeJobs: ComputeJobList?
    @ObservationIgnored weak var managedRental: CockpitPodRental?
    let project: URL
    let demo: Bool
    var server: String
    var inputs: H3CockpitGraph.Inputs?
    private(set) var catalog: H3CockpitCatalog?
    var selectedStationID = "prompts"
    private var fieldsByID: [String: H3CockpitField] = [:]
    private(set) var edits: [String: JSONValue] = [:]
    private(set) var loadingServer = false
    private(set) var connectedServer: String?
    private var serverChoices = CockpitPodCatalog()
    let liveFeed = H3CockpitLiveFeed()
    var availableLoRAs: [String] {
        if usesCockpitQueue {
            return savedCockpitFiles(matching: /[0-9a-f]{64}\.safetensors/).map { "conceptstudio/" + $0 }
        }
        return connectedServer == server ? serverChoices.loras : []
    }

    var status = ""
    var problem = ""
    private(set) var working = false
    var graph: H3CockpitGraph?
    var receipt: CockpitReceipt?
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    private var detached = false
    private let preferences: UserDefaults
    private let graphURL: URL
    private let session: URLSession
    private static let serverKey = "ConceptStudio.cockpitServer"

    static func removeSavedEndpoint(_ endpoint: URL, from preferences: UserDefaults) {
        if preferences.string(forKey: serverKey) == endpoint.absoluteString {
            preferences.removeObject(forKey: serverKey)
        }
    }

    init(
        project: URL,
        preferences: UserDefaults,
        session: URLSession = .shared,
        graphURL: URL = H3CockpitGraph.fileURL,
        demo: Bool = false
    ) {
        self.demo = demo
        self.graphURL = graphURL
        self.project = project
        self.preferences = preferences
        self.session = session
        server = demo ? "" : preferences.string(forKey: Self.serverKey) ?? ""
        do {
            let loaded = try H3CockpitCatalog.load()
            catalog = loaded
            for field in loaded.fields {
                fieldsByID[field.id] = field
            }
            try setGraph(H3CockpitGraph.bundled())
            if FileManager.default.fileExists(atPath: settingsURL.path),
               let stored = try JSONValue(parsing: Data(contentsOf: settingsURL)).objectValue {
                edits = Dictionary(uniqueKeysWithValues: stored.pairs.map { ($0.key, $0.value) })
            }
            let source = edits["defaultSource"]?.stringValue
            let preset = source == "project" ? projectPresetURL : graphURL
            if !demo, source != "bundled", FileManager.default.fileExists(atPath: preset.path) {
                try setGraph(H3CockpitGraph.load(from: preset))
            }
            for field in loaded.fields {
                if let value = edits[field.id] { applyCoreValue(value, to: field) }
            }
        } catch { problem = error.localizedDescription }
        do {
            receipt = try readReceipt()
            if hasPending {
                status = receipt?.queue != nil ? "Check this Cockpit job in Compute."
                    : "Check the pending take on its original ComfyUI server."
            }
        } catch { problem = "The saved Cockpit receipt could not be read. \(error.localizedDescription)" }
    }

    var hasPending: Bool {
        receipt?.isPending == true
    }

    var promptID: String? {
        hasPending ? receipt?.promptID : nil
    }

    var pendingTakeID: UUID? {
        hasPending ? receipt?.takeID : nil
    }

    var completedTakeID: UUID? {
        hasPending ? nil : receipt?.takeID
    }

    var pendingServer: String? {
        hasPending && receipt?.queue == nil ? receipt?.server.absoluteString : nil
    }

    var outputs: [URL] {
        guard let receipt else { return [] }
        let extensions = receipt.outputExtensions ?? []
        return extensions.enumerated().compactMap { index, ext in
            guard ["mp4", "mov", "png", "webp", "jpg", "jpeg"].contains(ext) else { return nil }
            return movieURL(id: receipt.takeID, ext: ext, index: index)
        }
    }

    var movie: URL? {
        outputs.first(where: { CockpitComfyClient.isMovie($0.lastPathComponent) })
    }

    var lastReport: String? {
        receipt?.summary
    }

    private var settingsURL: URL {
        project.appendingPathComponent(".conceptstudio/cockpit/controls.json")
    }

    private var receiptURL: URL {
        CockpitReceipt.fileURL(in: project)
    }

    nonisolated static func movieName(id: UUID, ext: String, index: Int) -> String {
        let basename = index == 0 ? id.uuidString : "\(id.uuidString)-\(index + 1)"
        return basename + "." + ext
    }

    func movieURL(id: UUID, ext: String, index: Int = 0) -> URL {
        project.appendingPathComponent("renders/cockpit")
            .appendingPathComponent(Self.movieName(id: id, ext: ext, index: index))
    }

    private func setGraph(_ graph: H3CockpitGraph) {
        self.graph = graph
        inputs = graph.defaults
    }

    private var projectPresetURL: URL {
        project.appendingPathComponent(".conceptstudio/cockpit/preset.json")
    }

    func installGraph(_ sources: [URL]) {
        guard !working, !hasPending, !demo else { return }
        do {
            try setGraph(H3CockpitGraph.install(from: sources, to: projectPresetURL))
            edits = ["defaultSource": .string("project")]
            try persistEdits()
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    func restoreBuiltIn() {
        guard !working, !hasPending else { return }
        do {
            try setGraph(H3CockpitGraph.bundled())
            edits = ["defaultSource": .string("bundled")]
            try persistEdits()
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    func render(queued: ComputeJob? = nil) {
        guard !demo, !loadingServer, !working, !hasPending, let inputs, let graph else { return }
        do {
            let (url, client) = try connection()
            let (stage, prompt) = try captureRender(queued, at: url, inputs: inputs, graph: graph)
            if let existing = try readReceipt(), existing.isPending {
                receipt = existing
                throw StudioError.message("Check the existing take before submitting another.")
            }
            // Persist the attempt before the POST. A reopened project can see it while the reply is in flight.
            let id = try queueRender()
            try admitRender(id, at: url)
            let lease = managedRental?.readyForManagedRender(url) == true ? managedRental?.renderLease : nil
            let attempt = CockpitReceipt.attempt(id, at: url, stage: stage, prompt: prompt, lease: lease)
            do { try save(attempt) } catch {
                try updateRender(id, .failed, detail: error.localizedDescription)
                throw error
            }
            receipt = attempt
            preferences.set(url.absoluteString, forKey: Self.serverKey)
            start("Submitting take…") {
                if self.session === URLSession.shared {
                    await H3CockpitCompletion.prepareNotifications(enabled: attempt.notify == true)
                }
                do {
                    try await self.prepareRender(id, at: url)
                    try await self.approveRender(id, at: url)
                    try Task.checkCancellation()
                    try self.updateRender(id, .unknown, detail: "Waiting for ComfyUI to confirm.")
                } catch {
                    try self.removeReceipt()
                    try self.failUnsubmittedRender(id, error: error)
                    throw error
                }
                let submission: CockpitSubmission
                do {
                    submission = try await client.submit(graph: prompt, clientID: attempt.takeID)
                } catch let rejection as CockpitPromptRejection {
                    try self.requireCurrent(attempt)
                    try self.updateRender(id, .failed, detail: rejection.localizedDescription)
                    try self.removeReceipt()
                    attempt.recordEnd(.failed)
                    throw rejection
                } catch {
                    guard !self.detached, !Task.isCancelled else { throw error }
                    self.status = "Looking for the submitted take…"
                    guard let id = try? await client.recoverPromptID(clientID: attempt.takeID) else {
                        throw StudioError.message(error.localizedDescription + " Use Check Take to look for it again.")
                    }
                    submission = CockpitSubmission(id: id, warning: nil)
                }
                let job = try self.rememberSubmission(submission, for: attempt)
                if !self.detached { try await self.follow(job, client: client) }
            }
        } catch { problem = error.localizedDescription }
    }

    func resume() {
        guard !demo, !working, hasPending, receipt?.queue == nil else { return }
        do {
            receipt = try readReceipt()
            guard let job = receipt, hasPending else { status = ""; return }
            let (url, client) = try connection()
            guard url == job.server else {
                throw StudioError.message("Enter the ComfyUI URL used for this take to check its result.")
            }
            start("Checking take…") {
                try self.requireCurrent(job)
                if job.promptID != nil {
                    try await self.follow(job, client: client)
                    return
                }
                guard let id = try await client.recoverPromptID(clientID: job.takeID) else {
                    throw StudioError.message(
                        "ComfyUI has no matching take in its queue or history yet. "
                            + "Check again before starting another render."
                    )
                }
                let recovered = try self.rememberSubmission(CockpitSubmission(id: id, warning: nil), for: job)
                try await self.follow(recovered, client: client)
            }
        } catch { problem = error.localizedDescription }
    }

    func rememberSubmission(
        _ submission: CockpitSubmission,
        for attempt: CockpitReceipt
    ) throws -> CockpitReceipt {
        guard var job = try readReceipt(), job.takeID == attempt.takeID else { throw CancellationError() }
        if job.promptID == nil {
            job.promptID = submission.id
            job.submissionWarning = submission.warning
            try save(job)
            StudioTelemetry.shared.record(.renderSubmitted(route: job.telemetryRoute ?? .other))
            if let stage = job.stage { advanceCounters(for: stage) }
        }
        try updateRender(job.takeID, .submitted, promptID: job.promptID)
        receipt = job
        return job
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
                guard !Task.isCancelled else { return }
                StudioTelemetry.shared.record(.operationFailed(operation: .render, error: .init(error)))
                DevTrace.shared.failure("render", error)
                problem = error.localizedDescription
            }
        }
    }

    private func follow(_ job: CockpitReceipt, client: CockpitComfyClient) async throws {
        guard let promptID = job.promptID else { return }
        status = "Waiting for ComfyUI to finish the take…"
        if session === URLSession.shared, job.stage != nil { liveFeed.start(
            server: job.server,
            clientID: job.takeID,
            promptID: promptID
        ) }
        defer { liveFeed.stop() }
        while !detached {
            try Task.checkCancellation()
            switch try await client.history(
                promptID: promptID,
                outputNode: (job.stage ?? .all).outputNodeID,
                validating: job.validating == true,
                keepStageOutputs: true
            ) {
            case .pending: try await Task.sleep(for: .seconds(3))
            case let .partial(files, reason, runNumber):
                try await finish(job, .failed, files: files, summary: reason, client: client, runNumber: runNumber)
                problem = [reason, job.submissionWarning].compactMap(\.self).joined(separator: "\n")
                return
            case let .failed(reason):
                try requireCurrent(job)
                try updateRender(job.takeID, .failed, detail: reason)
                try removeReceipt()
                job.recordEnd(.failed)
                throw StudioError.message([reason, job.submissionWarning].compactMap(\.self).joined(separator: "\n"))
            case let .completed(output):
                try await finish(job, files: [output], summary: "", client: client)
                return
            case let .stageOutput(files, message, runNumber):
                try await finish(job, files: files, summary: message, client: client, runNumber: runNumber)
                return
            }
        }
    }

    private func finish(
        _ job: CockpitReceipt, _ outcome: TelemetryOutcome = .succeeded,
        files: [CockpitComfyMovie],
        summary: String,
        client: CockpitComfyClient,
        runNumber: Int? = nil
    ) async throws {
        try updateRender(job.takeID, .collecting)
        var finished = job
        var extensions: [String] = []
        for (index, file) in files.enumerated() {
            status = "Saving result \(index + 1) of \(files.count)…"
            let ext = (file.filename as NSString).pathExtension.lowercased()
            let destination = movieURL(id: job.takeID, ext: ext, index: index)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if !FileManager.default.fileExists(atPath: destination.path) { try await client.download(
                file,
                to: destination
            ) }
            extensions.append(ext)
        }
        finished.outputExtensions = extensions
        let report = [job.submissionWarning, summary.isEmpty ? nil : summary].compactMap(\.self).joined(separator: "\n")
        finished.summary = report.isEmpty ? nil : report
        if let warning = job.submissionWarning { problem = warning }
        try requireCurrent(job)
        if let runNumber, let field = fieldsByID["15.run_number"],
           value(forID: "runNumberBehavior")?.stringValue == "fixed" {
            setValue(.int(runNumber), for: field)
        }
        try save(finished)
        job.recordEnd(outcome)
        receipt = finished
        try updateRender(job.takeID, .done, detail: finished.summary ?? "Saved in renders/cockpit.")
        status = extensions.isEmpty ? "Stage finished on the pod." : "Saved in renders/cockpit."
        if session === URLSession.shared {
            await H3CockpitCompletion.announce(notifications: job.notify == true, sound: job.chime == true)
        }
    }

    private func requireCurrent(_ job: CockpitReceipt) throws {
        guard try readReceipt()?.takeID == job.takeID else { throw CancellationError() }
    }

    func readReceipt() throws -> CockpitReceipt? {
        try CockpitReceipt.read(in: project)
    }

    func save(_ receipt: CockpitReceipt) throws {
        try AtomicFile.write(JSONEncoder().encode(receipt), to: receiptURL)
    }

    func removeReceipt() throws {
        if FileManager.default.fileExists(atPath: receiptURL.path) {
            try FileManager.default.removeItem(at: receiptURL)
        }
        receipt = nil
    }

    func pause() {
        if promptID != nil { task?.cancel() }
    }

    func forget() {
        guard !working, hasPending, let job = receipt, job.queue == nil else { return }
        do {
            try requireCurrent(job)
            // Close the take's Compute job first: without the receipt nothing could reconcile it, and an open job
            // would hold the GPU slot and block the whole queue.
            if computeJobs?.records.contains(where: { $0.id == job.takeID && $0.state.occupiesGPU }) == true {
                try computeJobs?.update(
                    job.takeID, state: .failed, detail: "Tracking ended on this Mac; outputs were not collected."
                )
            }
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

extension H3CockpitRun {
    var stage: H3CockpitGraph.Stage {
        edits["stage"]?.stringValue.flatMap(H3CockpitGraph.Stage.init(rawValue:)) ?? .all
    }

    func selectStage(_ stage: H3CockpitGraph.Stage) {
        if let field = fieldsByID["stage"] { setValue(.string(stage.rawValue), for: field) }
    }

    var branches: Set<H3CockpitGraph.Branch> {
        Set(H3CockpitGraph.Branch.allCases.filter { branch in
            edits[branch.rawValue]?.boolValue ?? (graph?.savedBranches ?? H3CockpitGraph.defaultBranches)
                .contains(branch)
        })
    }

    var overrides: H3CockpitGraph.Overrides {
        var result: H3CockpitGraph.Overrides = [:]
        for (id, value) in edits {
            if let address = fieldsByID[id]?.address { result[address] = value }
        }
        return result
    }

    func value(for field: H3CockpitField) -> JSONValue? {
        if let address = field.address { return graph?.value(at: address, overrides: overrides) }
        if field.id == "gptImage", stage == .gptImageOnly { return .bool(true) }
        if let edited = edits[field.id] { return edited }
        if field.kind == .stage { return .string(stage.rawValue) }
        if field.kind == .branch { return .bool(branches.contains { $0.rawValue == field.id }) }
        if field.id.hasSuffix("Behavior") { return .string("fixed") }
        return nil
    }

    func field(_ id: String) -> H3CockpitField? {
        fieldsByID[id]
    }

    func isVisible(_ field: H3CockpitField) -> Bool {
        (field.conditions ?? []).allSatisfy { $0.matches(value(forID: $0.field)) }
    }

    func value(forID id: String) -> JSONValue? {
        fieldsByID[id].flatMap(value(for:))
    }

    func connectedDefaults(at address: H3CockpitFieldAddress, choice: String) -> JSONObject? {
        guard connectedServer == server, let node = H3CockpitGraph.stationNodeClasses[address.node] else { return nil }
        return serverChoices.variants[node]?[address.input]?[choice]
    }

    func setValue(_ newValue: JSONValue, for field: H3CockpitField) {
        if field.kind == .choice, value(for: field) != newValue {
            // Switching presets selects its own dependent values, even before the pod inventory is loaded.
            for key in Array(edits.keys) where key.hasPrefix(field.id + ".") {
                edits.removeValue(forKey: key)
            }
            if let address = field.address, let choice = newValue.stringValue,
               let saved = connectedDefaults(at: address, choice: choice) {
                for (key, defaultValue) in saved.pairs {
                    edits[field.id + "." + key] = defaultValue
                }
            }
        }
        edits[field.id] = newValue
        if let address = field.address, ["155.loras", "155.text"].contains(field.id), let graph {
            do {
                let pair = try graph.coupledLoRAValues(at: address, value: newValue, overrides: overrides)
                for (key, synced) in pair {
                    edits[key.node + "." + key.input] = synced
                }
                problem = ""
            } catch {
                problem = error.localizedDescription
            }
        }
        if ["sparseAttention", "flexAttention"].contains(field.id), let enabled = newValue.boolValue {
            edits[field.id == "sparseAttention" ? "flexAttention" : "sparseAttention"] = .bool(!enabled)
        }
        applyCoreValue(newValue, to: field)
        do { try persistEdits() } catch { problem = error.localizedDescription }
    }

    private func persistEdits() throws {
        // A controls file this version could not read is never written over.
        if FileManager.default.fileExists(atPath: settingsURL.path),
           (try? JSONValue(parsing: Data(contentsOf: settingsURL)).objectValue) == nil {
            throw StudioError.message("The saved Cockpit controls could not be read, so they were left as they are.")
        }
        try AtomicFile.write(
            JSONValue.object(JSONObject(edits.map { ($0.key, $0.value) })).pythonDumpsData(),
            to: settingsURL
        )
    }

    private func applyCoreValue(_ value: JSONValue, to field: H3CockpitField) {
        switch field.id {
        case "127.scene": if let text = value.stringValue { inputs?.scene = text }
        case "18.seconds": if let seconds = value.doubleValue { inputs?.seconds = seconds }
        case "27.shot_count": if let count = value.intValue { inputs?.shotCount = count }
        case "15.seed": if let seed = value.intValue { inputs?.seed = seed }
        default: break
        }
    }

    private func advanceCounters(for stage: H3CockpitGraph.Stage) {
        guard stage != .gptImageOnly else { return }
        let keys = [("seedBehavior", "15.seed"), ("crfBehavior", "15.crf"), ("runNumberBehavior", "15.run_number")]
        for (behavior, id) in keys {
            guard behavior != "seedBehavior" || stage.generates,
                  let policy = value(forID: behavior)?.stringValue, policy != "fixed",
                  let field = catalog?.fields.first(where: { $0.id == id }),
                  let current = value(for: field)?.intValue else { continue }
            let low = Int(exactly: field.minimum ?? 0) ?? 0
            let high = Int(exactly: field.maximum ?? Double(Int.max)) ?? Int.max
            let next: Int
            switch policy {
            case "increment": next = current >= high ? low : current + 1
            case "decrement": next = current <= low ? high : current - 1
            case "randomize": next = Int.random(in: low ... high)
            default: continue
            }
            setValue(.int(next), for: field)
        }
    }

    func selectServerless() {
        managedRental?.selectExistingServer("", for: self)
        server = ""
        connectedServer = nil
        preferences.removeObject(forKey: Self.serverKey)
        problem = ""
    }

    private func savedCockpitFiles(matching regex: Regex<Substring>) -> [String] {
        guard let folder = ReferenceAssetPaths.confinedURL(
            relativePath: ".conceptstudio/cockpit/inputs", in: project
        ), let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.filter { $0.wholeMatch(of: regex) != nil }.sorted()
    }

    func choices(for field: H3CockpitField) -> [String] {
        if usesCockpitQueue, let address = field.address {
            if field.id == "41.unet_name" {
                let name = try? H3CockpitGraph.bundled().value(at: address)?.stringValue
                return [name, ShotPlan.referenceCheckpoint].compactMap { $0 }
            }
            if address.node == "192", address.input.hasPrefix("item_") {
                let packs = savedCockpitFiles(matching: /[0-9a-f]{64}\.references\.safetensors/)
                return ["(none)"] + packs.map { "refpack: conceptstudio/" + $0 }
            }
            if [.image, .audio, .video].contains(field.kind) {
                let extensions = CockpitServerlessRequest.mediaExtensions(address.input)
                return savedCockpitFiles(matching: /[0-9a-f]{64}\.[a-z0-9]+/).filter {
                    extensions.contains(($0 as NSString).pathExtension)
                }
            }
            if field.kind == .modelFile, let value = try? H3CockpitGraph.bundled().value(at: address)?.stringValue {
                return [value]
            }
        }
        if connectedServer == server, let address = field.address,
           let name = H3CockpitGraph.stationNodeClasses[address.node] {
            if let choices = serverChoices.options[name]?[address.input], !choices.isEmpty { return choices }
            let parts = address.input.split(separator: ".", maxSplits: 1).map(String.init)
            if parts.count == 2, let selected = value(forID: address.node + "." + parts[0])?.stringValue,
               let choices = serverChoices.variantOptions[name]?[parts[0]]?[selected]?[parts[1]], !choices.isEmpty {
                return choices
            }
        }
        return field.options ?? []
    }

    func connect() async {
        guard !demo, !loadingServer else { return }
        loadingServer = true
        defer { loadingServer = false }
        do {
            let address = server
            let (url, client) = try connection()
            let inventory = try await client.installedChoices(classes: Set(H3CockpitGraph.stationNodeClasses.values))
            guard address == server, !detached else { return }
            guard !inventory.options.isEmpty
            else { throw StudioError.message("The server did not report any Cockpit nodes. Check the ComfyUI URL.")
            }
            serverChoices = inventory
            connectedServer = address
            preferences.set(url.absoluteString, forKey: Self.serverKey)
            problem = ""
        } catch { connectedServer = nil; problem = error.localizedDescription }
    }

    func disconnectRemovedEndpoint(_ endpoint: URL) {
        let address = endpoint.absoluteString
        if connectedServer == address { connectedServer = nil }
        if server == address, pendingServer != address { server = "" }
    }

    func upload(_ file: URL, for field: H3CockpitField) async {
        guard !demo, !working, !loadingServer else { return }
        loadingServer = true
        defer { loadingServer = false }
        do {
            let address = server
            let (_, client) = try connection()
            let name = try await client.uploadInput(file)
            guard address == server, !detached else { return }
            if connectedServer == address, let socket = field.address,
               let node = H3CockpitGraph.stationNodeClasses[socket.node],
               !choices(for: field).contains(name) {
                serverChoices.options[node, default: [:]][socket.input, default: []].append(name)
            }
            setValue(.string(name), for: field)
            problem = ""
        } catch { problem = error.localizedDescription }
    }
}
