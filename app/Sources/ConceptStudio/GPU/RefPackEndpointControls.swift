import SwiftUI

extension GPUWorkspace {
    var refPackBuildActionTitle: String {
        canBuildReferenceServerless ? "Build RefPack" : "Build RefPack on GPU Pod"
    }

    var refPackBuildSummary: String? {
        if canBuildReferenceServerless {
            return ComputePresentation.refPackBilling
        }
        if let rate = referenceAssetHourlyRate {
            return "Uses your running cloud GPU at \(StudioMoney.perHour(rate))."
        }
        return nil
    }
}

/// What a build costs, beside each button that starts one.
struct RefPackBuildSummary: View {
    let gpu: GPUWorkspace
    @State private var price: ServerlessPost.Price?

    var body: some View {
        if let summary = gpu.refPackBuildSummary {
            Text(summary + (price.map {
                " One build costs up to \(StudioMoney.format($0.maximumExecutionCost)), usually far less."
            } ?? ""))
                .task(id: gpu.runpodKeyFingerprint) { price = try? await gpu.refPackBuildPrice() }
        }
    }
}

/// Shows the saved Runpod serverless RefPack build endpoint and lets the user delete it cleanly.
struct RefPackServerlessEndpointSection: View {
    @Bindable var session: StudioSession
    var refreshToken = 0
    var onError: (String) -> Void

    @State private var endpoint: RunPodServerless.Endpoint?
    @State private var removing = false
    @State private var confirmingRemoval = false

    var body: some View {
        Group {
            ForEach(ServerlessRenderRoute.allCases, id: \.rawValue) { route in
                RenderEndpointControl(session: session, route: route, onError: onError)
                    .id(session.gpu.runpodKeyFingerprint + route.rawValue + String(refreshToken))
            }
            if let endpoint {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("RefPack endpoint", value: endpoint.endpointID).textSelection(.enabled)
                    Text("GPU charges stop when the endpoint scales down to zero workers.")
                        .font(.caption).foregroundStyle(StudioStyle.supportingText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(removing ? "Removing build endpoint…" : "Remove build endpoint", role: .destructive) {
                        confirmingRemoval = true
                    }
                    .disabled(removing || session.busy || session.gpu.isBusy || session.demoMode)
                    .help("Deletes the RefPack serverless endpoint and template from your Runpod account.")
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: refreshToken) { _, _ in reload() }
        .onChange(of: session.demoMode) { _, _ in reload() }
        .onChange(of: session.providerCredentialRevision) { _, _ in reload() }
        .onChange(of: session.gpu.isBusy) { _, _ in reload() }
        .confirmationDialog(
            "Remove the Runpod RefPack build endpoint?",
            isPresented: $confirmingRemoval
        ) {
            Button("Remove build endpoint", role: .destructive) { removeEndpoint() }
            Button("Keep endpoint", role: .cancel) {}
        } message: {
            Text(
                "Deletes the serverless endpoint from your Runpod account. "
                    + "The next Serverless RefPack build will create a fresh one."
            )
        }
    }

    private func reload() {
        if !session.demoMode, session.gpu.provider == nil, session.gpuKeysLoadedFor !== session.gpu {
            session.configureGPU()
            session.gpuKeysLoadedFor = session.gpu
        }
        endpoint = session.demoMode ? nil : session.gpu.savedRefPackEndpoint
    }

    private func removeEndpoint() {
        removing = true
        Task {
            defer {
                removing = false
                reload()
            }
            do {
                try await session.gpu.removeRefPackEndpoint()
            } catch {
                onError(StudioSession.describe(error))
            }
        }
    }
}

extension ComputeJobList {
    func canRemoveRenderEndpoint(_ endpoint: RunPodServerless.Endpoint) -> Bool {
        !records.contains {
            $0.externalEndpoint == endpoint.queueURL && ($0.state.occupiesGPU || $0.state == .retained)
        }
    }
}

private struct RenderEndpointControl: View {
    let session: StudioSession
    let route: ServerlessRenderRoute
    var onError: (String) -> Void
    @State private var confirming = false
    @State private var removed = false
    @State private var removing = false

    private func canRemove(_ endpoint: RunPodServerless.Endpoint) -> Bool {
        !removing && !session.busy && session.compute.jobs.canRemoveRenderEndpoint(endpoint)
    }

    var body: some View {
        if !session.demoMode, !removed, let endpoint = session.gpu.renderEndpoint(route) {
            LabeledContent(route.rawValue.uppercased() + " render queue") {
                Text(endpoint.endpointID).textSelection(.enabled)
                Button("Remove…", role: .destructive) { confirming = true }
                    .disabled(!canRemove(endpoint))
            }
            .confirmationDialog("Remove this render endpoint and its template?", isPresented: $confirming) {
                Button("Remove render endpoint", role: .destructive) {
                    guard canRemove(endpoint), session.gpu.renderEndpoint(route) == endpoint,
                          let provider = session.gpu.provider as? RunPodProvider else { return }
                    let key = session.gpu.renderEndpointKey(route)
                    removing = true
                    Task {
                        defer { removing = false }
                        do {
                            try await RunPodServerless(key: provider.key, transport: provider.transport)
                                .remove(endpoint)
                            session.gpu.preferences.removeObject(forKey: key)
                            removed = true
                        } catch { onError(StudioSession.describe(error)) }
                    }
                }
            }
        }
    }
}
