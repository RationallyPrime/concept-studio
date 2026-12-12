import AppKit
import ConceptCore
import ShotsMedia
import SwiftUI
import UniformTypeIdentifiers

struct ProjectReferenceEditor: View {
    @Bindable var session: StudioSession
    let directory: URL?
    let productionAsset: ProductionAsset?
    private let productionInputs: [URL: ReferenceAssetBuildInput]
    let entry: ReferenceLibraryEntry?
    let restoration: ReferenceSourceRestoration?
    let onBuild: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var config: ConceptReferenceConfig
    @State private var media: [URL] = []
    @State private var companionAudio: URL?
    @State private var cutOntoWhite: Bool
    @State private var reviewingCuts = false
    @State private var trimmingVideo: VideoTrimTarget?
    @State private var ownedTrimmedTempURLs: Set<URL> = []
    @State private var draftingText = false

    @State private var building = false
    @State private var progress = ""
    @State private var errorText = ""
    @State private var publishing = false
    @State private var publishedRepo: String?

    private struct VideoTrimTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    init(
        session: StudioSession,
        directory: URL? = nil,
        productionAsset: ProductionAsset? = nil,
        entry: ReferenceLibraryEntry? = nil,
        restoration: ReferenceSourceRestoration? = nil,
        onBuild: @escaping () -> Void
    ) {
        self.session = session
        self.directory = directory ?? session.project?.directory
        self.productionAsset = productionAsset
        self.entry = entry
        self.restoration = restoration
        self.onBuild = onBuild
        _name = State(initialValue: productionAsset?.name ?? entry?.asset.name ?? "")
        let initialConfig = Self.initialConfig(productionAsset: productionAsset, restoration: restoration)
        var pictures: [ReferenceAssetBuildInput] = []
        if let productionAsset, let directory, entry == nil, productionAsset.role.defaultMediaKind == .image {
            pictures = productionAsset.currentPictureBuildInputs(in: directory)
            _media = State(initialValue: pictures.map(\.fileURL))
        }
        productionInputs = Dictionary(pictures.map { ($0.fileURL, $0) }, uniquingKeysWith: { first, _ in first })
        _config = State(initialValue: initialConfig)
        let hasUncutPictures = productionAsset?.picturesNeedingCut.isEmpty == false
        _cutOntoWhite = State(initialValue: restoration?.cutOntoWhite ?? (productionAsset == nil || hasUncutPictures))
    }

