import ConceptCore
import Foundation

/// vLLM launch settings for the caption server on GPU 0.
struct CaptionServerSettings: Equatable {
    let maxModelLen: Int
    let maxNumSeqs: Int
    let gpuMemoryUtilization: Double
    let extraArgs: [String]

    func params(model: String) -> JSONObject {
        [
            "model": .string(model), "max_model_len": .int(maxModelLen), "max_num_seqs": .int(maxNumSeqs),
            "gpu_memory_utilization": .double(gpuMemoryUtilization),
            "extra_args": .array(extraArgs.map(JSONValue.string)),
        ]
    }
}

extension GPUWorkspace {
    /// Caption launch recipes verified on 32 GB RTX PRO 4500 pods. CapQwen served four concurrent
    /// requests on 2026-10-22; the earlier 8B recipe remains the fallback for custom model choices.
    nonisolated static let measuredCaptionServers: [String: CaptionServerSettings] = [
        ProviderChoices.defaultSelfHostedModel: CaptionServerSettings(
            maxModelLen: 16384, maxNumSeqs: 4, gpuMemoryUtilization: 0.90,
            extraArgs: ["--enforce-eager", "--max-num-batched-tokens=4096"]
        ),
        "Qwen/Qwen3-VL-8B-Instruct": fallbackCaptionServer,
    ]

    /// The Qwen3-VL-8B row, which a model without a measured row starts with.
    nonisolated static let fallbackCaptionServer = CaptionServerSettings(
        maxModelLen: 16384, maxNumSeqs: 2, gpuMemoryUtilization: 0.85,
        extraArgs: ["--enforce-eager", "--max-num-batched-tokens=4096"]
    )

    /// Where `captionModel` is remembered between launches.
    static let captionModelKey = "ConceptStudio.selfHostedCaptionModel"

    static func rememberedCaptionModel(_ preferences: UserDefaults) -> String? {
        preferences.string(forKey: captionModelKey).flatMap { $0.isBlank ? nil : $0 }
    }

    nonisolated static func captionServerSettings(for model: String) -> CaptionServerSettings {
        measuredCaptionServers[model] ?? fallbackCaptionServer
    }

    var captionStartParams: JSONObject {
        Self.captionServerSettings(for: captionModel).params(model: captionModel)
    }

    func updateTrainingService(_ services: [AgentService]) {
        guard let state = services.first(where: { $0.name.hasPrefix("trainer-") && $0.active })
            ?? services.first(where: { $0.name == "trainer-\(trainer)" }) else { return }
        if state.active { trainer = String(state.name.dropFirst("trainer-".count)) }
        if let id = state.runID { runID = id }
        if !runID.isEmpty { trainingState = state.state }
    }

    private func checkedRunBudget() throws -> Double {
        guard runBudget.isFinite, runBudget > 0 else {
            throw StudioError.message("Choose a positive budget for this training run before preparing its inputs.")
        }
        return runBudget
    }

