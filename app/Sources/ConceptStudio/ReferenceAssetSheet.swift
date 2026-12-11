import AppKit
import ConceptCore
import SwiftUI
import UniformTypeIdentifiers

struct ReferenceAssetSheet: View {
    @Bindable var session: StudioSession
    let concept: Concept
    let restoration: ReferenceSourceRestoration?
    let onBuild: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var config: ConceptReferenceConfig
    @State private var videoInfos: [String: VideoInfo] = [:]
    @State private var faceAngles: [String: FaceAngleBucket] = [:]
    @State private var audioAudit: AudioReferenceAudit?
    @State private var audioAuditError = ""
    @State private var soloMatchesOnly = false
    @State private var auditingAngles = false
    @State private var draftingDescription = false
    @State private var building = false
    @State private var buildProgress = ""
    @State private var buildError = ""
    @State private var latestBuilt: BuiltReferenceAsset?
    @State private var cutOntoWhite = true
    @State private var reviewingCuts = false
    @State private var activeBuildTask: Task<Void, Never>?
    @State private var activeDraftTask: Task<Void, Never>?

    init(
        session: StudioSession,
        concept: Concept,
        restoration: ReferenceSourceRestoration? = nil,
        onBuild: @escaping () -> Void = {}
    ) {
        self.session = session
        self.concept = concept
        self.restoration = restoration
        self.onBuild = onBuild
        _cutOntoWhite = State(initialValue: restoration?.cutOntoWhite ?? true)
        let mediaNames = (session.project?.images ?? []).map(\.id)
        var initial = restoration?.config ?? session.projectState.referenceConfig(for: concept, mediaNames: mediaNames)
        initial.selectedMediaNames = ConceptReferenceConfig.compatibleMediaNames(
            initial.selectedMediaNames, for: initial.role
        )
        _config = State(initialValue: initial)
        _latestBuilt = State(initialValue: session.projectState.latestBuiltReferenceAsset(forTrigger: concept.trigger))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                headerSection
                roleAndDescriptionSection
                Divider()
                voiceClipSection
                if config.role != .audio {
                    Divider()
                    curationSection
                    if config.role.supportsWhiteCut {
                        CharacterCutToggle(role: config.role, isOn: $cutOntoWhite)
                    }
                }
                Divider()
                ReferenceBuildOptions(config: $config)
                    .disabled(building)
                if let notice = restoration?.settingsNotice { StudioNotice(notice) }
                if let latestBuilt {
                    Divider()
                    builtSummarySection(latestBuilt)
                }
                if !buildError.isEmpty { StudioNotice(buildError, symbol: "exclamationmark.triangle") }
            }
            .padding(24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footerBar }
        .frame(minWidth: 720, idealWidth: 860, minHeight: 540, idealHeight: 650)
        .tint(StudioStyle.accent)
        .task { await loadInitialAuditData() }
        .onChange(of: config.role) { _, newRole in
            config.selectedMediaNames = ConceptReferenceConfig.compatibleMediaNames(
                config.selectedMediaNames, for: newRole
            )
            config.descriptionAuthoredByCaptioner = false
        }
        .onChange(of: config.selectedMediaNames) { _, _ in config.descriptionAuthoredByCaptioner = false }
        .onChange(of: config.voiceClipRelativePath) { _, _ in config.descriptionAuthoredByCaptioner = false }
        .sheet(isPresented: $reviewingCuts) {
            CharacterCutReview(role: config.role, inputs: cuttableImages) { startBuild($0) }
        }
    }

    nonisolated static func validationMessage(
        for config: ConceptReferenceConfig,
        selectedMediaNames: [String],
        budgetSummary: ReferenceBudgetSummary,
        hasValidVoiceClip: Bool
    ) -> String? {
        if let relative = config.voiceClipRelativePath, !relative.isEmpty, !hasValidVoiceClip {
            return "The saved audio clip is missing or outside this project. Choose an audio clip again or remove it."
        }
        if config.role == .audio {
            guard hasValidVoiceClip else { return "Choose a voice or audio clip for the Audio role." }
        } else {
            guard !selectedMediaNames.isEmpty else { return "Select at least one media sample below." }
            if let required = config.role.requiredMediaKind,
               !selectedMediaNames.allSatisfy({ Sources.isVideo(Sources.suffix(of: $0)) == (required == .video) }) {
                return "Selected samples must all be \(required.rawValue) files for the "
                    + "\(config.role.displayName) role."
            }
        }
        _ = budgetSummary
        return nil
    }

    private var slug: String {
        ReferenceAssetSlug.forConcept(concept.trigger)
    }

    private var allImages: [ProjectImage] {
        session.project?.images ?? []
    }

    private var soloMatchIDs: Set<String> {
        ReferenceFaceAudit.soloMatchSampleIDs(from: session.faceRecognitionResults, trigger: concept.trigger)
    }

    private var filteredImages: [ProjectImage] {
        let allowedNames = Set(ConceptReferenceConfig.compatibleMediaNames(allImages.map(\.id), for: config.role))
        let roleFiltered = allImages.filter { allowedNames.contains($0.id) }
        guard soloMatchesOnly, !soloMatchIDs.isEmpty else { return roleFiltered }
        return roleFiltered.filter { soloMatchIDs.contains($0.id) }
    }

    private var selectedImages: [ProjectImage] {
        guard config.role != .audio else { return [] }
        let allowed = Set(allImages.map(\.id))
        return config.selectedMediaNames.filter(allowed.contains).compactMap { id in
            allImages.first { $0.id == id }
        }
    }

    private var hasValidVoiceClip: Bool {
        guard let project = session.project else { return false }
        return config.voiceClipURL(in: project.directory) != nil
    }

    private var budgetSummary: ReferenceBudgetSummary {
        let estimates: [ReferenceVisualEstimate] = selectedImages.compactMap { image in
            let analysis = session.analyses[image.id]
            if Sources.isVideo(Sources.suffix(of: image.id)) {
                let info = videoInfos[image.id]
                let width = info?.width ?? analysis?.width ?? 0
                let height = info?.height ?? analysis?.height ?? 0
                guard width > 0, height > 0 else { return nil }
                let fps = info?.fps ?? ReferenceTokenCalculator.videoFPS
                let frames = max(
                    ReferenceTokenCalculator.minimumVideoFrames,
                    Int(((info?.duration ?? 2.0) * fps).rounded())
                )
                return ReferenceTokenCalculator.estimateVideo(
                    width: width, height: height, frameCount: frames, fps: fps,
                    referenceMegapixels: config.referenceMegapixels, policy: config.videoFramePolicy
                )
            }
            let width = analysis?.width ?? 0, height = analysis?.height ?? 0
            guard width > 0, height > 0 else { return nil }
            return ReferenceTokenCalculator.estimateStill(
                width: width, height: height, referenceMegapixels: config.referenceMegapixels
            )
        }
        return ReferenceTokenCalculator.budgetSummary(
            estimates: estimates,
            audioDurationSeconds: audioAudit?.durationSeconds
        )
    }

    private var cuttableImages: [ReferenceAssetBuildInput] {
        selectedImages.compactMap { image in
            guard !Sources.isVideo(Sources.suffix(of: image.id)) else { return nil }
            return ReferenceAssetBuildInput(sampleID: image.id, fileURL: image.url, kind: .image)
        }
    }

    private var unavailableReason: String? {
        session.gpu.referenceAssetUnavailableReason
    }

    private var validationError: String? {
        Self.validationMessage(
            for: config,
            selectedMediaNames: selectedImages.map(\.id),
            budgetSummary: budgetSummary,
            hasValidVoiceClip: hasValidVoiceClip
        )
    }
}

