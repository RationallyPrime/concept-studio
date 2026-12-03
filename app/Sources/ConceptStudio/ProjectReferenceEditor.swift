import AppKit
import ConceptCore
import ShotsMedia
import SwiftUI
import UniformTypeIdentifiers

struct ProjectReferenceEditor: View {
    @Bindable var session: StudioSession
    let asset: ReferenceAssetRecord?
    let onBuild: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var config: ConceptReferenceConfig
    @State private var media: [URL] = []
    @State private var companionAudio: URL?
    @State private var masks: [URL: URL] = [:]
    @State private var cutOntoWhite = true
    @State private var reviewingCuts = false
    @State private var building = false
    @State private var progress = ""
    @State private var errorText = ""

    init(session: StudioSession, asset: ReferenceAssetRecord? = nil, onBuild: @escaping () -> Void) {
        self.session = session
        self.asset = asset
        self.onBuild = onBuild
        _name = State(initialValue: asset?.name ?? "")
        var initial = ConceptReferenceConfig(role: asset?.role ?? .character)
        if let asset {
            initial.referenceDescription = asset.description
            initial.includeRefPack = asset.artifactURL(for: .refpackVisual) != nil || asset.hasRefPackAudio
            initial.includeRefMod = asset.hasRefMod
        }
        _config = State(initialValue: initial)
    }

    private var roles: [RefPackRole] {
        let productionRoles = RefPackRole.conceptPickerCases.filter { $0 != .reference }
        guard let asset, !productionRoles.contains(asset.role) else { return productionRoles }
        return productionRoles + [asset.role]
    }

    private var visualInputs: [ReferenceAssetBuildInput] {
        guard config.role != .audio else { return [] }
        return media.map {
            ReferenceAssetBuildInput(
                sampleID: $0.lastPathComponent, fileURL: $0,
                kind: Sources.isVideo(Sources.suffix(of: $0.lastPathComponent)) ? .video : .image, maskURL: masks[$0]
            )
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
                ReferenceBuildOptions(config: $config, maskCount: masks.count)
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
            TextField("Reference name", text: $name).textFieldStyle(.roundedBorder)
            Picker("Role", selection: $config.role) {
                ForEach(roles) { role in Text(role.title).tag(role) }
            }
            .disabled(asset != nil)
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
                    Text(url.lastPathComponent).lineLimit(1)
                    Spacer()
                    Button("Remove") {
                        media.removeAll { $0 == url }
                        masks[url] = nil
                    }
                    .accessibilityLabel("Remove \(url.lastPathComponent)")
                }
            }
            if config.role == .character { CharacterCutToggle(isOn: $cutOntoWhite) }
            if config.role != .audio, let asset, asset.hasRefPackAudio || asset.refModIncludesAudio {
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
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(building || session.busy
                    || (asset == nil && session.gpu.referenceAssetUnavailableReason != nil)
                    || media.isEmpty || needsCompanionAudio
                    || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || config.requestedFormats.isEmpty)
            }
        }
        .padding(16)
        .background(InstantPrint.ground)
    }

    private var needsCompanionAudio: Bool {
        guard let asset, config.role != .audio else { return false }
        return (asset.hasRefPackAudio || asset.refModIncludesAudio) && companionAudio == nil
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
            if let project = session.project {
                for url in urls where pictures.contains(url.pathExtension.lowercased()) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    masks[url] = try? TrainingLossMasks.validURL(for: url, in: project.directory)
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
        guard let project = session.project else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = asset?.slug ?? ProjectReferenceLibrary.uniqueSlug(for: trimmedName, in: project.directory)
        let request = ReferenceAssetBuildRequest(
            slug: slug, name: trimmedName, trigger: nil, config: config,
            visualInputs: visualInputs, audioInput: audioInput
        )
        building = true
        progress = "Preparing source media…"
        errorText = ""
        if let asset {
            let directory = project.directory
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
            request, approvedCuts: cuts, onProgress: { progress = $0 },
            onSuccess: { _ in building = false; onBuild(); dismiss() },
            onFailure: { errorText = $0; building = false },
            onCancelled: { building = false }
        )
    }
}
