import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

struct StillSheet: View {
    @Bindable var session: StudioSession
    let project: ProductionProject
    let submitServerless: @MainActor (StillBatch, String, RefPackPublishing.Review?) async throws -> Void
    var hubTransport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @Environment(\.stillWorkerLoadsAdapters) private var loadsAdapters
    @Environment(\.dismiss) private var dismiss
    private var draft: StillDraft {
        get { session.stillDraft }
        nonmutating set { session.stillDraft = newValue }
    }

    @State private var gallery: [StillBatch] = []
    @State private var selected: StillBatch.Picture?
    @State private var prepared: StillBatch?
    private var preparing: Bool {
        session.editing
    }

    @State private var error: String?
    @State private var priorPrompt: String?
    @State private var sceneID = ""
    @State private var shotID = ""
    @State private var reuseCast = false
    @State private var shotHasAssignments = false
    @State private var shotHasVisualRefPacks = false
    @State private var adapters: [String: [StillAdapterChoice]] = [:]
    @State private var published: [String: [TrainedModel]] = [:]
    @State private var fetching: TrainedModel?

    private var scene: PrevisScene? {
        project.scenes.first { $0.id == sceneID }
    }

    /// The shot open in the film, or the first one of another scene.
    private var startingShot: String {
        let open = session.sceneShots?.currentShot?.id
        return (scene?.shots.first { $0.id == open } ?? scene?.shots.first)?.id ?? ""
    }

    private var chosen: StillBatch? {
        gallery.first { $0.id == selected?.batch }
    }

    private var editing: Bool {
        draft.original != nil
    }

