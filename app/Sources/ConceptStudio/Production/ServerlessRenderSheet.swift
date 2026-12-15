import ConceptCore
import ShotsMedia
import SwiftUI

struct ServerlessRenderPresentation: Identifiable {
    let id = UUID()
    let account: String
    let initialToken: String

    @MainActor static func open(session: StudioSession) -> Self {
        if session.gpu.provider == nil { session.configureGPU() }
        return Self(account: session.gpu.runpodKeyFingerprint, initialToken: savedToken(in: session))
    }

    @MainActor static func savedToken(in session: StudioSession) -> String {
        session.gpu.provider is RunPodProvider
            ? (try? session.keyStore.read(session.gpu.renderTokenKey)) ?? ""
            : ""
    }
}

struct ServerlessRenderSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let draft: ShotPlan?
    @Binding var renderRepos: String
    @State private var tokenAccount: String
    @State private var readToken: String
    @State private var retainLatent = false
    let onCancel: () -> Void
    let onSubmit: (String, Bool, RefPackPublishing.Review?) -> Void

    init(
        session: StudioSession,
        project: ProductionProject,
        draft: ShotPlan?,
        renderRepos: Binding<String>,
        initialReadToken: String,
        initialAccount: String? = nil,
        onCancel: @escaping () -> Void,
        onSubmit: @escaping (String, Bool, RefPackPublishing.Review?) -> Void
    ) {
        self.session = session
        self.project = project
        self.draft = draft
        _renderRepos = renderRepos
        _tokenAccount = State(initialValue: initialAccount ?? session.gpu.runpodKeyFingerprint)
        _readToken = State(initialValue: initialReadToken)
        self.onCancel = onCancel
        self.onSubmit = onSubmit
    }

    private var hasRunPod: Bool {
        session.gpu.hasProvider && session.gpu.provider is RunPodProvider
    }

    private var trimmedToken: String {
        guard tokenAccount == session.gpu.runpodKeyFingerprint else { return "" }
        return readToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedRepos: String {
        renderRepos.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var variant: H3VideoVariant {
        H3VideoVariant(hasRefPack: draft?.routes.contains { $0.method == .refpack } == true)
    }

    private func submitBlockedReason(needsPublisher: Bool) -> String? {
        if !hasRunPod {
            return "Add your RunPod API key in Settings first."
        }
        if needsPublisher, trimmedRepos.isEmpty {
            if session.huggingFace.isBusy {
                return "Checking Hugging Face sign-in…"
            }
            return "Sign in to Hugging Face in Settings to upload local RefPacks, "
                + "or enter a Hub repo that already holds them."
        }
        if trimmedToken.isEmpty {
            return "Paste a Hugging Face read token first."
        }
        return nil
    }

    var body: some View {
        let pending = draft.map { project.refPacksPendingPublication(for: $0.routes) } ?? []
        let publication = !pending.isEmpty && session.huggingFace.isConnected ? session.huggingFace.username.map {
            RefPackPublishing.Review(owner: $0, files: pending.flatMap(\.files))
        } : nil
        let blocked = submitBlockedReason(needsPublisher: !pending.isEmpty && publication == nil)
        VStack(alignment: .leading, spacing: 14) {
            Text("Render one take on RunPod").font(.title2)
            Text(
                "One 96 GB worker at up to \(StudioMoney.perHour(H3VideoVariant.maximumRate)). "
                    + "Execution is limited to \(Int(H3VideoVariant.timeout / 60)) minutes per job. "
                    + ComputePresentation.serverlessExtras
            )
            Text(
                "ConceptStudio creates a queue for the \(variant.rawValue.uppercased()) checkpoint on your RunPod "
                    + "account. The worker reads your adapters and RefPacks directly from Hugging Face."
            )
            if !hasRunPod {
                RunPodAccountPrompt(message: "Add your RunPod API key in Settings to render on RunPod Serverless.")
            }
            Text(
                "You need three things:\n"
                    + "1. A Hugging Face read token, pasted below. It is separate from the Hugging Face sign-in "
                    + "in Settings.\n"
                    + "2. Access to the gated render model (\(H3VideoVariant.repo)) for that token’s account. "
                    + "Request it on the model page below.\n"
                    + "3. Any adapters this shot uses already on the Hub, in a repo the token can read. "
                    + "Local-only RefPacks upload automatically to your private dataset repo before RunPod is charged."
            )
            .fixedSize(horizontal: false, vertical: true)
            if !pending.isEmpty {
                localRefPackNotice(pending, owner: publication?.owner)
            }
            if let draft {
                ForEach(draft.routes) { route in
                    if let warning = project.adapterVariantWarning(
                        for: route, takeVariant: variant, adapterFolder: session.adapterLibrary.resolve
                    ) {
                        Label(route.slug + " · " + warning, systemImage: "exclamationmark.triangle")
                    }
                }
            }
            Toggle("Keep the latent for later refinement", isOn: $retainLatent)
                .help(
                    "Downloads an extra file with this take’s video, sound, guide frames and prompts. "
                        + "Refining it later requires a separate paid job."
                )
            TextField("Hub model repos, separated by commas", text: $renderRepos)
            Text(
                "Use owner/name or owner/name@revision. Imports and published runs are automatic."
            )
            .font(.caption)
            SecureField("Hugging Face read token", text: $readToken)
            Text(
                "Saved in Keychain and as a RunPod secret. "
                    + "The token must be able to read the gated render model and your asset repos."
            )
            .font(.caption)
            HStack {
                Link("Render model access", destination: H3VideoVariant.modelPageURL)
                Link("Hugging Face tokens", destination: H3VideoVariant.tokenSettingsURL)
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Render one take") {
                    guard !trimmedToken.isEmpty else { return }
                    onSubmit(trimmedToken, retainLatent, publication)
                }
                .disabled(blocked != nil)
                .help(blocked ?? "Starts a paid RunPod Serverless take.")
            }
        }
        .padding(24)
        .frame(width: 540)
        .task(id: hasRunPod && !pending.isEmpty) {
            if !session.demoMode, hasRunPod, !pending.isEmpty {
                _ = try? await session.huggingFace.loadPublishingProfile()
            }
        }
        .onChange(of: session.gpu.runpodKeyFingerprint, initial: true) { _, account in
            guard account != tokenAccount else { return }
            readToken = ServerlessRenderPresentation.savedToken(in: session)
            tokenAccount = account
        }
        .onDisappear { readToken = "" }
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
            "Sign in to Hugging Face in Settings to upload them to your private "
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
                SettingsLink { Text("Open Settings") }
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