    /// Starts a run on the rented computer. `output` is the open project's training destination: a
    /// non-empty repo with a Hub token pushes the LoRA there on finish; otherwise it is saved to the project.
    func train(
        datasetRepo: String,
        output: HubDestination = HubDestination(),
        captureLocal: (@MainActor () async throws -> LocalTrainingDataset)? = nil,
        regularizationCaptioning: (@MainActor ([String]) throws -> RegularizationCaptioning)? = nil
    ) async {
        if let issue = fittingTrainingIssue { failure = issue; return }
        guard await reviewSelectedTrainingLicence() else { return }
        if await queueTrainingSwap(datasetRepo: datasetRepo, output: output, captureLocal: captureLocal) { return }
        await perform(operation: .training) {
            guard let agent = self.agent, self.hasRunningPod else {
                throw StudioError.message("Rent a cloud GPU first, then return here.")
            }
            let origin = self.projectFolder, revisionAtStart = self.agentStartRevision
            let dataset = self.nextTrainingID
            let cap = try self.checkedRunBudget()
            let preparationStart = self.estimatedPodCost
            let selectedTrainer = self.trainer, selectedModel = self.baseModel
            let plan = try await self.preflightNewRun(agent)
            let captioning = try self.captioningForRegularization(regularizationCaptioning)
            if captioning?.usesPodCaptionServer == true,
               let reason = self.serviceUnavailableReason("vllm") { throw StudioError.message(reason) }
            let local = try await self.trainingInputsForCompute(run: dataset, capture: captureLocal)
            defer { local?.remove() }
            try self.verifyPreparedModel(trainer: selectedTrainer, model: selectedModel)
            let computeJob = try await self.admitComputeTraining(datasetRepo, output: output, local: local, id: dataset)
            defer { self.finishComputePreparation(computeJob) }
            let previous = self.computeJobs?.records.first { $0.id == computeJob }?.baseline
            let baseline = min(preparationStart, previous ?? preparationStart)
            let repeated = self.publishedRepeatRun
            let repo = repeated?.datasetRepo ?? datasetRepo
            let revision = repeated.map(\.datasetRevision)
                ?? (self.datasetRevision.isEmpty ? nil : self.datasetRevision)
            let media = local?.media ?? self.nextTrainingMedia
            let containsVideo = media.containsVideo
            let inputFacts = (profile: self.profile, triggers: self.triggerWords, video: containsVideo)
            let items = local?.itemCount ?? self.publishedRepeatItemCount ?? self.datasetItemCount
            try self.validateTrainingSettings(
                local: local != nil, repo: repo, containsVideo: containsVideo, items: items
            )
            var params = self.trainingParams(dataset: dataset, inputFacts: inputFacts, items: items)
            try await self.requireStopTime(params: params, media: media, budget: (cap, baseline))
            let initialization = try self.trainingInitialization()
            let reportGroupID: String? = if self.reportUnavailableReason(selectedTrainer) == nil {
                try await self.prepareTrainingReport()
            } else { nil }
            try self.verifyTrainingOrigin(origin, revision: revisionAtStart)
            params = self.trainingParams(dataset: dataset, inputFacts: inputFacts, items: items)
            self.plan = plan
            params = self.admitNewRun(
                dataset, params: params, repo: repo, local: local, revision: revision,
                budget: (cap, baseline), inputs: (media, items), output: output
            )
            self.attachTrainingReport(runID: dataset, groupID: reportGroupID)
            let destination = self.result?.destination ?? .download
            var trainerStartAttempted = false
            defer { if !trainerStartAttempted { self.finishFailedPreparation() } }
            try await self.requireJobProtection(computeJob, remoteID: dataset)
            try await self.installTrainingDataset(local, repo: repo, revision: revision, name: dataset, agent: agent)
            if let initialization { params["initialization"] = try await .object(initialization.upload(to: agent)) }
            params = try await self.captionedRegularization(params, plan: plan, captioning: captioning, agent: agent)
            try await self.prepareCaptionServerForTraining(agent, plan: plan)
            self.historyRunID = self.runID
            let service = "trainer-\(selectedTrainer)"
            let startParams = try await self.paramsWithFreshHubToken(params, service: service, agent: agent)
            try Task.checkCancellation()
            try self.checkCurrentRunBudget()
            try self.verifyTrainingOrigin(origin, revision: revisionAtStart)
            trainerStartAttempted = true
            try await self.startComputeService(
                service,
                agent: agent,
                gpus: plan.train?.gpus ?? [],
                params: startParams,
                job: computeJob
            )
            try self.confirmTrainerStart(revision: revisionAtStart, job: computeJob)
            self.persist(); self.persistResult()
            await self.recordNewTrainingRun(
                agent, datasetRepo: local == nil ? repo : "", params: params, localInputDigest: local?.digest
            )
            try await self.startRunMonitor(agent)
            self.trainingState = "running"
            self.lastActivity = Date()
            self.message = self.trainingStartedMessage(destination, output: output)
        }
    }

    private func queueTrainingSwap(
        datasetRepo: String,
        output: HubDestination,
        captureLocal: (@MainActor () async throws -> LocalTrainingDataset)?
    ) async -> Bool {
        guard needsTrainingImageSwap else { return false }
        do {
            let local = try await currentLocalDataset(capture: captureLocal)
            defer { local?.remove() }
            _ = try await admitComputeTraining(datasetRepo, output: output, local: local, id: nextTrainingID)
        } catch is ComputeJobWaiting { message = "Training queued in Compute." } catch {
            failure = error.localizedDescription
        }
        return true
    }

    private func verifyPreparedModel(trainer: String, model: String) throws {
        guard self.trainer == trainer, baseModel == model else {
            throw StudioError.message("The training model changed during input preparation. "
                + "Check the selected model and start again; no training was submitted.")
        }
    }

    func confirmTrainerStart(revision: Int, job: UUID?) throws {
        try requireCurrentAgentStart(revision)
        result?.reportedAttempt = .started(billingDate())
        try updateComputeJob(job, .submitted)
    }

