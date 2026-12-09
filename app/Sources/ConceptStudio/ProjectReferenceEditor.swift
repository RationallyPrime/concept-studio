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
    @State private var masks: [URL: URL] = [:]
    @State private var cutOntoWhite: Bool
    @State private var reviewingCuts = false
    @State private var building = false
    @State private var progress = ""
    @State private var errorText = ""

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
        var initialConfig = restoration?.config ?? ConceptReferenceConfig(role: productionAsset?.role ?? .character)
        var pictures: [ReferenceAssetBuildInput] = []
        if let productionAsset {
            initialConfig.referenceDescription = productionAsset.description
            if let directory, entry == nil, productionAsset.role.defaultMediaKind == .image {
                pictures = productionAsset.pictures.compactMap { picture in
                    guard let file = try? picture.source(in: directory) else { return nil }
                    return ReferenceAssetBuildInput(
                        sampleID: picture.name, fileURL: file, kind: .image,
                        originalURL: picture.approvedCut
                            .flatMap { _ in try? picture.source(in: directory, useCut: false) }
                    )
                }
                _media = State(initialValue: pictures.map(\.fileURL))
            }
        }
        productionInputs = Dictionary(pictures.map { ($0.fileURL, $0) }, uniquingKeysWith: { first, _ in first })
        _config = State(initialValue: initialConfig)
        _cutOntoWhite = State(initialValue: restoration?.cutOntoWhite ?? (productionAsset == nil))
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
            var input = productionInputs[url] ?? ReferenceAssetBuildInput(
                sampleID: url.lastPathComponent, fileURL: url,
                kind: Sources.isVideo(Sources.suffix(of: url.lastPathComponent)) ? .video : .image
            )
            input.maskURL = masks[url]
            return input
        }
    }

    private var audioInput: ReferenceAssetBuildInput? {
        let url = config.role == .audio ? media.first : companionAudio
        return url.map { ReferenceAssetBuildInput(sampleID: $0.lastPathComponent, fileURL: $0, kind: .audio) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(asset == nil ? "Add reference" : "Add reference source media")
                    .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                form
                mediaSection
                ReferenceBuildOptions(
                    config: $config, maskCount: masks.count,
                    canRestoreMasks: asset != nil && config.role != .audio
                )
                if let notice = restoration?.settingsNotice { StudioNotice(notice) }
                if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            }
            .disabled(building)
            .padding(24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .frame(width: 650, height: 570)
        .interactiveDismissDisabled(building)
        .sheet(isPresented: $reviewingCuts) {
            CharacterCutReview(inputs: visualInputs) { submit($0) }
        }
    }

    private var form: some View {
        StudioSection(title: "Name and role") {
            TextField("Reference name", text: $name).textFieldStyle(.roundedBorder).disabled(productionAsset != nil)
            Picker("Role", selection: $config.role) {
                ForEach(roles) { role in Text(role.title).tag(role) }
            }
            .disabled(asset != nil || productionAsset != nil)
            .onChange(of: config.role) { _, _ in
                media = []
                companionAudio = nil
                masks = [:]
            }
            Text(config.role.guidance).font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Optional prompt hint", text: $config.referenceDescription, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1 ... 3)
        }
    }

    private var mediaSection: some View {
        StudioSection(title: "Source media") {
            Button("Choose Media…", systemImage: "folder") { chooseMedia() }
            ForEach(media, id: \.self) { url in
                HStack {
                    Text(productionInputs[url]?.sampleID ?? url.lastPathComponent).lineLimit(1)
                    Spacer()
                    if asset != nil, config.includeRefMod, config.useMasksForRefMod,
                       !Sources.isVideo(Sources.suffix(of: url.lastPathComponent)), config.role != .audio {
                        Button(masks[url] == nil ? "Choose Mask…" : "Change Mask…") {
                            if let mask = chooseFiles(suffixes: ["png"], multiple: false).first { masks[url] = mask }
                        }
                        .accessibilityLabel("Choose mask for \(url.lastPathComponent)")
                        if masks[url] != nil {
                            Button("Clear Mask") { masks[url] = nil }
                                .accessibilityLabel("Clear mask for \(url.lastPathComponent)")
                        }
                    }
                    Button("Remove") {
                        media.removeAll { $0 == url }
                        masks[url] = nil
                    }
                    .accessibilityLabel("Remove \(url.lastPathComponent)")
                }
            }
            if config.role == .character { CharacterCutToggle(isOn: $cutOntoWhite) }
            if let restoration, missingMasks {
                Text("Add \(restoration.maskCount) original RefMod mask(s), or turn masks off in Export formats.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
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
        }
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
            } else if asset == nil, let rate = session.gpu.referenceAssetHourlyRate {
                Text("Uses your running cloud GPU at \(StudioMoney.perHour(rate)).")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            HStack {
                Button(building && asset == nil ? "Cancel Build" : "Close") {
                    if building { session.cancel() } else { dismiss() }
                }
                .disabled(building && asset != nil)
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button(asset == nil ? "Build on GPU Pod" : "Save Source Media") {
                    if config.role == .character, cutOntoWhite { reviewingCuts = true } else { submit() }
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.defaultAction)
                .disabled(building || session.busy
                    || (asset == nil && session.gpu.referenceAssetUnavailableReason != nil)
                    || media.isEmpty || needsCompanionAudio || missingMasks
                    || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || config.requestedFormats.isEmpty)
            }
        }
        .padding(16)
        .background(InstantPrint.ground)
    }

    private var needsCompanionAudio: Bool {
        entry?.hasCompanionAudio == true && companionAudio == nil
    }

    private var missingMasks: Bool {
        config.includeRefMod && config.useMasksForRefMod && masks.count < (restoration?.maskCount ?? 0)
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
        if config.role == .audio {
            media = urls
        } else {
            media += urls.filter { !media.contains($0) }
            if let directory {
                for url in urls where pictures.contains(url.pathExtension.lowercased()) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    masks[url] = try? TrainingLossMasks.validURL(for: url, in: directory)
                }
            }
        }
    }

    private func chooseFiles(suffixes: [String], multiple: Bool) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = suffixes.compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = multiple
        panel.message = "Supported files: \(suffixes.sorted().joined(separator: ", "))"
        return panel.runModal() == .OK ? panel.urls : []
    }

    private func submit(_ cuts: ApprovedCharacterCuts? = nil) {
        guard let directory else { return }
        if config.includeRefMod, config.useMasksForRefMod, let restoration,
           visualInputs.count(where: { $0.maskURL != nil && cuts?.files[$0.fileURL] == nil }) < restoration.maskCount {
            errorText = "Keep the original for masked images, or turn RefMod masks off in Export formats."
            return
        }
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
            onSuccess: { _ in building = false; onBuild(); dismiss() },
            onFailure: { errorText = $0; building = false },
            onCancelled: { building = false }
        )
    }
}