    /// The build settings the editor opens with. A Cast & World asset brings its RefPack text; text the captioner
    /// already wrote goes into the build as it is, while the user's own notes go to the captioner to rewrite.
    static func initialConfig(
        productionAsset: ProductionAsset?, restoration: ReferenceSourceRestoration?
    ) -> ConceptReferenceConfig {
        var config = restoration?.config ?? ConceptReferenceConfig(role: productionAsset?.role ?? .character)
        if let productionAsset {
            config.referenceDescription = productionAsset.description
            config.descriptionAuthoredByCaptioner = productionAsset.descriptionByCaptioner == true
                && !productionAsset.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return config
    }

    private var asset: ReferenceAssetRecord? {
        entry?.asset
    }

    private var roles: [RefPackRole] {
        let productionRoles = RefPackRole.conceptPickerCases.filter { $0 != .reference }
        guard let role = productionAsset?.role ?? asset?.role,
              !productionRoles.contains(role) else { return productionRoles }
        return productionRoles + [role]
    }

    private var visualInputs: [ReferenceAssetBuildInput] {
        guard config.role != .audio else { return [] }
        return media.map { url in
            productionInputs[url] ?? ReferenceAssetBuildInput(
                sampleID: url.lastPathComponent, fileURL: url,
                kind: Sources.isVideo(Sources.suffix(of: url.lastPathComponent)) ? .video : .image
            )
        }
    }

    private var audioInput: ReferenceAssetBuildInput? {
        let url = config.role == .audio ? media.first : companionAudio
        return url.map { ReferenceAssetBuildInput(sampleID: $0.lastPathComponent, fileURL: $0, kind: .audio) }
    }

    private var inputsNeedingCut: [ReferenceAssetBuildInput] {
        visualInputs.filter { $0.kind == .image && $0.originalURL == nil }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(asset == nil ? "Build RefPack" : "Restore RefPack source media")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                form
                mediaSection
                refPackTextSection
                ReferenceBuildOptions(config: $config)
                if let notice = restoration?.settingsNotice { StudioNotice(notice) }
                if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            }
            .disabled(building)
            .padding(24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .frame(width: 650, height: 590)
        .interactiveDismissDisabled(building)
        .onChange(of: media) { _, _ in config.descriptionAuthoredByCaptioner = false }
        .onChange(of: companionAudio) { _, _ in config.descriptionAuthoredByCaptioner = false }
        .sheet(isPresented: $reviewingCuts) {
            CharacterCutReview(role: config.role, inputs: inputsNeedingCut) { submit($0) }
        }
        .sheet(item: $trimmingVideo) { target in
            RefPackVideoTrimSheet(videoURL: target.url) { trimmedURL in
                guard let index = media.firstIndex(of: target.url) else {
                    try? FileManager.default.removeItem(at: trimmedURL)
                    return
                }
                if ownedTrimmedTempURLs.remove(target.url) != nil {
                    try? FileManager.default.removeItem(at: target.url)
                }
                ownedTrimmedTempURLs.insert(trimmedURL)
                media[index] = trimmedURL
            }
        }
        .onDisappear {
            if !building { cleanupOwnedTempFiles() }
        }
    }

    private var form: some View {
        StudioSection(title: "Name and role") {
            TextField("RefPack name", text: $name).textFieldStyle(.roundedBorder).disabled(productionAsset != nil)
            Picker("Role", selection: $config.role) {
                ForEach(roles) { role in Text(role.title).tag(role) }
            }
            .disabled(asset != nil || productionAsset != nil)
            .onChange(of: config.role) { _, newRole in
                media = []
                companionAudio = nil
                cleanupOwnedTempFiles()
                cutOntoWhite = newRole.supportsWhiteCut
                config.descriptionAuthoredByCaptioner = false
            }
            Text(config.role.prepGuidance).font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var mediaSection: some View {
        StudioSection(title: "Source media") {
            Button("Choose Media…", systemImage: "folder") { chooseMedia() }
            ForEach(media, id: \.self) { url in
                HStack {
                    Text(productionInputs[url]?.sampleID ?? url.lastPathComponent).lineLimit(1)
                    Spacer()
                    if Sources.isVideo(Sources.suffix(of: url.lastPathComponent)) {
                        Button("Trim…") { trimmingVideo = VideoTrimTarget(url: url) }
                            .disabled(building)
                    }
                    Button("Remove") {
                        media.removeAll { $0 == url }
                        if ownedTrimmedTempURLs.remove(url) != nil {
                            try? FileManager.default.removeItem(at: url)
                        }
                    }
                    .accessibilityLabel("Remove \(url.lastPathComponent)")
                }
            }
            if config.role.supportsWhiteCut, media.isEmpty || !inputsNeedingCut.isEmpty {
                CharacterCutToggle(role: config.role, isOn: $cutOntoWhite)
            }
            RefPackVisualPrepBanner(role: config.role, urls: visualInputs.map(\.fileURL), showGuidance: false)
            if entry?.hasCompanionAudio == true {
                HStack {
                    Button("Choose Companion Audio…", systemImage: "waveform") {
                        let urls = chooseFiles(
                            suffixes: Array(ReferenceAssetPaths.supportedAudioExtensions),
                            multiple: false
                        )
                        if let url = urls.first { companionAudio = url }
                    }
                    if let companionAudio { Text(companionAudio.lastPathComponent).lineLimit(1) }
                }
                Text("This build includes companion audio. Add its source clip to keep audio when rebuilding.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            if let audioURL = audioInput?.fileURL {
                RefPackAudioPrepBar(audioURL: audioURL, disabled: building) { trimmedURL in
                    if ownedTrimmedTempURLs.remove(audioURL) != nil {
                        try? FileManager.default.removeItem(at: audioURL)
                    }
                    ownedTrimmedTempURLs.insert(trimmedURL)
                    if config.role == .audio {
                        media = [trimmedURL]
                    } else {
                        companionAudio = trimmedURL
                    }
                }
            }
        }
    }

    private var refPackTextSection: some View {
        StudioSection(
            title: "RefPack text (optional notes)",
            subtitle: "Leave blank to have the captioner write it from the media on build, or enter notes for the "
                + "captioner to rewrite. Reused automatically in every shot."
        ) {
            TextField("Optional notes for the captioner", text: descriptionBinding, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(3...)
            HStack(spacing: 10) {
                let isBlank = config.referenceDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Button(isBlank ? "Write with captioner" : "Rewrite with captioner", systemImage: "sparkles") {
                    draftWithCaptioner()
                }
                .disabled(draftingText || building || session.busy || (visualInputs.isEmpty && audioInput == nil))
                if draftingText { ProgressView().controlSize(.small) }
            }
        }
    }

    private var descriptionBinding: Binding<String> {
        Binding(
            get: { config.referenceDescription },
            set: { newValue in
                guard newValue != config.referenceDescription else { return }
                config.referenceDescription = newValue
                config.descriptionAuthoredByCaptioner = false
            }
        )
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if building {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress)
                }.font(.callout)
            } else if asset == nil, let reason = session.gpu.referenceAssetUnavailableReason {
                Text(reason).font(.callout).foregroundStyle(StudioStyle.supportingText)
                if !session.demoMode, !session.gpu.hasProvider {
                    RunPodAccountPrompt(message: nil)
                }
            } else if asset == nil, let summary = session.gpu.refPackBuildSummary {
                Text(summary)
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            if !building, let missing = missingInput {
                Text(missing).font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            if let asset, asset.hasRefPack { hubRow(asset) }
            HStack {
                Button(building && asset == nil ? "Cancel Build" : "Close") {
                    if building { session.cancel() } else { dismiss() }
                }
                .disabled(building && asset != nil)
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(asset == nil ? session.gpu.refPackBuildActionTitle : "Save Source Media") {
                    if config.role.supportsWhiteCut, cutOntoWhite, !inputsNeedingCut.isEmpty {
                        reviewingCuts = true
                    } else {
                        submit()
                    }
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.defaultAction)
                .disabled(building || draftingText || session.busy
                    || (asset == nil && session.gpu.referenceAssetUnavailableReason != nil)
                    || missingInput != nil)
            }
        }
        .padding(16)
        .instantPrintGround()
    }

    /// What the form still lacks before its main button can run, in the order the form asks for it.
    private var missingInput: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Give the RefPack a name." }
        if media.isEmpty { return "Choose source media." }
        if needsCompanionAudio { return "Choose the companion audio source clip." }
        return nil
    }

    private var needsCompanionAudio: Bool {
        entry?.hasCompanionAudio == true && companionAudio == nil
    }

    private func chooseMedia() {
        let pictures = ["png", "jpg", "jpeg", "webp"]
        let videos = ["mp4", "mov", "m4v"]
        let suffixes = switch config.role.requiredMediaKind {
        case .image: pictures
        case .video: videos
        case .audio: Array(ReferenceAssetPaths.supportedAudioExtensions)
        case nil: pictures + videos
        }
        let urls = chooseFiles(suffixes: suffixes, multiple: config.role != .audio)
        guard !urls.isEmpty else { return }
        let hadUncut = !inputsNeedingCut.isEmpty
        if config.role == .audio {
            media = urls
        } else {
            media += urls.filter { !media.contains($0) }
        }
        if config.role.supportsWhiteCut, !hadUncut, !inputsNeedingCut.isEmpty {
            cutOntoWhite = true
        }
    }

    private func chooseFiles(suffixes: [String], multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = suffixes.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = multiple
        panel.message = "Supported files: \(suffixes.sorted().joined(separator: ", "))"
        return panel.runModal() == .OK ? panel.urls : []
    }

    private func draftWithCaptioner() {
        draftingText = true
        errorText = ""
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        session.writeRefPackDescription(
            name: trimmedName.isEmpty ? config.role.displayName : trimmedName,
            role: config.role,
            userNotes: config.referenceDescription,
            sampleURLs: visualInputs.map(\.fileURL),
            audioURL: audioInput?.fileURL,
            apply: { written in
                draftingText = false
                config.referenceDescription = written
                config.descriptionAuthoredByCaptioner = true
            },
            onFailure: { error in
                draftingText = false
                errorText = error
            },
            onCancelled: { draftingText = false }
        )
    }

    private func submit(_ cuts: ApprovedCharacterCuts? = nil) {
        guard let directory else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = productionAsset?.slug ?? asset?.slug ?? ProjectReferenceLibrary.uniqueSlug(
            for: trimmedName,
            in: directory
        )
        let request = ReferenceAssetBuildRequest(
            slug: slug, name: trimmedName, trigger: restoration?.trigger, config: config,
            visualInputs: visualInputs, audioInput: audioInput
        )
        building = true
        progress = "Preparing source media…"
        errorText = ""
        if let asset {
            let buildID = asset.buildDirectory.lastPathComponent
            Task {
                defer { building = false }
                do {
                    _ = try await Task.detached(priority: .userInitiated) {
                        try ProjectReferenceSources.save(
                            request, buildID: buildID, approvedCuts: cuts, replacing: true, in: directory
                        )
                    }.value
                    cleanupOwnedTempFiles()
                    onBuild()
                    dismiss()
                } catch {
                    errorText = StudioSession.describe(error)
                }
            }
            return
        }
        session.buildReferenceAsset(
            request, in: directory, approvedCuts: cuts, onProgress: { progress = $0 },
            onSuccess: { _ in building = false; cleanupOwnedTempFiles(); onBuild(); dismiss() },
            onFailure: { errorText = $0; building = false },
            onCancelled: { building = false }
        )
    }

    private func cleanupOwnedTempFiles() {
        for url in ownedTrimmedTempURLs {
            try? FileManager.default.removeItem(at: url)
        }
        ownedTrimmedTempURLs.removeAll()
    }
}

private extension ProjectReferenceEditor {
    /// Serverless renders upload a missing RefPack themselves. This is the same upload, ahead of time.
    func hubRow(_ asset: ReferenceAssetRecord) -> some View {
        let repo = publishedRepo ?? (RefPackPublishing.pending(asset).isEmpty
            ? asset.receipt.hubSources?.last?.repo : nil)
        return HStack {
            if publishing {
                ProgressView().controlSize(.small)
                Text("Uploading to your private Hub repo…")
            } else if let repo {
                Label("On the Hub · \(repo)", systemImage: "checkmark.circle")
            } else {
                Label("Only on this Mac", systemImage: "internaldrive")
                Button("Publish to Hub") {
                    publishing = true
                    errorText = ""
                    Task {
                        do {
                            publishedRepo = try await session.publishRefPacks([asset]).last?.repo
                        } catch {
                            errorText = StudioSession.describe(error)
                        }
                        publishing = false
                    }
                }
                .disabled(building || session.busy || session.demoMode)
                .help("Uploads this RefPack to a private repo on your Hugging Face account for serverless renders.")
            }
        }
        .font(.callout).foregroundStyle(StudioStyle.supportingText)
    }
}
