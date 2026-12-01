import AppKit
import ConceptCore
import SwiftUI
import UniformTypeIdentifiers

struct ReferenceAssetSheet: View {
    @Bindable var session: StudioSession
    let concept: Concept
    @Environment(\.dismiss) private var dismiss

    @State private var config: ConceptReferenceConfig
    @State private var validMasks: [String: URL] = [:]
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
    @State private var showingSceneBundle = false
    @State private var activeBuildTask: Task<Void, Never>?
    @State private var activeDraftTask: Task<Void, Never>?

    init(session: StudioSession, concept: Concept) {
        self.session = session
        self.concept = concept
        let mediaNames = (session.project?.images ?? []).map(\.id)
        var initial = session.projectState.referenceConfig(for: concept, mediaNames: mediaNames)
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
                }
                Divider()
                exportOptionsSection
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
        }
        .sheet(isPresented: $showingSceneBundle) { SceneBundleSheet(session: session) }
    }

    nonisolated static func validationMessage(
        for config: ConceptReferenceConfig,
        selectedMediaNames: [String],
        budgetSummary: ReferenceBudgetSummary,
        hasValidVoiceClip: Bool
    ) -> String? {
        guard !config.requestedFormats.isEmpty else { return "Enable RefPack or v5 RefMod to build." }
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
                    + "\(config.role.shortLabel) role."
            }
        }
        if config.includeRefMod, budgetSummary.exceedsRefModCeiling {
            return "RefMod estimate (\(budgetSummary.refModTotalTokens) tok) exceeds the "
                + "\(config.refModMaxTokens)-token ceiling. Remove samples, lower RefMod resolution, "
                + "raise the ceiling, or turn off v5 RefMod."
        }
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
                let fps = info?.fps ?? 24.0
                let frames = max(5, Int(((info?.duration ?? 2.0) * fps).rounded()))
                return ReferenceTokenCalculator.estimateVideo(
                    width: width, height: height, frameCount: frames, fps: fps,
                    referenceMegapixels: config.referenceMegapixels,
                    refModResolution: config.refModResolution, policy: config.videoFramePolicy
                )
            }
            let width = analysis?.width ?? 0, height = analysis?.height ?? 0
            guard width > 0, height > 0 else { return nil }
            return ReferenceTokenCalculator.estimateStill(
                width: width, height: height,
                referenceMegapixels: config.referenceMegapixels, refModResolution: config.refModResolution
            )
        }
        return ReferenceTokenCalculator.budgetSummary(
            estimates: estimates,
            audioDurationSeconds: audioAudit?.durationSeconds,
            refModCeiling: config.refModMaxTokens
        )
    }

    private var angleSpread: FaceAngleSpread {
        ReferenceFaceAudit.summarizeAngles(selectedImages.map { faceAngles[$0.id] ?? .unknown })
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
                "Encode a curated subset into a MiniMax H3 RefPack and optional v5 RefMod bundle on your "
                    + "cloud GPU (~5–15 s, VAE only — no LoRA training required)."
            )
            .foregroundStyle(StudioStyle.supportingText).fixedSize(horizontal: false, vertical: true)
            StudioTermsHelp(terms: [.safetensors, .mask, .sface, .cloudGPU])
        }
    }

    var roleAndDescriptionSection: some View {
        StudioSection(
            title: "Role and prompt hint",
            subtitle: "Choose how ComfyUI RefPacks and MiniMax H3 identify this reference."
        ) {
            Picker("RefPack role", selection: $config.role) {
                ForEach(RefPackRole.conceptPickerCases) { role in Text(role.title).tag(role) }
            }
            Text(config.role.guidance)
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            Text("RefMod concept type: \(config.role.refModConceptType)")
                .font(.caption).foregroundStyle(StudioStyle.supportingText)
            TextField(
                "Short invariant description used as prompt_hint (e.g. visual traits, build, materials)",
                text: $config.referenceDescription,
                axis: .vertical
            )
            .lineLimit(2 ... 4).textFieldStyle(.roundedBorder)
            .accessibilityLabel("Reference description")
            HStack(spacing: 10) {
                Button("Draft with AI", systemImage: "sparkles") { draftDescription() }
                    .disabled(draftingDescription || building || session.busy)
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
            subtitle: "Copied into the project's reference-assets/audio folder. "
                + "Exported as a companion RefPack audio file and v5 RefMod audio member."
        ) {
            HStack(spacing: 10) {
                Button("Choose audio clip…", systemImage: "waveform") { chooseVoiceClip() }
                    .disabled(building)
                if let relative = config.voiceClipRelativePath {
                    Text(URL(fileURLWithPath: relative).lastPathComponent)
                        .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if let audioAudit {
                        let secs = String(format: "%.1f", audioAudit.durationSeconds)
                        PrintStateChip(state: .other("\(secs) s · \(audioAudit.estimatedAudioTokens) tok"))
                    }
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
            if let warning = audioAudit?.leadingSilenceWarning {
                StudioNotice(warning, symbol: "exclamationmark.triangle")
            }
            if !audioAuditError.isEmpty { StudioNotice(audioAuditError, symbol: "exclamationmark.triangle") }
        }
    }

    var curationSection: some View {
        StudioSection(
            title: "Curated reference subset (\(selectedImages.count) selected)",
            subtitle: "Pick 4–10 clear, varied examples. Keep total tokens within MiniMax H3's 8,192-token budget."
        ) {
            curationToolbar
            if angleSpread.classifiedTotal > 0 {
                let extra = angleSpread.unknown > 0 ? " · Other \(angleSpread.unknown)" : ""
                Text(
                    "Detected face angles: Front \(angleSpread.front) · 3/4 \(angleSpread.threeQuarter) · "
                        + "Profile \(angleSpread.profile)\(extra) (target ~40/30/20/10)"
                )
                .font(.caption).monospacedDigit().foregroundStyle(StudioStyle.supportingText)
                if let note = angleSpread.guidanceNote { StudioNotice(note, symbol: "person.crop.rectangle") }
            }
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
                            isSoloMatch: soloMatchIDs.contains(image.id),
                            hasMask: validMasks[image.id] != nil
                        ) { toggleSample(image.id) }
                    }
                }
            }
        }
    }

    var curationToolbar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if config.includeRefPack {
                    let label = "RefPack \(budgetSummary.refPackTotalTokens) / \(budgetSummary.h3Ceiling) tok"
                    PrintStateChip(state: budgetSummary.exceedsH3Ceiling ? .attention(label) : .other(label))
                }
                if config.includeRefMod {
                    let cap = config.refModMaxTokens > 0 ? " / \(config.refModMaxTokens)" : ""
                    let label = "RefMod \(budgetSummary.refModTotalTokens)\(cap) tok"
                    PrintStateChip(state: budgetSummary.exceedsRefModCeiling ? .attention(label) : .other(label))
                }
                Spacer()
                Button("Select first 6") { config.selectedMediaNames = Array(filteredImages.prefix(6).map(\.id)) }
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
                if !validMasks.isEmpty {
                    PrintStateChip(state: .other("\(validMasks.count) masks ready (RefMod only)"))
                }
            }
        }
    }

    var exportOptionsSection: some View {
        StudioSection(title: "Export formats") {
            Toggle(
                "Build RefPack (.safetensors — primary for ComfyUI RefPacks & H3Forge)",
                isOn: $config.includeRefPack
            )
            Toggle(
                "Build v5 RefMod bundle (.safetensors — separate stills, no Issue #24 stack)",
                isOn: $config.includeRefMod
            )
            if config.includeRefMod {
                Toggle(
                    "Apply saved training loss masks to v5 RefMod (\(validMasks.count) valid masks)",
                    isOn: $config.useMasksForRefMod
                )
                Text(ReferenceMaskAudit.scopeLabel).font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            DisclosureGroup("Resolution, token ceiling and video settings") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("RefPack image area", selection: $config.referenceMegapixels) {
                        Text("0.2 MP (compact)").tag(0.2)
                        Text("0.3 MP (RefPacks default)").tag(0.3)
                        Text("0.5 MP (detailed)").tag(0.5)
                        Text("1.0 MP (high)").tag(1.0)
                    }
                    Picker("RefMod short-edge cap", selection: $config.refModResolution) {
                        Text("512 px").tag(512)
                        Text("768 px").tag(768)
                        Text("1024 px (default)").tag(1024)
                    }
                    Picker("RefMod max tokens", selection: $config.refModMaxTokens) {
                        Text("5,120 tokens (default)").tag(5120)
                        Text("8,192 tokens").tag(8192)
                        Text("Unlimited (0)").tag(0)
                    }
                    if config.includeRefMod, config.useMasksForRefMod {
                        HStack {
                            Text("Mask background retention: \(String(format: "%.2f", config.backgroundRetention))")
                                .monospacedDigit()
                            Slider(value: $config.backgroundRetention, in: 0 ... 1, step: 0.05)
                        }
                    }
                    Picker("Video frame alignment", selection: $config.videoFramePolicy) {
                        ForEach(RefPackVideoFramePolicy.allCases) { policy in Text(policy.title).tag(policy) }
                    }
                }
                .padding(.top, 8)
            }
        }
        .disabled(building)
    }

    func builtSummarySection(_ built: BuiltReferenceAsset) -> some View {
        StudioSection(title: "Latest built asset") {
            PrintPanel(padding: 12) {
                HStack(spacing: 12) {
                    if let project = session.project, let preview = built.previewURL(in: project.directory) {
                        PhotoView(url: preview, fill: true)
                            .frame(width: 64, height: 64).clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(built.slug) · \(built.receipt.role.shortLabel)")
                            .font(.headline).foregroundStyle(InstantPrint.ink)
                        Text(
                            "RefPack: \(built.totalRefPackTokens) tok · RefMod: \(built.totalRefModTokens) tok · "
                                + "\(built.receipt.artifacts.count) file(s)"
                        )
                        .font(.callout).monospacedDigit().foregroundStyle(InstantPrint.inkSecondary)
                        HStack(spacing: 8) {
                            if let project = session.project, let dir = built.directoryURL(in: project.directory) {
                                Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([dir]) }
                            }
                            if let project = session.project, built.hasAvailableRefPack(in: project.directory) {
                                Button("Assemble scene bundle…") { showingSceneBundle = true }
                            }
                        }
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
                    "Uses your running cloud GPU at \(StudioMoney.perHour(rate)) (~5–15 s once VAE is cached). "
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
                    Button("Open Cloud GPU") { session.step = .pods; dismiss() }
                }
                Button("Build on GPU Pod", systemImage: "cpu") { startBuild() }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .keyboardShortcut(.defaultAction)
                    .disabled(building || session.busy || unavailableReason != nil || validationError != nil)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        .background(InstantPrint.ground)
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
        validMasks = ReferenceMaskAudit.validMasks(for: project.images, in: project.directory)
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
        let urls = (selectedImages.isEmpty ? Array(filteredImages.prefix(4)) : selectedImages).map(\.url)
        let reset: @MainActor () -> Void = { draftingDescription = false; activeDraftTask = nil }
        activeDraftTask = session.draftReferenceDescription(
            concept: concept, role: config.role, sampleURLs: urls,
            apply: { drafted in
                reset()
                config.referenceDescription = drafted
                session.saveReferenceConfig(config, for: concept.trigger)
            },
            onFailure: { reset(); buildError = $0 }, onCancelled: reset
        )
    }

    func startBuild() {
        session.saveReferenceConfig(config, for: concept.trigger)
        building = true
        buildError = ""
        buildProgress = "Preparing upload to cloud GPU…"
        let reset: @MainActor () -> Void = { building = false; buildProgress = ""; activeBuildTask = nil }
        activeBuildTask = session.buildReferenceAsset(
            for: concept, config: config,
            onProgress: { buildProgress = $0 },
            onSuccess: { reset(); latestBuilt = $0 },
            onFailure: { reset(); buildError = $0 },
            onCancelled: reset
        )
    }
}

private struct ReferenceSamplePrintCard: View {
    let image: ProjectImage
    let selected: Bool
    let analysis: ImageAnalysis?
    let angle: FaceAngleBucket?
    let isSoloMatch: Bool
    let hasMask: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            VStack(alignment: .leading, spacing: 0) {
                TrainingTargetPreview(url: image.url, fill: true)
                    .frame(maxWidth: .infinity).frame(height: 112).clipped()
                VStack(alignment: .leading, spacing: 4) {
                    Text(image.id).font(.caption.weight(.medium)).foregroundStyle(InstantPrint.ink)
                        .lineLimit(1).truncationMode(.middle)
                    if let analysis, analysis.width > 0 {
                        Text("\(analysis.width) × \(analysis.height)")
                            .font(.caption2).monospacedDigit().foregroundStyle(InstantPrint.inkSecondary)
                    }
                    HStack(spacing: 4) {
                        if let angle, angle != .unknown { badge(angle.title) }
                        if isSoloMatch { badge("Solo") }
                        if hasMask { badge("Mask") }
                    }
                }
                .padding(6)
            }
            .padding([.horizontal, .top], 5)
            .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(0.10), radius: 2, x: 0, y: 1)
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(InstantPrint.developer, lineWidth: 2).padding(-2)
                }
            }
            .environment(\.colorScheme, .light)
        }
        .buttonStyle(.plain).accessibilityLabel("\(image.id), \(selected ? "selected" : "not selected")")
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(InstantPrint.chipText)
            .padding(.horizontal, 5).padding(.vertical, 2)
            .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 3))
    }
}
