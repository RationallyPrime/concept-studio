import ConceptCore
import SwiftUI

/// Freeze a repair or one placement before exposing its transfer and maximum execution price.
struct ServerlessPostButton: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let freeze: @MainActor () async throws -> TakeRecord
    var collected: (UUID) -> Void = { _ in }
    @State private var reviewing = false

    var body: some View {
        Button("Review serverless…") { reviewing = true }
            .disabled(session.busy || session.demoMode || session.compute.rental.mayBeBilling || session.gpu
                .hasRunningPod)
            .sheet(isPresented: $reviewing) {
                ServerlessPostSheet(
                    session: session,
                    project: project,
                    sceneID: sceneID,
                    freeze: freeze,
                    collected: collected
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

    @Environment(\.dismiss) private var dismiss
    @State private var review: (take: TakeRecord, approval: ServerlessPost.Approval)?
    @State private var readToken = ""
    @State private var missingRunPod = false
    @State private var failure: String?
    @State private var submitted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("RunPod Serverless").font(.title2.bold())
            if let (take, approval) = review {
                Text(take.operationTitle ?? "").font(.headline)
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
                if take.finish?.placementID != nil {
                    Text("The worker receives the trimmed placement with its sound.")
                } else {
                    Text(
                        "The entire movie and soundtrack go to the worker, including outside the marks."
                    )
                }
                Text("The worker gets a read token through your RunPod account. "
                    + "The replacement movie returns to this project and leaves the original intact.")
                SecureField("Hugging Face read token", text: $readToken).disabled(submitted)
                HStack(spacing: 16) {
                    Link("Render model access", destination: H3VideoVariant.modelPageURL)
                    Link("Hugging Face tokens", destination: H3VideoVariant.tokenSettingsURL)
                }
                .font(.caption)
                let price = approval.price
                Text("\(StudioMoney.perHour(price.hourlyRate)) for up to \(Int(price.seconds)) s of execution. "
                    +
                    "Maximum execution charge \(StudioMoney.format(price.budget)). Startup and idle charges are extra.")
                if submitted, session.busy { ProgressView(session.message).controlSize(.small) }
            } else if missingRunPod {
                RunPodAccountPrompt(message: "Connect RunPod in Settings to review a serverless price.")
            } else if failure == nil {
                ProgressView("Verifying the source, range and price…")
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HStack {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if submitted, session.busy {
                    if let job = session.compute.jobs.records.first(where: { $0.id == review?.take.id }) {
                        if job.canRequestHubStop {
                            HubStopButton(session: session, jobID: job.id)
                        } else if job.stopRequested == true {
                            Text("Waiting for stop confirmation.")
                        }
                    }
                } else if let (take, approval) = review, !submitted {
                    Button("Send and run") { start(take, approval) }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.busy || readToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(22).frame(width: 510)
        .task { await prepare() }
        .onChange(of: session.gpu.hasProvider) { _, hasProvider in
            if hasProvider, review == nil, !submitted { Task { await prepare() } }
        }
        .onDisappear { readToken = "" }
    }

    private func prepare() async {
        do {
            missingRunPod = false
            failure = nil
            if session.gpu.provider == nil { session.configureGPU() }
            guard let provider = session.gpu.provider as? RunPodProvider else {
                missingRunPod = true
                return
            }
            let account = session.gpu.runpodKeyFingerprint
            readToken = (try? session.keyStore.read(session.gpu.renderTokenKey)) ?? ""
            if !session.huggingFace.isConnected { await session.huggingFace.load() }
            let take = try await freeze()
            let owner = session.huggingFace.username
            let project = project
            let plan = try await Task.detached(priority: .userInitiated) {
                try ServerlessPost(take: take, project: project, owner: owner)
            }.value
            let runpod = try RunPodServerless(
                key: provider.key, transport: provider.transport, render: take.serverlessVariant
            )
            let price = try await ServerlessPost.Price(
                hourlyRate: runpod.renderRate(), seconds: H3VideoVariant.timeout, account: account
            )
            guard session.gpu.runpodKeyFingerprint == account,
                  session.compute.rental.spendingLimit >= price.budget else {
                throw StudioError.message("Check the RunPod account and spending limit in Compute.")
            }
            review = (take, ServerlessPost.Approval(plan: plan, price: price))
        } catch { failure = StudioSession.describe(error) }
    }

    private func start(_ take: TakeRecord, _ approval: ServerlessPost.Approval) {
        let token = readToken.trimmingCharacters(in: .whitespacesAndNewlines)
        submitted = session.perform("Preparing the serverless operation…") {
            do {
                try await session.submitHubRender(
                    take, project: project, sceneID: sceneID, repositories: "", token: token, post: approval
                )
                dismiss()
                collected(take.id)
            } catch {
                failure = StudioSession.describe(error)
                throw error
            }
        }
    }
}
