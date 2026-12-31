import ConceptCore
import SwiftUI

struct CockpitServerlessReview: View {
    let session: StudioSession
    @Bindable var run: H3CockpitRun
    @Environment(\.dismiss) private var dismiss
    @State private var review: StudioSession.CockpitReview?
    @State private var token = ""
    @State private var failure: String?

    var body: some View {
        let account = session.gpu.runpodKeyFingerprint
        VStack(alignment: .leading, spacing: 14) {
            Text("RunPod Serverless").font(.title2.bold())
            if let review, review.price.account == account {
                let request = review.request
                let price = review.price
                let draft = H3CockpitGraph.Draft(request.graph)
                let number = draft.input("15", "run_number")?.intValue ?? 0
                let validating = draft.input("15", "validate_only") == .bool(true)
                Text("\(request.route.title) · Run \(number)").font(.headline)
                Text((validating ? "Validate only · " : "") + request.stage.title)
                if validating {
                    Text("Validation starts a paid worker and returns a report.")
                }
                Text("The worker receives your shot prompts, settings and the files listed here. "
                    + "The result and the saved run return to this project.")
                if !request.files.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(request.files, id: \.name) { item in
                                let bytes = ByteCountFormatter.string(
                                    fromByteCount: Int64(item.source.bytes), countStyle: .file
                                )
                                LabeledContent(
                                    item.name == "run" ? "Previous run" : String(item.source.path.prefix(12)) + "…"
                                        + String(item.source.path.dropFirst(64)),
                                    value: "\(bytes) · " + (item.upload ? "Private Hub" : "Direct to worker")
                                )
                                .help(item.source.path)
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
                if let repo = review.destination {
                    Text("Large files stay in your private Hugging Face dataset \(repo.id). A saved run can "
                        + "include prompts, voices, pictures and previous takes. Unchanged files are reused.")
                }
                SecureField("Hugging Face read token", text: $token)
                HStack(spacing: 16) {
                    Link("Render model access", destination: request.route.modelPageURL)
                    Link("Hugging Face tokens", destination: H3VideoVariant.tokenSettingsURL)
                }.font(.caption)
                Text("\(StudioMoney.perHour(price.hourlyRate)) for up to \(Int(price.seconds)) s of execution. "
                    + "Maximum execution charge \(StudioMoney.format(price.maximumExecutionCost)). "
                    + ComputePresentation.serverlessExtras)
                if !run.renderBudget.isFinite || run.renderBudget < price.maximumExecutionCost {
                    Text("Increase the take cap to cover the maximum execution charge.").foregroundStyle(.red)
                }
            } else if account.isEmpty {
                RunPodAccountPrompt(message: "Connect RunPod in Settings to review a Serverless price.")
            } else if failure == nil {
                ProgressView("Checking the Cockpit run, files and price…")
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let review, review.price.account == account {
                    Button("Send and run") {
                        let readToken = token
                        if session.perform(
                            "Preparing the Cockpit job…",
                            reporting: .render,
                            usesPod: false,
                            operation: {
                                try await session.submitCockpit(run, review: review, token: readToken)
                            }
                        ) { dismiss() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.busy || !run.renderBudget.isFinite ||
                        run.renderBudget < review.price.maximumExecutionCost ||
                        token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(22).frame(width: 510)
        .onAppear { if session.gpu.provider == nil { session.configureGPU() } }
        .task(id: account) {
            token = ""
            failure = nil
            review = nil
            guard !account.isEmpty else { return }
            do {
                token = (try? session.keyStore.read(session.gpu.renderTokenKey)) ?? ""
                let reviewed = try await session.reviewCockpit(run)
                if !Task.isCancelled { review = reviewed }
            } catch {
                if !Task.isCancelled { failure = StudioSession.describe(error) }
            }
        }
        .onDisappear { token = "" }
    }
}

extension H3CockpitRun {
    func cockpitWritingInput() throws -> ShotPromptWriter.Input {
        guard let inputs, usesCockpitQueue, !demo, !hasPending, !branches.contains(.manualPrompts) else {
            throw StudioError.message("Choose Scene writer before preparing new prompts.")
        }
        try inputs.validate()
        let oneTake = value(forID: "27.continuity") == .string("one take")
        return ShotPromptWriter.Input(
            scene: inputs.scene,
            beatFrames: Array(repeating: ShotPlan.frameCount(seconds: inputs.seconds), count: inputs.shotCount),
            windowSeconds: inputs.seconds,
            handOverSeconds: oneTake ? (value(forID: "27.continuity.overlap_seconds")?.doubleValue ?? 0) : 0,
            continuity: oneTake ? .oneTake : .clip,
            style: value(forID: "236.style")?.stringValue ?? "",
            soundscape: value(forID: "236.soundscape")?.stringValue ?? "",
            music: value(forID: "236.music")?.stringValue ?? "",
            referenceGlossary: [value(forID: "127.reference_labels")?.stringValue].compactMap(\.self)
                .filter { !$0.isEmpty }
        )
    }

    /// Keep the writer's shot-specific negative prompts and timing while making the generated text editable.
    func useCockpitPrompts(_ texts: [String]) throws {
        guard let mode = field("manualPrompts"), let shots = field("35.shots_json"),
              let count = inputs?.shotCount, count == texts.count, !hasPending, !demo else {
            throw StudioError.message("Check the prompt count and prepare the scene again.")
        }
        let overrides = value(forID: "236.shots_json")?.stringValue.flatMap {
            try? JSONValue(parsing: $0).arrayValue
        } ?? []
        let rows = texts.enumerated().map { index, text -> JSONValue in
            var row: JSONObject = ["seed_offset": .int(0), "seconds": .int(0)]
            if overrides.indices.contains(index), let prior = overrides[index].objectValue { row = prior }
            row["text"] = .string(text)
            return .object(row)
        }
        for input in ["style", "soundscape", "music", "negative", "reference_sections"] {
            if let target = field("35." + input), let value = value(forID: "236." + input) {
                setValue(value, for: target)
            }
        }
        if let first = field("35.first_shot") { setValue(.int(1), for: first) }
        setValue(.string(JSONValue.array(rows).pythonDumps()), for: shots)
        setValue(.bool(true), for: mode)
    }
}

struct CockpitPromptReview: View {
    let session: StudioSession
    let run: H3CockpitRun
    @Environment(\.dismiss) private var dismiss
    @State private var writing = false
    @State private var prompts: [String] = []
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Prepare shot prompts").font(.title2.bold())
            let route = session.promptModelRoute
            Text("Studio Prompt model · \(ProviderChoices.title(route.kind)) · \(route.model)").font(.headline)
            if prompts.isEmpty {
                Text("Send the scene text, timing, style and reference labels to the model selected in Settings. "
                    + "Your provider may charge for this. Pictures stay on the Mac. "
                    + "The ComfyUI writer settings apply only to your own ComfyUI server.")
                if let reason = session.promptModelUnavailableReason {
                    Text(reason).foregroundStyle(.secondary)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(prompts.indices, id: \.self) { index in
                            Text("Shot \(index + 1)").bold()
                            Text(prompts[index]).textSelection(.enabled)
                        }
                    }
                }.frame(maxHeight: 320)
                Text("Using these prompts replaces My shot prompts and its style settings. "
                    + "Review and edit them in Cockpit before rendering.")
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if writing { ProgressView().controlSize(.small) }
                if prompts.isEmpty {
                    Button("Prepare with Studio") {
                        writing = true
                        failure = nil
                        Task {
                            defer { writing = false }
                            do {
                                let input = try run.cockpitWritingInput()
                                let written = try await ShotPromptWriter.write(
                                    input, using: { try await session.promptEndpoint(for: .writeShotPrompt) }
                                )
                                prompts = written.prompts
                            } catch { failure = StudioSession.describePromptError(error) }
                        }
                    }
                    .disabled(writing || !session.hasPromptModel || session.busy)
                } else {
                    Button("Use these prompts") {
                        do { try run.useCockpitPrompts(prompts); dismiss() } catch {
                            failure = StudioSession.describePromptError(error)
                        }
                    }.buttonStyle(.borderedProminent)
                }
            }
        }.padding(22).frame(width: 520)
    }
}
