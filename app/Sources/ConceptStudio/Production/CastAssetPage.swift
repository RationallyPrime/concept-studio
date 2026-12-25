import PrevisCore
import ShotsMedia
import SwiftUI

struct CastAssetPage: View {
    @Bindable var session: StudioSession
    let asset: ProductionAsset
    let project: ProductionProject
    let build: ReferenceAssetRecord?
    let refresh: () -> Void
    var onOpenVoiceCasting: (() -> Void)?

    @State private var editing = false
    @State private var pictureStart: PictureStart?
    private enum BuildAction: String, Identifiable {
        case prepare, restore
        var id: Self {
            self
        }
    }

    private struct PictureTarget: Identifiable {
        let id: UUID
        let name: String
        let originalURL: URL
    }

    /// The pictures a cut review opens with, fixed when it opens. A `sheet(isPresented:)` reading page state
    /// could draw before that state was set and review picture 1 of 0.
    private struct CutReview: Identifiable {
        let id = UUID()
        let files: [URL]
        let existing: Bool
    }

    @State private var buildAction: BuildAction?
    @State private var cutReview: CutReview?
    @State private var recutTarget: PictureTarget?
    @State private var cropTarget: PictureTarget?
    @State private var pendingRecutAfterCropID: UUID?
    @State private var training: ProjectTrainingRecord?
    @State private var adapterSummary: AdapterDisplaySummary?
    @State private var movies: [SceneID: [ShotID: URL]] = [:]
    @State private var routes: [ShotRoute] = []
    @State private var progress = ""
    @State private var refPackText = ""
    @State private var writingText = false
    @State private var textError = ""
    @State private var buildEntry: ReferenceLibraryEntry?
    /// Bumped when the build sheet closes: restoring source media changes the files the entry is derived
    /// from without changing the build record.
    @State private var buildSheetClosings = 0
    private struct BuildEntryKey: Equatable {
        let build: ReferenceAssetRecord?
        let closings: Int
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text(asset.name)
                        .font(adapterSummary?.triggers.contains(asset.name) == true ? InstantPrint.display(size: 40)
                            : .system(size: 36, weight: .bold)).accessibilityAddTraits(.isHeader)
                    Text(assetSubtitle).font(.callout).foregroundStyle(.secondary)
                }
                CastAppearances(session: session, asset: asset, project: project)
                HStack(alignment: .top, spacing: 24) {
                    refPackSection.frame(maxWidth: .infinity, alignment: .leading)
                    adapterSection.frame(maxWidth: .infinity, alignment: .leading)
                }
                CastAssetVoiceSection(session: session, asset: asset, project: project, onOpen: onOpenVoiceCasting)
                refPackTextSection
                if let clip = asset.clip {
                    CastClipPrint(clip: clip, project: project)
                }
                if asset.role.defaultMediaKind == .image || asset.clip == nil { pictures }
                usedIn
                DisclosureGroup("Asset settings") {
                    if asset.adapterID != nil { adapterPicker }
                    Button("Rename asset…") { editing = true }
                }
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $editing) { CastAssetEditor(session: session, asset: asset) { _ in } }
        .sheet(item: $pictureStart) { start in
            CastPictureSheet(session: session, project: project, asset: asset, inputs: start.inputs)
        }
        .sheet(item: $cutReview) { review in
            CharacterCutReview(
                role: asset.role,
                inputs: review.files.map {
                    ReferenceAssetBuildInput(sampleID: $0.lastPathComponent, fileURL: $0, kind: .image)
                }
            ) { savePictures(review.files, existing: review.existing, review: $0) }
        }
        .sheet(item: $recutTarget) { target in
            CharacterCutReview(
                role: asset.role,
                inputs: [ReferenceAssetBuildInput(sampleID: target.name, fileURL: target.originalURL, kind: .image)]
            ) { cuts in
                replaceCut(cuts.files[target.originalURL], for: target.id)
            }
        }
        .sheet(item: $cropTarget, onDismiss: {
            guard let id = pendingRecutAfterCropID else { return }
            pendingRecutAfterCropID = nil
            beginRecut(pictureID: id)
        }, content: { target in
            RefPackPictureCropSheet(
                pictureName: target.name,
                imageURL: target.originalURL,
                session: session, project: project, asset: asset,
                role: asset.role
            ) { rectangle, recutAfter in
                if cropPicture(target.id, to: rectangle), recutAfter {
                    pendingRecutAfterCropID = target.id
                }
            }
        })
        .sheet(item: $buildAction, onDismiss: { buildSheetClosings += 1 }, content: buildSheet)
        .task(id: BuildEntryKey(build: build, closings: buildSheetClosings)) {
            buildEntry = await Task.detached(priority: .userInitiated) { [build, directory = project.directory] in
                build.map { ReferenceLibraryEntry(asset: $0, in: directory) }
            }.value
        }
        .onChange(of: asset.description, initial: true) { _, newValue in
            refPackText = newValue
        }
        .task(id: asset.adapterID) { await loadAdapter() }
        .task(id: project.scenes) { loadUsage() }
        .preference(key: ShotPrimaryAction.self, value: nextAction)
    }

    private func buildSheet(_ action: BuildAction) -> some View {
        let restoring = action == .restore ? buildEntry : nil
        return ProjectReferenceEditor(
            session: session, directory: project.directory, productionAsset: asset, entry: restoring,
            restoration: restoring.map { ReferenceSourceRestoration(entry: $0, owner: nil, conceptConfig: nil) },
            onBuild: refresh
        )
    }

    private var adapterSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Adapter").font(.headline)
            Divider()
            if let id = asset.adapterID {
                let run = training?.runs.max { $0.startedAt < $1.startedAt }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    if let run {
                        fact(
                            "Latest run",
                            [
                                run.rank > 0 ? "r\(run.rank)" : nil,
                                run.modelRow()?.displayName ?? run.trainer,
                            ].compactMap(\.self)
                                .joined(separator: ", ")
                        )
                        fact(
                            "Started",
                            run.startedAt.formatted(date: .abbreviated, time: .omitted)
                                + (run.estimatedGPUCostUSD.map { " · " + StudioMoney.format($0) } ?? "")
                        )
                    }
                    let checkpoints = Set(routes.filter { $0.method == .adapter }.compactMap(\.checkpoint)).sorted()
                    if !checkpoints.isEmpty { fact("In use", checkpoints.joined(separator: ", ")) }
                    if let summary = adapterSummary {
                        fact("Training data", "\(summary.count) samples · \(summary.finalCount) captions final")
                    }
                    if let result = training?.latestAdapterResult {
                        if case .saved = result.state {
                            fact("Delivery", "Saved on this Mac")
                        } else {
                            fact("Delivery", result.summary)
                        }
                    }
                    fact("Library", training == nil ? "Reconnect this adapter folder" : "Usable in any project")
                }.font(.callout)
                if training != nil {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { adapterLinks(id) }
                        VStack(alignment: .leading, spacing: 6) { adapterLinks(id) }
                    }
                } else {
                    CastLink("Reconnect adapter folder…") { reconnect(id) }
                }
            }
            ForEach(asset.hubAdapters) { adapter in
                Text("\(adapter.name) · \(adapter.variant.title)")
                    .font(.callout).lineLimit(2).help(adapter.source.repo + "/" + adapter.source.path)
                if !adapter.trigger.isEmpty {
                    Text(adapter.trigger).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if asset.adapterID == nil { adapterPicker }
        }
    }

    @ViewBuilder private func adapterLinks(_ id: UUID) -> some View {
        CastLink("Open the training journey") { session.openAdapter(id) }
        if training?.runs.isEmpty == false {
            CastLink("Compare checkpoints") { session.openAdapter(id, comparingCheckpoints: true) }
        }
    }

    private var adapterPicker: some View {
        Picker("Linked adapter", selection: Binding(get: { asset.adapterID }, set: { link($0) })) {
            Text("None").tag(nil as UUID?)
            if let id = asset.adapterID, !session.adapterLibrary.entries.contains(where: { $0.id == id }) {
                Text("Unlinked library folder").tag(Optional(id))
            }
            ForEach(session.adapterLibrary.entries) { entry in Text(entry.name).tag(Optional(entry.id)) }
        }.font(.caption)
    }

    private func fact(_ name: String, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private var pictures: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("RefPack source pictures").font(.headline)
                Text("· \(asset.pictures.count) of them" + (buildEntry.map {
                    " · \($0.refPackTokens) RefPack tokens"
                } ?? "")).font(.callout).foregroundStyle(.secondary)
                Spacer()
                if asset.role.defaultMediaKind == .image {
                    CastLink("Make or edit with AI…") { pictureStart = PictureStart() }
                    CastLink("Add pictures") { addPictures() }
                }
            }
            RefPackVisualPrepBanner(
                role: asset.role,
                urls: asset.pictures.compactMap { try? $0.source(in: project.directory) }
            )
            if let audioURL = buildEntry?.rebuildRequest?.audioInput?.fileURL {
                RefPackAudioPrepBar(audioURL: audioURL)
            }
            if !asset.pictures.isEmpty {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 148, maximum: 240))],
                    alignment: .leading,
                    spacing: 14
                ) {
                    ForEach(Array(asset.pictures.enumerated()), id: \.element.id) { index, picture in
                        CastPicturePrint(
                            picture: picture,
                            directory: project.directory,
                            role: asset.role,
                            needsCut: asset.needsPictureReview(picture),
                            canMoveEarlier: index > 0,
                            canMoveLater: index + 1 < asset.pictures.count,
                            onAI: { url in
                                pictureStart = PictureStart(PictureSource(file: url, name: picture.name))
                            },
                            onCrop: { beginCrop(for: picture) },
                            onRecut: { beginRecut(for: picture) },
                            onRevertToOriginal: { replaceCut(nil, for: picture.id) },
                            onMoveEarlier: { movePicture(picture.id, offset: -1) },
                            onMoveLater: { movePicture(picture.id, offset: 1) },
                            onRemove: { removePicture(picture.id) }
                        )
                    }
                }
            } else if let source = buildEntry?.previewURL {
                PrintPanel(padding: 6) {
                    PhotoView(url: source, fill: false).frame(height: 128)
                    Text("RefPack preview").font(.caption)
                }.frame(maxWidth: 220)
            }
        }
    }

    private var refPackSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("RefPack").font(.headline)
            Divider()
            if let buildEntry, buildEntry.hasRefPack {
                Text("Built · \(buildEntry.refPackTokens) tokens")
                    .font(.callout).monospacedDigit()
                RefPackHubRow(session: session, asset: buildEntry.asset).id(buildEntry.asset.buildDirectory)
                if let request = buildEntry.rebuildRequest {
                    Button("Rebuild RefPack") {
                        let updated = asset.rebuiltRequest(
                            from: request, description: refPackText, in: project.directory
                        )
                        session.buildReferenceAsset(
                            updated, in: project.directory, onProgress: { progress = $0 },
                            onSuccess: { _ in progress = ""; refresh() },
                            onFailure: { progress = ""; session.errorMessage = $0 },
                            onCancelled: { progress = "" }
                        )
                    }.disabled(session.busy || session.gpu.referenceAssetUnavailableReason != nil)
                } else {
                    Text("Source media is missing. Restore its original files to rebuild.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Restore source media…") { buildAction = .restore }
                }
            } else {
                Text("Build a RefPack to reuse \(asset.name) across shots.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Button(buildEntry?.hasRefPack == true ? "Build new RefPack…" : "Build RefPack…") {
                buildAction = .prepare
            }.disabled(session.busy)
            if !progress.isEmpty { ProgressView(progress) }
            if !session.demoMode, !session.gpu.hasProvider, !session.gpu.hasRunningPod {
                FilmSetupButton(session: session, operation: .refPack(needsWorker: true))
            }
            if let summary = session.gpu.refPackBuildSummary {
                Text(summary)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var refPackTextSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("RefPack text").font(.headline)
                Text("Reused automatically whenever this RefPack is attached to a shot.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField(
                "Leave empty to write from scratch with the captioner, or add notes to rewrite",
                text: $refPackText,
                axis: .vertical
            )
            .lineLimit(3...).textFieldStyle(.roundedBorder)
            HStack(spacing: 10) {
                let isBlank = refPackText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasMedia = !captionerMedia.visuals.isEmpty || captionerMedia.audio != nil
                Button(isBlank ? "Write with captioner" : "Rewrite with captioner", systemImage: "sparkles") {
                    rewriteRefPackText()
                }
                .disabled(writingText || session.busy || !hasMedia)
                if refPackText.trimmingCharacters(in: .whitespacesAndNewlines)
                    != asset.description.trimmingCharacters(in: .whitespacesAndNewlines) {
                    Button("Save text") { saveRefPackText(refPackText, byCaptioner: false) }
                        .disabled(writingText)
                }
                if writingText { ProgressView().controlSize(.small) }
            }
            if !textError.isEmpty { StudioNotice(textError, symbol: "exclamationmark.triangle") }
        }
    }

    private var usedScenes: [PrevisScene] {
        project.scenes.filter { !asset.usedShots(in: $0).isEmpty }
    }

    private var assetSubtitle: String {
        let name = asset.kindLabel.lowercased()
        let kind = (name.first.map { "aeiou".contains($0) } == true ? "an " : "a ") + name
        let count = usedScenes.reduce(0) { $0 + asset.usedShots(in: $1).count }
        let means = Set(routes.map(\.method.title)).sorted().map { "the " + $0 }
        return kind + " · in \(count) \(count == 1 ? "shot" : "shots") across "
            + "\(usedScenes.count) \(usedScenes.count == 1 ? "scene" : "scenes")"
            + (means.isEmpty ? "" : " · enters shots through " + means.joined(separator: " and "))
    }

    private var usedIn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Used in \(usedScenes.count) \(usedScenes.count == 1 ? "scene" : "scenes")").font(.headline)
            if usedScenes.isEmpty { Text("No shots use this asset yet.").foregroundStyle(.secondary) }
            ForEach(usedScenes) { scene in
                HStack(alignment: .center) {
                    Text(scene.name).font(.callout).foregroundStyle(.secondary).frame(width: 98, alignment: .leading)
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(asset.usedShots(in: scene)) { shot in
                                Button { session.openScene(scene.id, shotID: shot.id) } label: {
                                    HStack(spacing: 6) {
                                        if let url = movies[scene.id]?[shot.id] {
                                            PhotoView(url: url, fill: true).frame(width: 44, height: 30).clipped()
                                        }
                                        Text(shot.name).font(.caption.weight(.semibold))
                                    }.padding(4).foregroundStyle(InstantPrint.ink).background(InstantPrint.paper)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }
    }

    private var nextAction: ShotPrimaryAction.Action {
        let missing = asset.picturesNeedingCut.count
        let detail = "Shared by \(project.scenes.count) \(project.scenes.count == 1 ? "scene" : "scenes")"
            + (missing == 0 ? "" : " · \(missing) reference \(missing == 1 ? "picture needs" : "pictures need") work")
        if missing > 0 {
            return .init(title: "Review pictures", context: asset.name, detail: detail) {
                do {
                    let files = try asset.picturesNeedingCut
                        .map { try $0.source(in: project.directory, useCut: false) }
                    if !files.isEmpty { cutReview = CutReview(files: files, existing: true) }
                } catch { session.errorMessage = StudioSession.describe(error) }
            }
        }
        if let id = asset.adapterID, training?.latestAdapterResult == nil {
            return .init(
                title: training == nil ? "Reconnect adapter…" : "Open training journey",
                context: asset.name,
                detail: detail
            ) {
                if training == nil { reconnect(id) } else { session.openAdapter(id) }
            }
        }
        if asset.pictures.isEmpty, asset.role.defaultMediaKind == .image {
            return .init(title: "Add pictures", context: asset.name, detail: detail) { addPictures() }
        }
        return .init(
            title: buildEntry == nil ? "Build RefPack…" : "Build new RefPack…",
            context: asset.name,
            detail: detail,
            disabled: session.busy
        ) { buildAction = .prepare }
    }
}

private extension CastAssetPage {
    var captionerMedia: (visuals: [URL], audio: URL?) {
        let pictures = asset.pictures.compactMap { try? $0.source(in: project.directory) }
        let visuals = pictures.isEmpty
            ? (buildEntry?.rebuildRequest?.visualInputs.map(\.fileURL) ?? [])
            : pictures
        if visuals.isEmpty, let clip = asset.clip, let url = try? clip.source(in: project.directory) {
            return clip.excerpt.kind == .sound ? ([], url) : ([url], nil)
        }
        return (visuals, buildEntry?.rebuildRequest?.audioInput?.fileURL)
    }

    func rewriteRefPackText() {
        textError = ""
        writingText = true
        let media = captionerMedia
        session.writeRefPackDescription(
            name: asset.name,
            role: asset.role,
            userNotes: refPackText,
            sampleURLs: media.visuals,
            audioURL: media.audio,
            apply: { written in
                writingText = false
                refPackText = written
                saveRefPackText(written, byCaptioner: true)
            },
            onFailure: { error in
                writingText = false
                textError = error
            },
            onCancelled: { writingText = false }
        )
    }

    func saveRefPackText(_ text: String, byCaptioner: Bool) {
        guard var current = session.production, current.id == project.id,
              var updated = current.assets.first(where: { $0.id == asset.id }) else { return }
        updated.description = text.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.descriptionByCaptioner = byCaptioner
        do {
            try current.storeAsset(updated)
            session.production = current
        } catch {
            textError = StudioSession.describe(error)
        }
    }

    func reconnect(_ id: UUID) {
        if let folder = ProjectAccess.chooseFolder(prompt: "Link adapter") { session.relinkAdapter(id, to: folder) }
    }

    func addPictures() {
        let files = ProjectAccess.chooseImages()
        guard !files.isEmpty else { return }
        if asset.requiresCut {
            cutReview = CutReview(files: files, existing: false)
        } else {
            savePictures(files, existing: false, review: nil)
        }
    }

    func savePictures(_ files: [URL], existing: Bool, review: ApprovedCharacterCuts?) {
        guard var current = session.production, current.id == project.id else { return }
        do {
            if existing, let review {
                try current.approveCuts(review.files, originals: review.originals, for: asset.id)
            } else {
                let originals = review?.originals ?? []
                try current.addPictures(files, cuts: review?.files ?? [:], originals: originals, to: asset.id)
            }
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    func beginCrop(for picture: ProductionPicture) {
        do {
            let original = try picture.source(in: project.directory, useCut: false)
            cropTarget = PictureTarget(id: picture.id, name: picture.name, originalURL: original)
        } catch {
            session.errorMessage = StudioSession.describe(error)
        }
    }

    @discardableResult
    func cropPicture(_ pictureID: UUID, to rectangle: CGRect) -> Bool {
        guard var current = session.production, current.id == project.id else { return false }
        do {
            try current.cropPicture(pictureID, to: rectangle, in: asset.id)
            session.production = current
            return true
        } catch {
            session.errorMessage = StudioSession.describe(error)
            return false
        }
    }

    func beginRecut(pictureID: UUID) {
        guard let current = session.production, current.id == project.id,
              let latestAsset = current.assets.first(where: { $0.id == asset.id }),
              let picture = latestAsset.pictures.first(where: { $0.id == pictureID }) else { return }
        beginRecut(for: picture)
    }

    func beginRecut(for picture: ProductionPicture) {
        do {
            let original = try picture.source(in: project.directory, useCut: false)
            recutTarget = PictureTarget(id: picture.id, name: picture.name, originalURL: original)
        } catch {
            session.errorMessage = StudioSession.describe(error)
        }
    }

    func replaceCut(_ cutURL: URL?, for pictureID: UUID) {
        guard var current = session.production, current.id == project.id else { return }
        do {
            try current.replaceCut(cutURL, for: pictureID, in: asset.id)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    func removePicture(_ pictureID: UUID) {
        guard var current = session.production, current.id == project.id else { return }
        do {
            try current.removePicture(pictureID, from: asset.id)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    func movePicture(_ pictureID: UUID, offset: Int) {
        guard var current = session.production, current.id == project.id else { return }
        do {
            try current.movePicture(pictureID, offset: offset, in: asset.id)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    func link(_ id: UUID?) {
        guard var current = session.production, current.id == project.id,
              var linked = current.assets.first(where: { $0.id == asset.id }) else { return }
        linked.adapterID = id
        do {
            try current.storeAsset(linked)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    func loadAdapter() async {
        training = nil
        adapterSummary = nil
        guard let id = asset.adapterID, let folder = try? session.adapterLibrary.resolve(id) else { return }
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        training = ProjectTrainingRecord.load(from: folder)
        let summary = try? await AdapterDisplaySummary(directory: folder)
        if !Task.isCancelled { adapterSummary = summary }
    }

    func loadUsage() {
        var selectedRoutes: [ShotRoute] = []
        var thumbnails: [SceneID: [ShotID: URL]] = [:]
        for scene in usedScenes {
            if let edit = try? project.edit(for: scene.id) {
                thumbnails[scene.id] = try? project.chosenMovies(for: scene.id, edit: edit)
            }
            for shot in asset.usedShots(in: scene) {
                if let route = try? project.plan(sceneID: scene.id, shot: shot, scene: scene).routes
                    .first(where: { $0.slug == asset.slug }) { selectedRoutes.append(route) }
            }
        }
        movies = thumbnails
        routes = selectedRoutes
    }
}