    private func startRunMonitor(_ agent: any PodAgent) async throws {
        let services = try await agent.services()
        updateServiceState(services)
        if serviceUnavailableReason("tensorboard") == nil,
           !services.contains(where: { $0.name == "tensorboard" && $0.active }) {
            try await agent.start("tensorboard", gpus: [], params: ["logdir": .string("/workspace/runs")])
        }
    }

    private func preflightNewRun(_ agent: any PodAgent) async throws -> TrainingPlan {
        try checkModelDownloadsWithoutHubToken()
        try validateNextRunGuidance(containsVideo: trainingDatasetContainsVideo)
        let plan = try await agent.plan()
        try await verifyGPUMemory(agent, gpus: plan.train?.gpus ?? [], row: effectiveModelRow)
        let servicesBeforeStart = try await requireServices(trainingServices, from: agent)
        try confirmAvailableComputeServices(servicesBeforeStart)
        guard !servicesBeforeStart.contains(where: { $0.active && ($0.name.hasPrefix("trainer-")
                || $0.name.hasPrefix("generate-")) }) else {
            throw StudioError.message("A training run is active. Stop it before starting another.")
        }
        return plan
    }

    private func validateTrainingSettings(local: Bool, repo: String, containsVideo: Bool, items: Int) throws {
        let row = effectiveModelRow
        guard nativeRecipe == nil || nativeRecipeHook != nil else {
            throw StudioError.message("This imported recipe is for \(nativeRecipeName). Choose another training model "
                + "to clear it before using a different base model.")
        }
        guard !triggerWords.split(whereSeparator: { $0 == "," || $0.isWhitespace }).isEmpty else {
            throw StudioError.message("Define a concept and its trigger in Concepts before starting training.")
        }
        guard local || !repo.isEmpty, steps > 0, rank > 0, !baseModel.isEmpty,
              !trainingResolutions.isEmpty, trainingResolutions.allSatisfy(resolutionChoices.contains) else {
            throw StudioError.message("Prepare your dataset and choose a model with positive training steps and rank.")
        }
        guard !containsVideo || row.video != nil else {
            let capable = ModelTable.sentenceList(modelTable.videoRows.map(\.shortName), conjunction: "or")
            throw StudioError.message(
                "\(row.shortName) image training does not accept video clips. Choose \(capable) training."
            )
        }
        try validateNextRunGuidance(containsVideo: containsVideo)
        guard seed >= 0, learningRate.isFinite, learningRate > 0, learningRate <= 1,
              alpha > 0, batchSize > 0, accumulation > 0 else {
            throw StudioError.message("Choose positive training values and a nonnegative seed.")
        }
        let checkpointsValid = !row.recipe.checkpoints.editable || (checkpointEvery > 0 && checkpointRetention >= 0
            && ["float16", "float32", "bfloat16", "fp16", "fp32", "bf16"].contains(checkpointPrecision))
        let guidanceValid = nativeRecipeHook?.validGuidanceTarget(guidanceTarget) ?? true
        guard checkpointsValid, guidanceValid else {
            throw StudioError.message("Choose a positive checkpoint interval, retention of zero or more, "
                + "a supported saved precision and guidance target from 0 to 20 (or a two-value range).")
        }
        guard row.recipe.lengthUnit == .steps || items > 0 else {
            throw StudioError.message("Training length in epochs needs the number of included images and clips. "
                + "Open the project that holds them.")
        }
        try validateTrainerSettings()
        try validateTrainingAids()
        guard !resultNeedsSaving else {
            throw StudioError.message("Retrieve pending trained models or generated outputs before starting a run.")
        }
    }

    private func admitNewRun(
        _ id: String, params: JSONObject, repo: String, local: LocalTrainingDataset?, revision: String?,
        budget: (cap: Double, baseline: Double), inputs: (media: TrainingMedia, items: Int), output: HubDestination
    ) -> JSONObject {
        var params = params
        runID = id
        let destination: TrainingResult.Destination = canPushToHub && !output.repo.isEmpty
            && serviceUnavailableReason("push-lora") == nil ? .hub : .download
        if destination == .hub {
            params["hub"] = .object([
                "repo_id": .string(output.repo), "private": .bool(output.isPrivate),
                "push_on_finish": .bool(!usesHubOAuth),
            ])
        }
        points = []
        regularizationProgress = nil
        datasetContainsVideo = inputs.media.containsVideo
        datasetMedia = inputs.media
        datasetRevision = local == nil ? (revision ?? "") : ""
        result = TrainingResult(
            runID: id,
            outputRepo: output.repo,
            isPrivate: output.isPrivate,
            destination: destination,
            volumeID: currentVolumeID,
            state: .training
        )
        trainingState = "Preparing inputs"
        recordStartedRun(
            datasetRepo: local == nil ? repo : "",
            params: params,
            resumed: false,
            localInputDigest: local?.digest,
            itemCount: inputs.items,
            media: inputs.media,
            budget: budget.cap,
            baseline: budget.baseline
        )
        persist()
        persistResult()
        return params
    }

