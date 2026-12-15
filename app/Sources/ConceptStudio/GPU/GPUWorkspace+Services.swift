import ConceptCore
import Foundation

extension GPUWorkspace {
    /// Clients can retain a pod service URL across awaits. Recheck the pod at every request. These
    /// calls carry the agent token to the pod's own host, which never redirects, so refuse redirects.
    func serviceTransport(_ transport: any HTTPTransport) -> any HTTPTransport {
        let revision = agentStartRevision
        return PodServiceTransport(transport: transport.refusingRedirects()) { [weak self] in
            guard let self else { throw CancellationError() }
            if podImageRefused { throw StudioError.message(Self.refusedPodImageMessage) }
            try requireCurrentAgentStart(revision)
        }
    }

    /// Waits until the service has exited. `whileWaiting` runs after each check that finds it still running.
    func waitForService(
        _ name: String, allowStopped: Bool = false, runID: String? = nil, whileWaiting: (() async -> Void)? = nil
    ) async throws {
        guard let agent else {
            if let runID { throw StudioError.message("The cloud GPU disconnected during run \(runID).") }
            return
        }
        while true {
            try Task.checkCancellation()
            let services = try await agent.services()
            updateServiceState(services)
            let service = services.first(where: { $0.name == name })
            if let runID, service?.runID != runID {
                throw StudioError.message("The cloud GPU no longer reports \(name) for run \(runID).")
            }
            if let service, !service.active {
                guard service.state == "exited" || (allowStopped && service.state == "stopped") else {
                    throw StudioError
                        .message("\(name) did not finish. Read its logs and retry after correcting the cause.")
                }
                return
            }
            await whileWaiting?()
            try await Task.sleep(for: .seconds(demoMode ? 0.1 : 2))
        }
    }

    nonisolated static let serviceTitles = [
        "comfy": "ComfyUI",
        "vllm": "The caption server",
        "tensorboard": "TensorBoard",
        "cleanup-datasets": "Dataset cleanup",
        "pull-dataset": "Training data preparation",
        "push-lora": "Hugging Face model publishing",
        "trainer-aitoolkit": "AI Toolkit training",
        "trainer-ltx": "LTX training",
        "trainer-musubi": "musubi training",
        "generate-aitoolkit": "AI Toolkit generation",
        "generate-ltx": "LTX generation",
        "generate-musubi": "musubi generation",
        "draw-regularization": "Regularisation image generation",
        "upscale-media": "SeedVR2 upscaling",
        "build-reference-asset": "Reference asset builder",
    ]

    /// The same explanation gates the visible action and its preflight before any inputs are sent.
    func serviceUnavailableReason(_ name: String) -> String? {
        guard hasRunningPod else { return "Rent a cloud GPU for this task first." }
        if podImageRefused { return Self.refusedPodImageMessage }
        guard let serviceInventory else { return "Waiting for the cloud GPU to report its installed tools." }
        let title = Self.serviceTitles[name] ?? name
        let recovery = name == "vllm"
            ? "Use hosted captioning, or choose Automatic in Advanced settings and rent from Captioning."
            : "Choose Automatic in Advanced settings and rent a GPU for this task."
        let missing = "\(title) is not installed on this cloud GPU. " + recovery
        guard let service = serviceInventory.first(where: { $0.name == name }) else { return missing }
        guard let available = service.available else {
            return "This GPU image cannot report whether \(title.lowercased()) is installed. "
                + "Rent a cloud GPU with the current image."
        }
        guard available else { return missing }
        return hubTokenUnavailableReason(name, service: service)
    }

    func unavailableServicesReason(_ names: [String]) -> String? {
        names.lazy.compactMap { self.serviceUnavailableReason($0) }.first
    }

    @discardableResult
    func requireServices(_ names: [String], from agent: any PodAgent) async throws -> [AgentService] {
        let revision = agentStartRevision
        let services = try await agent.services()
        try noteAgentReady(for: revision)
        updateServiceState(services)
        if let reason = unavailableServicesReason(names) { throw StudioError.message(reason) }
        return services
    }

    func updateServiceState(_ services: [AgentService]) {
        serviceInventory = services
        if let id = pod?.id {
            do {
                for service in services where service.active {
                    if let remoteID = service.runID { try computeJobs?.observeActive(podID: id, remoteID: remoteID) }
                }
            } catch { failure = error.localizedDescription }
        }
        computeJobs?.ready()
        lastServiceReportAt = billingDate()
        saved?.lastServiceReportAt = lastServiceReportAt
        captionServerActive = services.contains { $0.name == "vllm" && $0.active }
        captionServerInstalled = services.first { $0.name == "vllm" }?.available == true
    }

    /// GPU work also keeps the requested caption model running on a separate GPU.
    var retainedCaptionServices: [String] {
        keepCaptionServer && (pod?.gpu.count ?? 0) > 1 ? ["vllm"] : []
    }

    var upscaleServices: [String] {
        ["upscale-media"] + retainedCaptionServices
    }

    var referenceAssetServices: [String] {
        ["build-reference-asset"] + retainedCaptionServices
    }

    func generationServices(_ trainer: String) -> [String] {
        ["generate-\(trainer)"] + retainedCaptionServices
    }

    func generationUnavailableReason(_ trainer: String) -> String? {
        unavailableServicesReason(generationServices(trainer))
    }

    var trainingServices: [String] {
        var names = ["trainer-\(trainer)", "pull-dataset"]
        if usesRegularization, !ownRegularizationImages { names.append("draw-regularization") }
        return names + retainedCaptionServices
    }

    var trainingUnavailableReason: String? {
        fittingTrainingIssue ?? unavailableServicesReason(trainingServices)
    }

    func resumeServices(_ run: TrainingRun) -> [String] {
        var names = ["trainer-\(run.trainer)"]
        if run.localInputDigest != nil { names.append("pull-dataset") }
        return names + retainedCaptionServices
    }

    func resumeUnavailableReason(_ run: TrainingRun) -> String? {
        unavailableServicesReason(resumeServices(run))
    }

    func reportUnavailableReason(_ trainer: String) -> String? {
        unavailableServicesReason(["generate-\(trainer)", "vllm"])
    }
}

private struct PodServiceTransport: HTTPTransport {
    let transport: any HTTPTransport
    let checkPod: @MainActor @Sendable () throws -> Void

    @MainActor
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try checkPod()
        let response = try await transport.send(request)
        try checkPod()
        return response
    }

    func refusingRedirects(timeout: TimeInterval?) -> any HTTPTransport {
        PodServiceTransport(transport: transport.refusingRedirects(timeout: timeout), checkPod: checkPod)
    }
}
