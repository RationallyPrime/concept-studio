import AppKit
import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

extension ServerlessRenderRoute {
    init(model: ShotRenderModel, plan: ShotPlan?) {
        if model == .ltx25 {
            self = .ltx25
        } else if let plan, plan.usesSolar {
            self = .solar(plan.solarMode)
        } else {
            self = .h3(plan?.h3Variant ?? .fl2va)
        }
    }
}

/// The pictures the director sees and the submission share the same retained inputs.
struct LTXKeyReview {
    let take: TakeRecord
    let plan: ShotPlan
    let images: [NSImage]
    let needsTransferReview: Bool
    let sceneID: SceneID

    init(take: TakeRecord, sceneID: SceneID, plan: ShotPlan, directory: URL) throws {
        try take.checkLTXRecipe(in: directory)
        var remaining = ServerlessPost
            .inlineBudget(reserved: JSONValue.object(take.request.graph).pythonDumpsData().count)
        images = try ShotFrameEndpoint.allCases.compactMap { endpoint -> NSImage? in
            guard let key = take.inputs.first(where: { $0.role == endpoint.branch.rawValue }) else { return nil }
            let data = try key.ltxData(in: directory)
            guard let image = NSImage(data: data)
            else { throw StudioError.message("Choose a readable key in Staging.") }
            remaining -= (data.count + 2) / 3 * 4
            return image
        }
        needsTransferReview = remaining < 0 || take.ltxLocalInputs.contains { $0.role == "adapter" }
        guard !images.isEmpty || take.inputs.contains(where: { $0.role == "adapter" }) else {
            throw StudioError.message("Choose a first frame in Staging.")
        }
        self.sceneID = sceneID
        self.take = take
        self.plan = plan
    }

    @MainActor var preview: some View {
        HStack {
            ForEach(images.indices, id: \.self) { index in
                VStack {
                    Text(index == 0 ? "First frame" : "Last frame")
                    Image(nsImage: images[index]).resizable().scaledToFit().frame(height: 112)
                }
            }
        }
    }

    func reviewedTake(shot: Shot, scene: PrevisScene, plan: ShotPlan) throws -> TakeRecord {
        guard scene.id == sceneID, self.plan == plan, shot.id == take.shotID, scene.revision == take.sceneRevision,
              scene.shots.contains(shot), shot.model == .ltx25 else {
            throw StudioError.message("The shot changed. Review the LTX frames again.")
        }
        return take
    }
}