private extension ReferenceAssetSheet {
    var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Reference asset").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(concept.trigger).font(InstantPrint.display(size: 20)).tracking(1.2)
            }
            Text(
                "Build a reusable RefPack from these Concept photos. Building uses your cloud GPU."
            )
            .foregroundStyle(StudioStyle.supportingText).fixedSize(horizontal: false, vertical: true)
            StudioTermsHelp(terms: [.safetensors, .sface, .cloudGPU])
        }
    }

    var roleAndDescriptionSection: some View {
        StudioSection(
            title: "Role and RefPack text",
            subtitle: "Leave notes blank to have the captioner write the RefPack text from scratch on build, or "
                + "add notes for it to rewrite. Reused automatically wherever this RefPack is used."
        ) {
            Picker("RefPack role", selection: $config.role) {
                ForEach(RefPackRole.conceptPickerCases) { role in Text(role.title).tag(role) }
            }
            Text(config.role.guidance)
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            TextField(
                "Optional notes for the captioner (blank writes from scratch from the selected photos)",
                text: Binding(
                    get: { config.referenceDescription },
                    set: { newValue in
                        guard newValue != config.referenceDescription else { return }
                        config.referenceDescription = newValue
                        config.descriptionAuthoredByCaptioner = false
                    }
                ),
                axis: .vertical
            )
            .lineLimit(2 ... 4).textFieldStyle(.roundedBorder)
            .accessibilityLabel("RefPack text notes")
            HStack(spacing: 10) {
                let hasMedia = !selectedImages.isEmpty || !filteredImages.isEmpty
                    || config.voiceClipRelativePath != nil
                Button(
                    config.referenceDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "Write with captioner" : "Rewrite with captioner",
                    systemImage: "sparkles"
                ) { draftDescription() }
                    .disabled(draftingDescription || building || session.busy || !hasMedia)
                if draftingDescription {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { activeDraftTask?.cancel(); session.cancel() }
                }
                Text(session.demoMode ? "Prepared demo draft; no model called." : session.assistantProviderNotice)
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }

    var voiceClipSection: some View {
        StudioSection(
            title: config.role == .audio ? "Audio reference clip" : "Optional voice reference clip",
            subtitle: "Copied into the project's reference-assets/audio folder and exported as a companion RefPack "
                + "audio file."
        ) {
            HStack(spacing: 10) {
                Button("Choose audio clip…", systemImage: "waveform") { chooseVoiceClip() }
                    .disabled(building)
                if let relative = config.voiceClipRelativePath {
                    Text(URL(fileURLWithPath: relative).lastPathComponent)
                        .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Button("Remove") {
                        config.voiceClipRelativePath = nil
                        audioAudit = nil
                        audioAuditError = ""
                    }
                    .disabled(building)
                } else {
                    Text("None selected").font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
            }
            if let project = session.project, let audioURL = config.voiceClipURL(in: project.directory) {
                RefPackAudioPrepBar(audioURL: audioURL, disabled: building) { trimmedURL in
                    defer { try? FileManager.default.removeItem(at: trimmedURL) }
                    do {
                        config.voiceClipRelativePath = try session.importVoiceReferenceClip(
                            from: trimmedURL, slug: slug
                        )
                        session.saveReferenceConfig(config, for: concept.trigger)
                        refreshAudioAudit()
                    } catch { audioAuditError = StudioSession.describe(error) }
                }
            }
            if !audioAuditError.isEmpty { StudioNotice(audioAuditError, symbol: "exclamationmark.triangle") }
        }
    }

    var curationSection: some View {
        StudioSection(
            title: "Curated reference subset (\(selectedImages.count) selected)",
            subtitle: config.role.prepGuidance
        ) {
            curationToolbar
            RefPackVisualPrepBanner(
                role: config.role,
                urls: selectedImages.map(\.url),
                showGuidance: false
            )
            if filteredImages.isEmpty {
                let mediaName = config.role.requiredMediaKind?.rawValue ?? "media"
                StudioNotice("No matching \(mediaName) samples in this project.")
            } else {
                let columns = [GridItem(.adaptive(minimum: 132, maximum: 168), spacing: 12)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    ForEach(filteredImages) { image in
                        ReferenceSamplePrintCard(
                            image: image,
                            selected: config.selectedMediaNames.contains(image.id),
                            analysis: session.analyses[image.id],
                            angle: faceAngles[image.id],
                            isSoloMatch: soloMatchIDs.contains(image.id)
                        ) { toggleSample(image.id) }
                    }
                }
            }
        }
    }

    var curationToolbar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                let label = "RefPack \(budgetSummary.refPackTotalTokens) / \(budgetSummary.h3Ceiling) tok"
                PrintStateChip(state: budgetSummary.exceedsH3Ceiling ? .attention(label) : .other(label))
                Spacer()
                Button("Clear") { config.selectedMediaNames = [] }
            }
            HStack(spacing: 10) {
                if !soloMatchIDs.isEmpty {
                    Toggle("SFace solo matches only (\(soloMatchIDs.count))", isOn: $soloMatchesOnly)
                        .toggleStyle(.checkbox)
                }
                Button(auditingAngles ? "Auditing angles…" : "Audit face angles", systemImage: "faceid") {
                    Task { await auditFaceAngles() }
                }
                .disabled(auditingAngles || filteredImages.isEmpty)
            }
        }
    }

    func builtSummarySection(_ built: BuiltReferenceAsset) -> some View {
        StudioSection(title: "Latest built RefPack") {
            PrintPanel(padding: 12) {
                HStack(spacing: 12) {
                    if let project = session.project, let preview = built.previewURL(in: project.directory) {
                        PhotoView(url: preview, fill: true)
                            .frame(width: 64, height: 64).clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(built.slug) · \(built.receipt.role.displayName)")
                            .font(.headline).foregroundStyle(InstantPrint.ink)
                        Text("RefPack: \(built.totalRefPackTokens) tok · \(built.receipt.artifacts.count) file(s)")
                            .font(.callout).monospacedDigit().foregroundStyle(InstantPrint.inkSecondary)
                    }
                    Spacer()
                }
            }
        }
    }

    var footerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if building {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(buildProgress.isEmpty ? "Building on cloud GPU…" : buildProgress)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
            } else if let unavailableReason {
                Text(unavailableReason)
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let rate = session.gpu.referenceAssetHourlyRate {
                Text(
                    "Uses your running cloud GPU at \(StudioMoney.perHour(rate)). "
                        + "Your spending limit and idle stop still apply."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            }
            if let validationError {
                Text(validationError).font(.callout).foregroundStyle(InstantPrint.attentionText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(building)
                if building {
                    Button("Cancel build") {
                        buildProgress = "Cancelling build on cloud GPU…"
                        activeBuildTask?.cancel()
                        session.cancel()
                    }
                } else {
                    Button("Save settings") { session.saveReferenceConfig(config, for: concept.trigger) }
                }
                Spacer()
                if unavailableReason != nil, !session.demoMode {
                    Button("Open Cloud GPU") { session.showTraining(.pods); dismiss() }
                }
                Button("Build on GPU Pod", systemImage: "cpu") {
                    if config.role.supportsWhiteCut, cutOntoWhite, !cuttableImages.isEmpty {
                        reviewingCuts = true
                    } else {
                        startBuild()
                    }
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.defaultAction)
                .disabled(building || session.busy || unavailableReason != nil || validationError != nil)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        .instantPrintGround()
    }

    func toggleSample(_ id: String) {
        if let index = config.selectedMediaNames.firstIndex(of: id) {
            config.selectedMediaNames.remove(at: index)
        } else {
            config.selectedMediaNames.append(id)
        }
    }

    func loadInitialAuditData() async {
        guard let project = session.project else { return }
        refreshAudioAudit()
        for image in project.images where Sources.isVideo(Sources.suffix(of: image.id)) {
            if let info = try? await MediaEditor.videoInfo(url: image.url) { videoInfos[image.id] = info }
        }
    }

    func refreshAudioAudit() {
        audioAudit = nil
        audioAuditError = ""
        guard let project = session.project, let url = config.voiceClipURL(in: project.directory) else { return }
        do { audioAudit = try AudioReferenceAudit.inspect(url: url) } catch {
            audioAuditError = StudioSession.describe(error)
        }
    }

    func chooseVoiceClip() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose audio clip"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            config.voiceClipRelativePath = try session.importVoiceReferenceClip(from: url, slug: slug)
            session.saveReferenceConfig(config, for: concept.trigger)
            refreshAudioAudit()
        } catch { audioAuditError = StudioSession.describe(error) }
    }

    func auditFaceAngles() async {
        auditingAngles = true
        defer { auditingAngles = false }
        let items = filteredImages.map { ($0.id, $0.url) }
        faceAngles = await Task.detached(priority: .userInitiated) {
            Dictionary(uniqueKeysWithValues: items.map { ($0.0, ReferenceFaceAudit.detectAngle(for: $0.1)) })
        }.value
    }

    func draftDescription() {
        draftingDescription = true
        buildError = ""
        let urls = config.role == .audio
            ? []
            : (selectedImages.isEmpty ? Array(filteredImages.prefix(4)) : selectedImages).map(\.url)
        let audioURL = session.project.flatMap { config.voiceClipURL(in: $0.directory) }
        let reset: @MainActor () -> Void = { draftingDescription = false; activeDraftTask = nil }
        activeDraftTask = session.draftReferenceDescription(
            concept: concept, role: config.role, sampleURLs: urls, audioURL: audioURL,
            userNotes: config.referenceDescription,
            apply: { drafted in
                reset()
                config.referenceDescription = drafted
                config.descriptionAuthoredByCaptioner = true
                session.saveReferenceConfig(config, for: concept.trigger)
            },
            onFailure: { reset(); buildError = $0 }, onCancelled: reset
        )
    }

    func startBuild(_ cuts: ApprovedCharacterCuts? = nil) {
        session.saveReferenceConfig(config, for: concept.trigger)
        building = true
        buildError = ""
        buildProgress = "Preparing upload to cloud GPU…"
        let reset: @MainActor () -> Void = { building = false; buildProgress = ""; activeBuildTask = nil }
        activeBuildTask = session.buildReferenceAsset(
            for: concept, config: config, approvedCuts: cuts,
            onProgress: { buildProgress = $0 },
            onSuccess: { reset(); latestBuilt = $0; onBuild() },
            onFailure: { reset(); buildError = $0 },
            onCancelled: reset
        )
    }
}