    private var people: [ProductionAsset] {
        project.assets.filter { asset in
            asset.role == .character && draft.routes.contains { $0.slug == asset.slug }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Make or edit with AI").font(.title2.weight(.semibold))
                Text("H3 Image").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            HStack(alignment: .top, spacing: 18) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let prepared { review(prepared) } else { compose }
                    }.padding(2).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 319)
                .disabled(preparing || session.busy)
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    if let selected, let chosen { preview(selected, batch: chosen) } else {
                        ContentUnavailableView(
                            "Choose a starting frame", systemImage: "photo.on.rectangle.angled",
                            description: Text(
                                "Make four variations or one picture. Each original and edit stays in this project."
                            )
                        )
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if preparing { ProgressView("Checking the visual inputs…").controlSize(.small) }
            if session.busy { ProgressView(session.message).controlSize(.small) }
            if let error { FailureNotice(error) }
        }
        .padding(20).frame(width: 910, height: 686)
        .onAppear {
            if draft == StillDraft() { draft = StillDraft(shape: project.defaultShape) }
            sceneID = session.selectedSceneID ?? project.scenes.first?.id ?? ""
            shotID = startingShot
            refresh()
        }
        .onChange(of: sceneID) { shotID = startingShot }
        .onChange(of: [sceneID, shotID], initial: true) {
            reuseCast = false
            readAssignments()
        }
        .onChange(of: session.busy) { if !session.busy { refresh() } }
        .onChange(of: project.assets, initial: true) { findAdapters() }
        .sheet(item: $fetching) { trained in
            if case let .hub(repo) = trained.place {
                let linked = project.assets.first { $0.adapterID == trained.adapter }?.id
                HubArtifactImportSheet(
                    session: session, project: project, start: .init(repo: repo, asset: linked)
                ) { asset, adapter in
                    guard let adapter, adapter.isCompatible(with: .h3Image) else { return }
                    choose(ShotRoute(slug: asset.slug, method: .adapter, importedAdapterID: adapter.id), for: asset)
                }
            }
        }
    }

    @ViewBuilder private var compose: some View {
        if let original = draft.original {
            HStack {
                PhotoView(url: project.directory.appendingPathComponent(original.path)).frame(width: 62, height: 72)
                VStack(alignment: .leading) {
                    Text("Edit this picture").font(.headline)
                    Text("The original stays in the project.").font(.caption)
                    if let used = (try? project.stillBatch(original.batch))?.adapters {
                        Text("Keeps \(StillAdapterReview.summary(used, in: project)).").font(.caption)
                    }
                    Button("Start a new picture") { draft = StillDraft(shape: project.defaultShape); error = nil }
                }
            }
        } else {
            Text("Cast & World").font(.headline)
            Text(
                loadsAdapters
                    ? "Choose who and what is in the picture. A RefPack shows the model your pictures. An adapter "
                    + "was trained on them. Leave all unchecked to use text alone."
                    : "Choose saved still RefPacks in picture order. Audio stays out. "
                    + "Leave all unchecked to use text alone."
            )
            .font(.callout).foregroundStyle(.secondary)
            ForEach(project.assets) { asset in assetRow(asset) }
            Picker("Shape", selection: Binding(
                get: {
                    ShotAspect.choices.first { $0.stillCanvas == ShotCanvas(width: draft.width, height: draft.height) }
                },
                set: { shape in if let shape { draft.take(shape) } }
            )) {
                ForEach(ShotAspect.choices, id: \.self) { shape in
                    let size = shape.stillCanvas
                    Text("\(shape.rawValue)  ·  \(String(size.width)) × \(String(size.height))")
                        .tag(ShotAspect?.some(shape))
                }
            }
        }
        Divider()
        Text(editing ? "What should change?" : "Describe the photograph").font(.headline)
        ShotWritingEditor(title: "Picture direction", text: $session.stillDraft.prompt, readOnly: false)
            .field(height: 84)
        ImprovePromptControls(
            session: session, direction: $session.stillDraft.prompt, previous: $priorPrompt, film: project,
            request: improveRequest
        )
        Picker("Pictures", selection: $session.stillDraft.count) {
            Text("One").tag(1)
            Text("Four variations").tag(4)
        }.pickerStyle(.segmented)
        Text("Runs on RunPod Serverless and leaves any training pod alone. Video is a separate render.")
            .font(.caption).foregroundStyle(.secondary)
        Button("Review inputs and price…") { prepare() }
            .disabled(draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func assetRow(_ asset: ProductionAsset) -> some View {
        StillCastRow(
            asset: asset,
            builds: project.refPackBuilds(slug: asset.slug).filter { $0.artifact(for: .refpackVisual) != nil },
            adapters: adapters[asset.slug] ?? [], published: published[asset.slug] ?? [], people: people,
            adaptersReady: loadsAdapters, route: draft.routes.first { $0.slug == asset.slug },
            select: { choose($0, for: asset) }, wear: { assign(asset, to: $0) }, fetch: { fetching = $0 }
        )
    }

    /// Keep the asset's place in picture order when only its settings change.
    private func choose(_ route: ShotRoute?, for asset: ProductionAsset) {
        let index = draft.routes.firstIndex { $0.slug == asset.slug }
        if let route, let index {
            draft.routes[index] = route
        } else if let route {
            draft.routes.append(route)
            if asset.role == .outfit, people.count == 1, let person = people.first { assign(asset, to: person.slug) }
        } else {
            assign(nil, to: asset.slug)
            draft.routes.removeAll { $0.slug == asset.slug }
        }
        error = nil
    }

    private func assign(_ asset: ProductionAsset?, to wearer: String) {
        var plan = ShotPlan(routes: draft.routes)
        plan.assignOutfit(asset?.slug, to: wearer, assets: project.assets)
        draft.routes = plan.routes
    }

    @ViewBuilder private func review(_ batch: StillBatch) -> some View {
        let pending = batch.parent == nil
            ? project.refPacksPendingPublication(for: batch.routes, matching: batch.requiredRefPackDigests) : []
        let publication = !pending.isEmpty && session.huggingFace.isConnected ? session.huggingFace.username.map {
            RefPackPublishing.Review(owner: $0, files: pending.flatMap(\.files))
        } : nil
        let operation = FilmSetup.Operation.take(
            publish: !pending.isEmpty || !batch.localAdapters.isEmpty, long: false,
            privateInputs: !batch.requiredHubDigests.isEmpty
        )
        let remaining = session.filmSetup(for: .h3Image).outstanding(for: operation)
        let retainedBlocked = session.compute.jobs.hasUncollectedRetainedStills(in: project.directory)

        VStack(alignment: .leading, spacing: 12) {
            Text("Review serverless H3 Image").font(.headline)
            Text("\(batch.seeds.count) × \(batch.width) × \(batch.height)  ·  \(batch.steps) steps")
            reviewInputs(batch, publication: publication)
            Text(batch.prompt).textSelection(.enabled).font(.callout)
            Text(batch.checkpoint).font(.caption.monospaced()).textSelection(.enabled)
            Divider()
            let route = ServerlessRenderRoute.h3Image
            let ceiling = StudioMoney.format(route.maximumRate * route.timeout / 3600)
            Text(
                "RunPod Serverless · execution up to \(ceiling) at \(StudioMoney.perHour(route.maximumRate)) "
                    + "for up to \(Int(route.timeout)) seconds. " + ComputePresentation.serverlessExtras
            )
            .font(.callout)
            if session.compute.rental.mayBeBilling {
                Text("Stop the render pod in Compute before sending pictures to Serverless. Training can continue.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if batch.adapters != nil, let limit = AdapterModel.h3Image.limit(loadsAdapters: loadsAdapters) {
                Text(limit + " Choose a RefPack.").font(.caption).foregroundStyle(.red)
            }
            if retainedBlocked {
                Text("Collect the finished H3 Image batch in Compute before rendering another.")
                    .font(.caption).foregroundStyle(.red)
            }
            if !remaining.isEmpty {
                ForEach(remaining, id: \.self) { Label($0.title, systemImage: "circle.dotted") }
                FilmSetupButton(
                    session: session, operation: operation, route: .h3Image, transport: hubTransport
                )
            }
            Text("Only these stills will run. Video needs a separate approval.").font(.caption)
            HStack {
                Button("Back") { prepared = nil; error = nil }
                Button(batch.seeds.count == 4 ? "Make four pictures" : "Make one picture") {
                    render(batch, publication: publication)
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    !remaining.isEmpty || retainedBlocked || session.compute.rental.mayBeBilling
                        || (batch.adapters != nil && !loadsAdapters)
                )
            }
        }
        .task(id: session.gpu.runpodKeyFingerprint + String(session.providerCredentialRevision)) {
            await session.loadFilmConnections(operation)
            await session.filmAccounts.refresh(
                session, route: .h3Image, transport: hubTransport
            )
        }
    }

    @ViewBuilder private func reviewInputs(
        _ batch: StillBatch, publication: RefPackPublishing.Review?
    ) -> some View {
        if let input = batch.input {
            let size = (try? batch.sourceURLSize(in: project)) ?? "Unknown size"
            Text(input.role == "refpack"
                ? "\(size) of visual references go to RunPod Serverless, "
                + "including recognisable pictures. No audio."
                : "Your original picture (\(size)) travels inline in this RunPod Serverless request.")
            Text(batch.packRoutes.compactMap { route in
                project.assets.first { $0.slug == route.slug }?.name
            }.joined(separator: " · ")).font(.callout.bold())
        }
        if let adapters = batch.adapters { StillAdapterReview(project: project, adapters: adapters) }
        if let publication {
            Text(
                "\(publication.files.count) local RefPack file(s) will upload to your private dataset "
                    + "\(publication.owner)/\(RefPackPublishing.repoName) before rendering."
            )
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func filmstrip(_ picture: StillBatch.Picture) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) {
                ForEach(gallery) { group in
                    ForEach(group.pictures) { item in
                        Button {
                            selected = item
                            reuseCast = false
                        } label: {
                            PhotoView(url: project.directory.appendingPathComponent(item.path))
                                .frame(width: 68, height: 83)
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "sparkles").font(.caption).padding(3).background(.thinMaterial)
                                }
                                .overlay { if item == picture { Rectangle().stroke(StudioStyle.accent, lineWidth: 2) } }
                        }.buttonStyle(.plain)
                            .accessibilityLabel("Picture \(item.index + 1) in \(group.created.formatted())")
                    }
                }
            }
        }.frame(height: 91)
    }

    @ViewBuilder private func preview(_ picture: StillBatch.Picture, batch: StillBatch) -> some View {
        PhotoView(url: project.directory.appendingPathComponent(picture.path))
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
        HStack {
            Text("H3 Image  ·  Seed \(batch.seeds[picture.index])").font(.caption.monospacedDigit())
            if let cost = batch.gpuCost {
                Text("Batch ≈ \(StudioMoney.format(cost))").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Make again…") { makeAgain(batch) }
                .help("Uses the same direction, cast and settings with new seeds.")
                .disabled(preparing || session.busy)
            Button("Edit this one") {
                draft = StillDraft(width: batch.width, height: batch.height, original: picture, count: 1)
                prepared = nil
                error = nil
            }.disabled(preparing || session.busy)
        }
        if let used = batch.adapters {
            Text(StillAdapterReview.summary(used, in: project)).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
        filmstrip(picture)
        Divider()
        if let scene {
            HStack {
                Picker("Scene", selection: $sceneID) {
                    ForEach(project.scenes, id: \.id) { Text($0.name).tag($0.id) }
                }
                Picker("Shot", selection: $shotID) {
                    ForEach(scene.shots, id: \.id) { Text($0.name).tag($0.id) }
                }
            }
            if let shot = scene.shots.first(where: { $0.id == shotID }) {
                let canvas = shot.canvas.pixelSize
                if canvas.width * batch.height != canvas.height * batch.width {
                    Text(
                        "Centre crop to \(canvas.width) × \(canvas.height). Check the shot preview before rendering."
                    )
                    .foregroundStyle(.secondary).font(.caption)
                }
            }
            let allowsPacks = scene.shots.first { $0.id == shotID }?.model == .h3
            if !batch.packRoutes.isEmpty, allowsPacks {
                Toggle("Add this picture’s RefPacks and replace matching assignments", isOn: $reuseCast)
            } else if !batch.packRoutes.isEmpty {
                Text("LTX uses the picture as a first frame. Its RefPacks require MiniMax H3.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let adding = allowsPacks && reuseCast && !batch.packRoutes.isEmpty
            if shotHasAssignments, !adding {
                Text("This shot keeps its assignments. For the frame alone, remove them in Cast & References.")
                    .font(.caption)
            }
            if adding || (allowsPacks && shotHasVisualRefPacks) {
                Text("Visual RefPacks can change the opening pose and framing.")
                    .font(.caption).foregroundStyle(InstantPrint.attentionText)
            }
            HStack {
                Text("Replaces the first-frame guide. No video is queued.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Set first frame") { approve(picture, scene: scene) }
                    .disabled(shotID.isEmpty || session.busy || preparing)
            }
        } else {
            Text("Create a scene to use this picture as a first frame.").foregroundStyle(.secondary)
        }
    }
}

private extension StillSheet {
    /// The picture being edited, or one picture of everything chosen from Cast & World.
    func improveRequest() throws -> PicturePrompt.Request {
        var pictures: [PicturePrompt.Reference] = []
        if let original = draft.original {
            let data = try Data(contentsOf: original.file(in: project))
            try pictures.append(PicturePrompt.reference(data, label: "Picture 1, the picture being edited"))
        } else {
            for route in draft.routes {
                guard let asset = project.assets.first(where: { $0.slug == route.slug }),
                      let picture = asset.pictures.first else { continue }
                let wearer = project.assets.first { $0.slug == route.wornBy }.map { ", worn by \($0.name)" } ?? ""
                let data = try Data(contentsOf: picture.source(in: project.directory))
                try pictures.append(PicturePrompt.reference(
                    data, label: "\(asset.title), \(asset.role.displayName)\(wearer)"
                ))
            }
        }
        return try PicturePrompt.Request(
            pictures: pictures,
            guide: PicturePrompt.h3ImageGuide(width: draft.width, height: draft.height, editing: editing)
        )
    }

    func readAssignments() {
        shotHasAssignments = false
        shotHasVisualRefPacks = false
        guard let scene, let shot = scene.shots.first(where: { $0.id == shotID }) else { return }
        do {
            let routes = try project.plan(sceneID: scene.id, shot: shot, scene: scene).routes
            shotHasAssignments = !routes.isEmpty
            shotHasVisualRefPacks = routes.contains { route in
                guard route.method == .refpack,
                      let asset = project.assets.first(where: { $0.slug == route.slug }),
                      let record = try? project.refPackRecord(for: route, asset: asset) else { return false }
                return record.artifact(for: .refpackVisual) != nil
            }
        } catch { self.error = StudioSession.describe(error) }
    }

    func refresh(_ batch: UUID? = nil) {
        do {
            gallery = try project.stillGallery()
            if let batch { selected = gallery.first { $0.id == batch }?.pictures.first }
            if selected == nil { selected = gallery.first?.pictures.first }
        } catch { self.error = StudioSession.describe(error) }
    }

    func findAdapters() {
        adapters = [:]
        published = [:]
        for asset in project.assets {
            let folder = asset.adapterID.flatMap { try? session.adapterLibrary.resolve($0) }
            adapters[asset.slug] = StillAdapterChoice.choices(for: asset, folder: folder)
            if let id = asset.adapterID, let folder {
                published[asset.slug] = TrainedModel.published(in: folder, adapter: id, model: .h3Image)
            }
        }
    }

    /// Bookmarks and trigger words of the training runs this picture uses.
    func training(for routes: [ShotRoute]) throws -> StillTraining {
        var training = StillTraining()
        for route in routes where route.method == .adapter && route.importedAdapterID == nil {
            guard let id = project.assets.first(where: { $0.slug == route.slug })?.adapterID else { continue }
            training.folders[id] = try session.adapterLibrary.resolve(id)
            training.triggers[id] = try session.adapterLibrary.triggers(for: id)
        }
        return training
    }

    func makeAgain(_ batch: StillBatch) {
        do {
            prepared = try batch.repeated(in: project)
            error = nil
        } catch { self.error = StudioSession.describe(error) }
    }

    func prepare() {
        error = nil
        let request = draft
        let training: StillTraining
        do { training = try self.training(for: request.routes) } catch {
            self.error = StudioSession.describe(error)
            return
        }
        session.perform("Checking the visual inputs…", gate: .edit, usesPod: false) {
            do {
                let project = project
                let batch = try await Task.detached(priority: .userInitiated) {
                    try request.freeze(in: project, quote: nil, serverless: true, training: training)
                }.value
                try Task.checkCancellation()
                prepared = batch
                session.message = "Review inputs and price."
            } catch { self.error = StudioSession.describe(error) }
        }
    }

    func render(_ batch: StillBatch, publication: RefPackPublishing.Review?) {
        error = nil
        session.perform("Making H3 pictures…", usesPod: false) {
            do {
                guard let token = session.checkedRenderToken(
                    for: .h3Image, privateInputs: !batch.requiredHubDigests.isEmpty
                ) else {
                    throw StudioError.message("Check the accounts above before sending.")
                }
                try await submitServerless(batch, token, publication)
                refresh(batch.id)
                reuseCast = false
                prepared = nil
            } catch {
                prepared = nil
                self.error = StudioSession.describe(error)
                throw error
            }
        }
    }

    func approve(_ picture: StillBatch.Picture, scene: PrevisScene) {
        guard let shot = scene.shots.first(where: { $0.id == shotID }) else { return }
        do {
            try project.setFirstFrame(picture, scene: scene, shot: shot, reuseCast: reuseCast && shot.model == .h3)
            session.message = "First frame saved for \(shot.name)."
            dismiss()
        } catch { self.error = StudioSession.describe(error) }
    }
}

private extension StillBatch {
    func sourceURLSize(in project: ProductionProject) throws -> String {
        guard let input, let url = ReferenceAssetPaths.confinedURL(
                  relativePath: input.retainedPath,
                  in: project.directory
              ),
              let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw StudioError.message("Restore the selected picture or RefPack.")
        }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
