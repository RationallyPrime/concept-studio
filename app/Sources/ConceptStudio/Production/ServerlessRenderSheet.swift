import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

extension ServerlessRenderRoute {
    init(model: ShotRenderModel, plan: ShotPlan?) {
        if model == .ltx25 {
            self = .ltx25
        } else {
            self = .h3(plan?.h3Variant ?? .fl2va)
        }
    }
}

struct ServerlessRenderSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let draft: ShotPlan?
    var model: ShotRenderModel = .h3
    private var variant: ServerlessRenderRoute {
        ServerlessRenderRoute(model: model, plan: draft)
    }

    @Binding var renderRepos: String
    var longTake = false
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @State private var credentialsChanged = false
    @State private var retainLatent = false
    let onCancel: () -> Void
    let onSubmit: (String, Bool, RefPackPublishing.Review?) -> Void

    var body: some View {
        let pending = draft.map { project.refPacksPendingPublication(for: $0.routes) } ?? []
        let publication = !pending.isEmpty && session.huggingFace.isConnected ? session.huggingFace.username.map {
            RefPackPublishing.Review(owner: $0, files: pending.flatMap(\.files))
        } : nil
        let operation = FilmSetup.Operation.take(
            publish: FilmSetup.needsPublisher(localPacks: !pending.isEmpty, repositories: renderRepos),
            long: longTake
        )
        let remaining = session.filmSetup(for: variant).outstanding(for: operation)
        VStack(alignment: .leading, spacing: 14) {
            Text("Render one take on RunPod").font(.title2)
            Text(FilmSetupView.price)
            if variant == .ltx25 {
                Text("One LTX-2.5 text clip with sound. Rendering stores your Hugging Face read token "
                    + "as a RunPod secret to cache the model.")
            } else {
                Text("Your \(variant.title) worker reads the model and this shot’s assets with your saved "
                    + "Hugging Face read token. Rendering stores the token as a secret on your RunPod account.")
            }
            if !remaining.isEmpty {
                ForEach(remaining, id: \.self) { item in
                    Label(item.title, systemImage: "circle.dotted")
                }
            }
            FilmSetupButton(session: session, operation: operation, route: variant, transport: transport)
            if !pending.isEmpty {
                localRefPackNotice(pending, owner: publication?.owner)
            }
            if case let .h3(h3) = variant {
                if let draft {
                    ShotSpeedAdvice(plan: draft)
                    ForEach(draft.routes) { route in
                        if let warning = project.adapterVariantWarning(
                            for: route, takeVariant: h3, adapterFolder: session.adapterLibrary.resolve
                        ) {
                            Label(route.slug + " · " + warning, systemImage: "exclamationmark.triangle")
                        }
                    }
                }
                Toggle("Keep the latent for later refinement", isOn: $retainLatent)
                    .help("Downloads an extra file with this take’s video, sound, guide frames and prompts. "
                        + "Refining it later requires a separate paid job.")
                TextField("Hub model repos, separated by commas", text: $renderRepos)
                Text(
                    "Use owner/name or owner/name@revision. Imports and published runs are automatic."
                )
                .font(.caption)
            }
            if credentialsChanged {
                Text(remaining.isEmpty
                    ? "Nothing was sent. Press Render one take to continue."
                    : "Your saved connection changed. Nothing was sent. Check setup before rendering again.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Render one take") {
                    guard remaining.isEmpty else { return }
                    guard let token = session.checkedRenderToken(for: variant) else {
                        credentialsChanged = true
                        Task { await session.filmAccounts.refresh(session, route: variant, transport: transport) }
                        return
                    }
                    credentialsChanged = false
                    onSubmit(token, retainLatent, publication)
                }
                .disabled(!remaining.isEmpty)
                .help("Starts a paid RunPod Serverless take.")
            }
        }
        .padding(24)
        .frame(width: 540)
        .task(id: session.gpu.runpodKeyFingerprint + String(session.providerCredentialRevision)) {
            await session.filmAccounts.refresh(session, route: variant, transport: transport)
        }
        .task(id: operation) { await session.loadFilmConnections(operation) }
    }

    private func localRefPackNotice(_ pending: [RefPackPublishing.Upload], owner: String?) -> some View {
        let pendingFiles = pending.flatMap(\.files)
        let bytes = pendingFiles.reduce(0) { $0 + $1.bytes }
        let totalSize = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let items = pending.map(Self.describePending).joined(separator: ", ")
        let mediaNote = RefPackPublishing.mediaNotice(pendingFiles)
        let destination = if let owner {
            "Any not already in your repos upload first to your private Hugging Face dataset "
                + "datasets/\(owner)/\(RefPackPublishing.repoName) before RunPod is charged. "
                + "A fine-grained read token needs read access to that dataset repo."
        } else if session.huggingFace.isBusy {
            "Checking your Hugging Face sign-in…"
        } else {
            "Sign in to Hugging Face in filmmaking setup to upload them to your private "
                + "\(RefPackPublishing.repoName) dataset, or enter a Hub repo below that already holds them."
        }
        return VStack(alignment: .leading, spacing: 6) {
            Label(
                "Only on this Mac (\(totalSize)): \(items). \(mediaNote) \(destination)",
                systemImage: "arrow.up.circle"
            )
            .fixedSize(horizontal: false, vertical: true)
            if owner == nil, !session.huggingFace.isBusy {
                if let issue = session.huggingFace.errorMessage {
                    Text(issue).foregroundStyle(.red)
                }
            }
        }
    }

    private static func describePending(_ upload: RefPackPublishing.Upload) -> String {
        let files = upload.files
        let bytes = files.reduce(0) { $0 + $1.bytes }
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let kinds = files.compactMap { file -> String? in
            if file.path.hasSuffix(".visual.safetensors") { return "visual" }
            if file.path.hasSuffix(".audio.safetensors") { return "audio" }
            return nil
        }
        let summary = kinds.isEmpty ? size : "\(kinds.joined(separator: " + ")), \(size)"
        return "\(upload.record.name) (\(summary))"
    }
}
