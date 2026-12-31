import ConceptCore
import SwiftUI

/// Freeze a repair or one placement before exposing its transfer and maximum execution price.
struct ServerlessPostButton: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let freeze: @MainActor () async throws -> TakeRecord
    var collected: (UUID) -> Void = { _ in }
    var title = "Review serverless…"
    var smoothAfterUpscale = false
    @State private var reviewing = false

    var body: some View {
        Button(title) { reviewing = true }
            .disabled(session.busy || session.demoMode)
            .sheet(isPresented: $reviewing) {
                ServerlessPostSheet(
                    session: session,
                    project: project,
                    sceneID: sceneID,
                    freeze: freeze,
                    collected: collected, smoothAfterUpscale: smoothAfterUpscale
                )
            }
    }
}

struct ServerlessPostSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let freeze: @MainActor () async throws -> TakeRecord
    let collected: (UUID) -> Void
    var ltxKeys: LTXKeyReview?
    var smoothAfterUpscale = false
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @State private var secondPass: TakeRecord?
    @State private var transferOwner: String?

    @Environment(\.dismiss) private var dismiss
    @State private var review: (take: TakeRecord, approval: ServerlessPost.Approval)?
    @State private var readToken = ""
    @State private var failure: String?
    @State private var submittedID: UUID?

    private var submitted: Bool {
        submittedID != nil
    }

    var body: some View {
        let account = session.gpu.runpodKeyFingerprint
        let visible = submitted || review?.approval.price.account == account ? review : nil
        VStack(alignment: .leading, spacing: 14) {
            Text("RunPod Serverless").font(.title2.bold())
            if let (take, approval) = visible {
                Text(take.operationTitle ?? take.displayRecipe).font(.headline)
                if let repair = take.repair {
                    Text("Frames \(repair.frames.lowerBound)–\(repair.frames.upperBound - 1) · \(repair.change)")
                    if let region = repair.region {
                        Text("Region \(region.width) × \(region.height) at (\(region.x), \(region.y))")
                    }
                } else if let finish = take.finish {
                    Text(
                        "\(finish.targetWidth) × \(finish.targetHeight) · \(finish.targetRate) fps"
                            + " · \(finish.frameCount) frames"
                    )
                }
                ForEach(approval.plan.media, id: \.input.slot) { row in
                    let bytes = ByteCountFormatter.string(fromByteCount: Int64(row.file.bytes), countStyle: .file)
                    LabeledContent(
                        row.input.slot,
                        value: "\(bytes) · " + (row.onHub ? "Private Hub" : "Direct to worker")
                    )
                }
                if let destination = approval.plan.destination {
                    Text("Large inputs stay in the private Hugging Face dataset \(destination.id). "
                        + "This can include recognisable people and voices. Unchanged files are reused.")
                }
                if take.isLTXTransfer {
                    LTXTransferSummary(take: take, keys: ltxKeys)
                } else if take.isRefinement {
                    Text("The worker receives the saved video and sound latents, prompt and guide frames. "
                        + "The refined result is a new take.")
                    if take.refineWithoutSpeed == true {
                        Text("Keep the cast adapters and RefPacks. Omit only the speed adapter. "
                            + "Use 8 Euler steps with the simple scheduler and 0.25 denoise.")
                    } else {
                        Text("Reuse the original adapters, RefPacks and refinement settings.")
                    }
                } else if take.finish?.placementID != nil {
                    Text("The worker receives the trimmed placement with its sound.")
                } else {
                    Text(
                        "The entire movie and soundtrack go to the worker, including outside the marks."
                    )
                }
                Text("The replacement movie returns to this project and leaves the original intact.")
                RenderTokenField(
                    session: session, route: Self.route(of: take), privateInputs: readsHub(approval), token: $readToken,
                    transport: transport
                ) {
                    if let ic = take.ltxICAdapter, let url = URL(string: "https://huggingface.co/" + ic.repo) {
                        Link("Adapter access", destination: url)
                    }
                }.disabled(submitted)
                if let second = secondPass?.finish {
                    Text("Then smooth the delivered upscale to \(second.targetRate) fps. "
                        + "Studio starts that job only after it verifies the first movie.")
                    if let transferOwner {
                        Text("A large intermediate movie stays in the private Hugging Face dataset "
                            + "\(transferOwner)/conceptstudio-takes.")
                    }
                }
                let price = approval.price
                let multiplier = secondPass == nil ? 1 : 2
                let ceiling = StudioMoney.format(price.maximumExecutionCost * Double(multiplier))
                Text(
                    "\(StudioMoney.perHour(price.hourlyRate)) for up to \(Int(price.seconds) * multiplier) seconds. "
                        + "Maximum execution charge \(ceiling) for \(multiplier == 1 ? "one job" : "both jobs"). "
                        + ComputePresentation.serverlessExtras
                )
                if submitted, session.busy { ProgressView(session.message).controlSize(.small) }
            } else if account.isEmpty {
                RunPodAccountPrompt(message: "Connect RunPod in Settings to review a serverless price.")
            } else if failure == nil {
                ProgressView("Verifying the source, range and price…")
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let submittedID, session.busy {
                    if let job = session.compute.jobs.records.first(where: { $0.id == submittedID }) {
                        if job.canRequestHubStop {
                            HubStopButton(session: session, jobID: job.id)
                        } else if job.stopRequested == true {
                            Text("Waiting for stop confirmation.")
                        }
                    }
                } else if let (take, approval) = visible, !submitted {
                    Button("Send and run") { start(take, approval) }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.busy || session.needsRenderToken(
                            for: Self.route(of: take), privateInputs: readsHub(approval), typed: readToken
                        ) != false)
                }
            }
        }
        .padding(22).frame(width: 510)
        .onAppear { if session.gpu.provider == nil { session.configureGPU() } }
        .task(id: account) { await prepare(account: account) }
        .onDisappear { readToken = "" }
    }

    private static func route(of take: TakeRecord) -> ServerlessRenderRoute {
        (try? take.serverlessVariant) ?? .fl2va
    }

    /// The second pass may have to stage a large movie privately.
    private func readsHub(_ approval: ServerlessPost.Approval) -> Bool {
        approval.plan.readsHub || transferOwner != nil
    }

    /// The second movie does not exist at review time. Freeze its upstream job and the private destination now.
    static func followUp(
        for take: TakeRecord, smoothAfterUpscale: Bool, project: ProductionProject, sceneID: String,
        owner: () async throws -> String?
    ) async throws -> (second: TakeRecord?, owner: String?) {
        guard smoothAfterUpscale else { return (nil, nil) }
        let second = try project.interpolation(after: take, sceneID: sceneID)
        guard let owner = try await owner(), !owner.isEmpty else {
            throw StudioError.message("Sign in to Hugging Face before sending a two-pass finish.")
        }
        return (second, owner)
    }

    private func prepare(account: String) async {
        func current() -> Bool {
            !Task.isCancelled && !submitted && !session.demoMode && session.gpu.runpodKeyFingerprint == account
        }
        guard current() else { return }
        review = nil
        secondPass = nil
        transferOwner = nil
        failure = nil
        readToken = ""
        guard !account.isEmpty, let provider = session.gpu.provider as? RunPodProvider else { return }
        do {
            readToken = (try? session.keyStore.read(session.gpu.renderTokenKey)) ?? ""
            let take = try await freeze()
            guard current() else { return }
            let plan = try await ServerlessPost(take: take, project: project) {
                guard current() else { throw CancellationError() }
                return try await session.huggingFace.loadPublishingProfile()
            }
            guard current() else { return }
            let followUp = try await Self.followUp(
                for: take, smoothAfterUpscale: smoothAfterUpscale, project: project, sceneID: sceneID
            ) {
                if let owner = plan.destination?.namespace { return owner }
                return try await session.huggingFace.loadPublishingProfile()
            }
            guard current() else { return }
            let runpod = try RunPodServerless(
                key: provider.key, transport: provider.transport, render: take.serverlessVariant
            )
            let price = try await ServerlessPost.Price(
                hourlyRate: runpod.renderRate(), seconds: H3VideoVariant.timeout, account: account
            )
            guard current() else { return }
            secondPass = followUp.second
            transferOwner = followUp.owner
            review = (take, ServerlessPost.Approval(plan: plan, price: price))
        } catch {
            if current() { failure = StudioSession.describe(error) }
        }
    }

    private func start(_ take: TakeRecord, _ approval: ServerlessPost.Approval) {
        guard !submitted, review?.take.id == take.id, approval.price.account == session.gpu.runpodKeyFingerprint
        else { return }
        let secondPass = secondPass
        let transferOwner = transferOwner
        let token = readToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let started = session.perform("Preparing the serverless operation…", usesPod: false) {
            defer {
                session.compute.jobs.nativeStops.remove(take.id)
                if let secondPass { session.compute.jobs.nativeStops.remove(secondPass.id) }
            }
            do {
                try session.requireServerlessAccount(approval.price.account)
                try await session.submitHubRender(
                    take, project: project, sceneID: sceneID, repositories: "", token: token, post: approval
                )
                var delivered = take.id
                if var second = secondPass {
                    try session.compute.jobs.requireDelivered(take.id)
                    try Task.checkCancellation()
                    guard !session.compute.leaveServerlessRendering, !session.compute.stoppingAll,
                          session.huggingFace.username == transferOwner else { throw CancellationError() }
                    try session.requireServerlessAccount(approval.price.account)
                    try project.resolveFinishInput(&second, sceneID: sceneID)
                    let plan = try await ServerlessPost(take: second, project: project) { transferOwner }
                    submittedID = second.id
                    try await session.submitHubRender(
                        second, project: project, sceneID: sceneID, repositories: "", token: token,
                        post: .init(plan: plan, price: approval.price)
                    )
                    delivered = second.id
                }
                dismiss()
                collected(delivered)
            } catch {
                failure = StudioSession.describe(error)
                throw error
            }
        }
        if started { submittedID = take.id }
    }
}