struct ServerlessRenderSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let draft: ShotPlan?
    var model: ShotRenderModel = .h3
    var keys: LTXKeyReview?
    var priorTakes: [TakeRecord] = []
    var nativeShot: NativeH3Shot?
    var sequence: [NativeH3Plan] = []
    var submitNative: ((NativeH3Review, String) -> Void)?
    /// Zero rerolls the last take. Higher numbers render that many shots.
    @State var selection = 1

    private var cacheOwner: String? {
        guard variant == .nativeH3, !sequence.isEmpty, submitNative != nil,
              session.huggingFace.isConnected else { return nil }
        return session.huggingFace.username
    }

    private var previous: TakeRecord? {
        guard let first = sequence.first, let last = priorTakes.last, first.canReroll(last) else { return nil }
        return last
    }

    private var selected: [NativeH3Plan] {
        cacheOwner == nil ? [] : Array(sequence.prefix(max(1, selection)))
    }

    private var action: String {
        if cacheOwner != nil, selection == 0 { return "Reroll last take" }
        return selected.count > 1 ? "Render \(selected.count) shots" : "Render one take"
    }

    @ViewBuilder private var nativeOptions: some View {
        if let cacheOwner {
            if sequence.count > 1 || previous != nil {
                Picker("Render", selection: $selection) {
                    if previous != nil { Text("Reroll last take with a new seed").tag(0) }
                    Text("This shot").tag(1)
                    ForEach(Array(sequence.indices.dropFirst()), id: \.self) { index in
                        Text("Through \(sequence[index].shot.name) · \(index + 1) shots").tag(index + 1)
                    }
                }
            }
            if selected.count > 1 {
                let encoder = ServerlessRenderRoute.h3Encoder
                let rate = StudioMoney.perHour(encoder.maximumRate)
                let total = selected.reduce(0) { sum, item in
                    sum + (encoder.maximumRate * encoder.timeout + variant.maximumRate * item.fit.limit) / 3600
                }
                Text(selected.map(\.shot.name).joined(separator: " → "))
                Text("Prepare the next shot while this one renders. Preparation up to \(rate) for "
                    + "\(Int(encoder.timeout)) seconds per shot. All shots together up to "
                    + StudioMoney.format(total) + " for execution.")
            }
            if session.filmSetup(for: accessRoute).modelGate == .gated {
                Link(
                    "Allow access to the sequence and reroll model",
                    destination: ServerlessRenderRoute.h3Renderer.modelPageURL
                )
            }
            Text("Save prepared prompts and pictures in \(cacheOwner)/\(NativeH3Cache.name) "
                + "on Hugging Face for faster rerolls. This dataset is private and needs read access.")
                .font(.callout)
        } else if !sequence.isEmpty, variant == .nativeH3 {
            Text("Sign in to Hugging Face in Settings for sequences and faster rerolls.")
        }
    }

    private var variant: ServerlessRenderRoute {
        if nativeShot != nil, !retainLatent { return .nativeH3 }
        return ServerlessRenderRoute(model: model, plan: draft)
    }

    /// When this render stops. A sequence states its longest shot.
    private var timeLimit: TimeInterval {
        switch variant {
        case .ref2va, .fl2va: renderLimit ?? variant.timeout
        case .nativeH3: (selected.map(\.fit) + [nativeShot].compactMap(\.self)).map(\.limit).max() ?? variant.timeout
        default: variant.timeout
        }
    }

    private var largerCardReason: String? {
        guard [.ref2va, .fl2va].contains(variant) else { return nil }
        return nativeShot == nil ? cardReason : "Only the RTX PRO 6000 can refine a kept latent."
    }

    /// RefPacks and adapters come from Hugging Face, and a sequence keeps its prepared input there.
    private var privateInputs: Bool {
        draft?.routes.isEmpty == false || selected.contains { !$0.plan.routes.isEmpty } || accessRoute == .h3Renderer
    }

    private var accessRoute: ServerlessRenderRoute {
        if cacheOwner != nil, selection != 1 { return .h3Renderer }
        return variant
    }

    /// Why this shot needs the larger card, when it does.
    var cardReason: String?
    /// How long this shot may run on the RTX PRO 6000.
    var renderLimit: TimeInterval?
    @Binding var renderRepos: String
    var longTake = false
    var transport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @State private var credentialsChanged = false
    @State private var retainLatent = false
    let onCancel: () -> Void
    let onSubmit: (String, Bool, RefPackPublishing.Review?) -> Void

    var body: some View {
        let plans = selected.isEmpty ? [draft].compactMap(\.self) : selected.map(\.plan)
        let pending = plans.flatMap { project.refPacksPendingPublication(for: $0.routes) }
        let publication = !pending.isEmpty && session.huggingFace.isConnected ? session.huggingFace.username.map {
            RefPackPublishing.Review(owner: $0, files: pending.flatMap(\.files))
        } : nil
        let operation = FilmSetup.Operation.take(
            publish: FilmSetup.needsPublisher(localPacks: !pending.isEmpty, repositories: renderRepos),
            long: longTake, privateInputs: privateInputs
        )
        let missingKeys = variant == .ltx25 && (draft?.ltxKeyframeMode ?? .none) != .none && keys == nil
        let remaining = session.filmSetup(for: accessRoute).outstanding(for: operation)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(selected.count > 1 ? "Render a sequence on RunPod" : "Render one take on RunPod").font(.title2)
                Spacer()
                ScreenHelpButton(screen: .renderReview)
            }
            nativeOptions
            if let previous = Self.lastTiming(priorTakes, endpoint: session.gpu.renderEndpoint(accessRoute)) {
                Text(previous).font(.callout).foregroundStyle(.secondary)
            }
            if missingKeys { Text("The shot changed. Cancel and review its frames again.") }
            if let nativeShot, variant == .nativeH3 {
                let shots = selected.isEmpty ? [nativeShot] : selected.map(\.fit)
                let seconds = shots.reduce(0) { $0 + $1.referenceSeconds }
                let rate = priorTakes
                    .last { $0.execution.imageDigest != nil && (try? $0.serverlessVariant) == variant }?
                    .cost.approvedHourlyRate ?? variant.maximumRate
                Text("RTX 5090 · Singularity V2 INT8 · " + nativeShot.speed.title)
                    .help("Heretic text encoder · \(nativeShot.speed.sampling) · DeCo and Sol attention")
                Text("About \(StudioMoney.format(Double(seconds) * rate / 3600)) · \(seconds) seconds").font(.headline)
                Text("On a worker that has the model ready, at \(StudioMoney.perHour(rate)). "
                    + "A first render can take several extra minutes.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let mode = variant.solarMode {
                Text(variant.title + " · SolarRenderer INT8")
                Text(mode == .economy
                    ? "158 frames at 1344 × 768 took 170 seconds warm. The first run took 200 plus 282 in queue."
                    :
                    "158 frames at 1344 × 768 took 124–131 seconds warm. Startup can add several minutes.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if variant == .ref2va {
                Text("RTX PRO 6000 · Singularity V2 BF16")
            } else if variant == .fl2va {
                Text("RTX PRO 6000 · " + H3VideoVariant.fl2va.title)
            }
            if let reason = largerCardReason { Text(reason).font(.callout).foregroundStyle(.secondary) }
            let price = ServerlessPost.Price(
                hourlyRate: variant.maximumRate,
                seconds: timeLimit,
                account: session.gpu.runpodKeyFingerprint
            )
            Text((selected.count > 1 ? "Rendering per shot up to " : "Estimated execution charge up to ")
                + "\(StudioMoney.format(price.maximumExecutionCost)) "
                + "at \(StudioMoney.perHour(price.hourlyRate)) for the full \(Int(price.seconds)) seconds. "
                + ComputePresentation.serverlessExtras)
            if let keys, !keys.images.isEmpty {
                keys.preview
                Text("These pictures and the shot text go directly to your LTX worker. No Hub upload.")
            }
            if variant == .ltx25 {
                let adapters = (draft?.routes ?? []).filter { $0.method == .adapter }
                if !adapters.isEmpty {
                    Text(adapters.map { "\($0.slug) at \($0.strength.formatted())" }.joined(separator: " · "))
                    Text("The worker downloads each checkpoint from its pinned Hub revision.")
                }
                Text("One LTX-2.5 clip with sound. Rendering stores your Hugging Face read token "
                    + "as a RunPod secret to cache the model.")
            } else if !privateInputs, session.filmSetup(for: accessRoute).modelGate == .open {
                Text("The shot goes straight to your \(variant.title) worker. "
                    + "This take needs no Hugging Face account.")
            } else if remaining.isEmpty {
                Text("Your \(variant.title) worker reads the model and this shot’s assets with your saved "
                    + "Hugging Face read token. Rendering stores the token as a secret on your RunPod account.")
            }
            if !remaining.isEmpty {
                ForEach(remaining, id: \.self) { item in
                    Label(item.title, systemImage: "circle.dotted")
                }
            }
            FilmSetupButton(session: session, operation: operation, route: accessRoute, transport: transport)
            if !pending.isEmpty {
                localRefPackNotice(pending, owner: publication?.owner)
            }
            if variant.solarMode != nil {
                Text("Full scene sends the clean Blockout movie, shot text and any chosen first frame. "
                    + "It makes picture only. Voice, effects and music stay separate. "
                    + "This uses four steps and replaces the usual H3 sampling settings.")
            } else if variant != .ltx25 {
                let h3 = draft?.h3Variant ?? .fl2va
                if let draft {
                    ShotSpeedAdvice(plan: draft, native: variant == .nativeH3)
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
                Button(action) {
                    guard remaining.isEmpty, !missingKeys else { return }
                    guard let token = session.checkedRenderToken(
                        for: accessRoute, privateInputs: privateInputs
                    ) else {
                        credentialsChanged = true
                        Task { await session.filmAccounts.refresh(session, route: accessRoute, transport: transport) }
                        return
                    }
                    credentialsChanged = false
                    if let cacheOwner, let submitNative {
                        submitNative(NativeH3Review(
                            plans: selected, owner: cacheOwner, reroll: selection == 0 ? previous : nil,
                            publication: publication
                        ), token)
                    } else {
                        onSubmit(token, retainLatent, publication)
                    }
                }
                .disabled(!remaining.isEmpty || missingKeys || (selection == 0 && cacheOwner != nil && previous == nil))
                .help("Starts a paid RunPod Serverless take.")
            }
        }
        .padding(24)
        .frame(width: 540)
        .task(id: accessRoute.rawValue + session.gpu
            .runpodKeyFingerprint + String(session.providerCredentialRevision)) {
                await session.filmAccounts.refresh(session, route: accessRoute, transport: transport)
        }
        .task(id: operation) {
            await session.loadFilmConnections(operation)
            if !sequence.isEmpty { _ = try? await session.huggingFace.loadPublishingProfile() }
        }
        .onChange(of: variant) { _, _ in selection = 1 }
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
                    FailureNotice(issue)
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

extension ServerlessRenderSheet {
    static func lastTiming(_ takes: [TakeRecord], endpoint: RunPodServerless.Endpoint?) -> String? {
        guard let endpoint,
              let take = takes.last(where: {
                  $0.execution.renderEndpoint == endpoint && $0.canReuseSettings && $0.execution.state == .done
              }),
              let delay = take.cost.serverlessDelayMS, let work = take.cost.serverlessExecutionMS else { return nil }
        return "Last take of this shot on this endpoint had \((Double(delay) / 1000).formatted()) s delay "
            + "and \((Double(work) / 1000).formatted()) s execution. Settings and startup time can vary."
    }
}