    /// The default destination for a project signed in to Hugging Face with none chosen:
    /// `<account>/<project>-lora`. Nil without a token or when the account cannot be read; the result
    /// is then downloaded into the project, as for a user without a Hub account.
    func suggestedOutputRepo() async throws -> String? {
        guard !demoMode, hasHubCredential, let projectFolder,
              let url = URL(string: "https://huggingface.co/api/whoami-v2") else { return nil }
        // Asked as Start is pressed: the idle stop must not take the computer while this answers.
        beginAppWork()
        defer { endAppWork() }
        var request = URLRequest(url: url, timeoutInterval: 20)
        try await request.setValue("Bearer \(freshHubToken())", forHTTPHeaderField: "Authorization")
        let response = try? await transport.send(request)
        try Task.checkCancellation()
        guard let response, response.status == 200,
              let account = try? JSONValue(parsing: response.body).objectValue?["name"]?.stringValue,
              !account.isEmpty, !account.contains("/") else {
            if usesHubOAuth {
                throw StudioError.message("Hugging Face could not read your account. "
                    + "Check your Hugging Face connection in Settings and try again.")
            }
            return nil
        }
        return "\(account)/\(Self.repoName(project: projectFolder.lastPathComponent))"
    }

    /// A Hub model name from the project folder: letters, digits, `-`, `_` and `.`, ending in `-lora`.
    nonisolated static func repoName(project: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-_.")
        let latin = project.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? project
        var cleaned = String(latin.lowercased().map { allowed.contains($0) ? $0 : "-" }.prefix(80))
        while cleaned.contains("--") || cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "--", with: "-").replacingOccurrences(of: "..", with: ".")
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
        return (cleaned.isEmpty ? "concept" : cleaned) + "-lora"
    }

    func prepareCaptionServerForTraining(_ agent: any PodAgent, plan: TrainingPlan) async throws {
        let services = try await agent.services()
        updateServiceState(services)
        let captionActive = services.contains(where: { $0.name == "vllm" && $0.active })
        if plan.mode == "sequential", captionActive {
            try await agent.stop("vllm")
            try await waitForService("vllm", allowStopped: true)
        } else if plan.mode != "sequential", keepCaptionServer, !captionActive {
            if let reason = serviceUnavailableReason("vllm") { throw StudioError.message(reason) }
            try await agent.start(
                "vllm", gpus: plan.caption?.gpus ?? [],
                params: paramsWithFreshHubToken(captionStartParams, service: "vllm", agent: agent)
            )
        }
    }

    /// The optimizer steps the next run takes: the length as entered, or for a model that counts epochs the
    /// passes over each of `items` images and clips turned into steps.
    func optimizerSteps(items: Int) -> Int {
        let batches = Self.batchesPerPass(
            items: items, trainer: trainer, buckets: trainingResolutions.count, batchSize: batchSize
        )
        return effectiveModelRow.recipe.lengthUnit.optimizerSteps(
            length: steps, batches: batches, accumulation: accumulation
        )
    }

    /// The batches one pass over `items` images and clips takes. AI Toolkit splits a dataset into one copy per
    /// resolution bucket and fills each copy's last batch on its own, so a pass is `ceil(items / batch)` batches at
    /// every chosen size; the LTX trainer and musubi-tuner use one bucket.
    nonisolated static func batchesPerPass(items: Int, trainer: String, buckets: Int, batchSize: Int) -> Int {
        let batch = max(1, batchSize)
        let perBucket = items / batch + (items % batch == 0 ? 0 : 1)
        let product = perBucket.multipliedReportingOverflow(by: trainer == "aitoolkit" ? max(1, buckets) : 1)
        return product.overflow ? Int.max : product.partialValue
    }

    func checkpointInterval(steps: Int) -> Int {
        let checkpoints = effectiveModelRow.recipe.checkpoints
        return checkpoints.editable ? checkpointEvery : min(checkpoints.every, steps)
    }

    func trainingParams(
        dataset: String, inputFacts: (profile: String, triggers: String, video: Bool), items: Int? = nil
    ) -> JSONObject {
        let words = inputFacts.triggers.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
        let row = effectiveModelRow
        let totalSteps = trainerSteps(items: items ?? datasetItemCount)
        let saveInterval = checkpointInterval(steps: totalSteps)
        var params: JSONObject = [
            "run_id": .string(dataset),
            "dataset": .object(["path": .string("/workspace/datasets/\(dataset)")]),
            "triggers": .array(words.map(JSONValue.string)), "profile": .string(inputFacts.profile),
            "base_model": .string(baseModel), "steps": .int(totalSteps), "rank": .int(rank),
            "alpha": .int(alpha), "batch_size": .int(batchSize), "gradient_accumulation": .int(accumulation),
            "learning_rate": .double(learningRate),
            "resolution": trainingResolutions.count > 1
                ? .array(trainingResolutions.map(JSONValue.int)) : .int(resolution),
            "seed": .int(seed),
            "save_every": .int(saveInterval), "sample_every": .int(drawsSamples ? saveInterval : 0),
        ]
        if effectiveAugmentation != .none {
            params["augmentation"] = .string(effectiveAugmentation.rawValue)
        }
        if isH3Training { params["train_audio"] = .bool(fittingDigest == nil && trainAudio) }
        if drawsSamples {
            params["sample_prompts"] = .array(SampleGridPlan.prompts(triggers: words).map(JSONValue.string))
        }
        for setting in trainerSettingOverrides.pairs {
            params[setting.key] = setting.value
        }
        if let block = regularizationBlock(triggers: words) { params["regularization"] = .object(block) }
        if let block = repaBlock() { params["repa"] = .object(block) }
        if trainer == "ltx" {
            let extra = row.runExtra ?? [:]
            params["extra"] = .object(row.hooks.runExtra?.apply(to: extra, containsVideo: inputFacts.video) ?? extra)
        } else if trainer == "musubi" {
            // musubi-tuner: the row's recipe is the launcher's; extra only carries a repeated run's own overrides.
            params["extra"] = .object(
                runHistory.first(where: { $0.runID == repeatSourceRunID })?.params["extra"]?.objectValue ?? [:]
            )
        } else {
            var extra = nativeRecipe?.settings
                ?? runHistory.first(where: { $0.runID == repeatSourceRunID })?.params["extra"]?.objectValue ?? [:]
            if row.recipe.checkpoints.editable {
                var save = extra["save"]?.objectValue ?? [:]
                save["save_every"] = .int(saveInterval)
                save["max_step_saves_to_keep"] = .int(checkpointRetention)
                save["dtype"] = .string(checkpointPrecision)
                extra["save"] = .object(save)
            }
            if nativeRecipeHook != nil {
                var train = extra["train"]?.objectValue ?? [:]
                train["do_guidance_loss"] = .bool(guidanceLoss)
                train["guidance_loss_target"] = guidanceTarget
                extra["train"] = .object(train)
                h3TrainingAdapter.write(into: &extra, containsVideo: inputFacts.video)
                if fittingDigest != nil {
                    extra["model"] = .object([
                        "arch": .string("minimax_h3_ref2va"), "use_training_adapter": .bool(false),
                        "model_kwargs": .object(["partition": .string(FittingDataset.partition)]),
                    ])
                }
            }
            extra["training_seed"] = .int(seed)
            params["extra"] = .object(extra)
        }
        return params
    }

    func startCaptioning() async -> Bool {
        var ready = false
        await perform(operation: .captioning) {
            if self.podImageRefused { throw StudioError.message(Self.refusedPodImageMessage) }
            guard let agent = self.agent, self.hasRunningPod else {
                throw StudioError.message("Rent a cloud GPU before starting its caption model.")
            }
            self.captionStartupProgress = "Waiting for your cloud GPU to boot…"
            defer { self.captionStartupProgress = nil }
            let plan = try await self.waitForCaptionAgent(agent)
            self.plan = plan
            let services = try await agent.services()
            self.updateServiceState(services)
            guard self.captionServerInstalled else { throw StudioError.message(Self.noCaptionServer) }
            if plan.mode == "sequential",
               services.contains(where: { $0.name.hasPrefix("trainer-") && $0.active }) {
                throw StudioError.message("Finish training before captioning; you rented only one GPU.")
            }
            try await self.ensureCaptionServer(agent, plan: plan, services: services)
            ready = true
            self.message = "The caption model is ready. You can now caption with this cloud GPU."
        }
        return ready
    }

    /// Starts the caption server on the rented computer unless it already serves `captionModel`, and waits until it
    /// does. A server still running an earlier choice is stopped and started with the current one.
    func ensureCaptionServer(
        _ agent: any PodAgent, plan: TrainingPlan, services: [AgentService], model: String? = nil
    ) async throws {
        updateServiceState(services)
        if let reason = serviceUnavailableReason("vllm") { throw StudioError.message(reason) }
        let requestedModel = model ?? captionModel
        var running = services.contains(where: { $0.name == "vllm" && $0.active })
        if running, !demoMode, let served = try await servedCaptionModels(), !served.contains(requestedModel) {
            message = "Switching the caption server to \(requestedModel)."
            try await agent.stop("vllm")
            try await waitForService("vllm", allowStopped: true)
            running = false
        }
        if !running {
            let params = Self.captionServerSettings(for: requestedModel).params(model: requestedModel)
            try await agent.start(
                "vllm", gpus: plan.caption?.gpus ?? [],
                params: paramsWithFreshHubToken(params, service: "vllm", agent: agent)
            )
            captionServerActive = nil
        }
        lastActivity = Date()
        message = "The caption model is starting. Large models can take several minutes to download."
        if !demoMode {
            try await waitForCaptionModel(requestedModel)
        }
    }

    private func waitForCaptionAgent(_ agent: any PodAgent) async throws -> TrainingPlan {
        let startRevision = agentStartRevision
        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        while true {
            try Task.checkCancellation()
            guard startRevision == agentStartRevision else { throw CancellationError() }
            guard hasRunningPod
            else { throw StudioError.message("The cloud GPU stopped while starting its caption model.") }
            do {
                let plan = try await agent.plan()
                try noteAgentReady(for: startRevision)
                return plan
            } catch {
                let transient = error is URLError || error.localizedDescription.contains("starting or unreachable")
                guard transient, ContinuousClock.now < deadline else { throw error }
                message = "Waiting for your cloud GPU to boot and connect…"
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func waitForCaptionModel(_ model: String) async throws {
        let clock = ContinuousClock()
        let began = Date()
        var stage = CaptionStartupStage.starting
        let deadline = clock.now.advanced(by: .seconds(600))
        while clock.now < deadline {
            try Task.checkCancellation()
            if try await servedCaptionModels()?.contains(model) == true { return }
            if let agent {
                let services = try? await agent.services()
                if let service = services?.first(where: { $0.name == "vllm" }),
                   ["failed", "exited", "stopped"].contains(service.state) {
                    throw await StudioError.message("The caption server stopped during startup. "
                        + ((try? agent.serviceLog("vllm")) ?? "Read its logs for the cause."))
                }
                let log = await (try? agent.serviceLog("vllm")) ?? ""
                stage = max(stage, CaptionStartupStage.latest(in: log))
                let elapsed = Duration.seconds(Int(Date().timeIntervalSince(began)))
                    .formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated))
                captionStartupProgress = stage.description
                message = "\(stage.description) \(elapsed) so far."
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw StudioError
            .message("The caption model is still not ready. Check the cloud GPU’s logs or stop it before retrying.")
    }

    /// The models the caption server lists, or nil while it does not answer.
    private func servedCaptionModels() async throws -> [String]? {
        if podImageRefused { throw StudioError.message(Self.refusedPodImageMessage) }
        guard let endpoint = captionEndpoint else {
            throw StudioError.message("The cloud GPU you caption with is stopped. Rent or start one first.")
        }
        var request = URLRequest(url: endpoint.appendingPathComponent("models"), timeoutInterval: 15)
        request.setValue("Bearer \(agentToken)", forHTTPHeaderField: "Authorization")
        do {
            let response = try await serviceTransport(transport).send(request)
            if [401, 403].contains(response.status) {
                throw StudioError.message("This cloud GPU rejected its captioning key. Stop it and rent a new one.")
            }
            guard response.status == 200,
                  let models = try JSONValue(parsing: response.body).objectValue?["data"]?.arrayValue
            else { return nil }
            return models.compactMap { $0.objectValue?["id"]?.stringValue }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as StudioError {
            throw error
        } catch {
            // The inference server may not yet be listening while model weights download.
            return nil
        }
    }
}
