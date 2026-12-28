import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

struct StillSheet: View {
    @Bindable var session: StudioSession
    let project: ProductionProject
    let quote: () -> ProductionOperationQuote?
    let submit: @MainActor (StillBatch) async throws -> Void
    var serverlessPin: ServerlessRenderRoute.H3ImageServerlessPin? = ServerlessRenderRoute.currentH3ImagePin
    var submitServerless: (@MainActor (StillBatch, String, String, RefPackPublishing.Review?) async throws -> Void)?
    var hubTransport: any HTTPTransport = URLSessionTransport(timeout: 15)
    @Environment(\.dismiss) private var dismiss
    private var draft: StillDraft {
        get { session.stillDraft }
        nonmutating set { session.stillDraft = newValue }
    }

    @State private var gallery: [StillBatch] = []
    @State private var selected: StillBatch.Picture?
    @State private var prepared: StillBatch?
    @State private var renderRepos = ""
    private var preparing: Bool {
        session.editing
    }

    private var usesServerless: Bool {
        !session.demoMode && !session.compute.rental.mayBeBilling && serverlessPin != nil && submitServerless != nil
    }

    @State private var error: String?
    @State private var sceneID = ""
    @State private var shotID = ""
    @State private var reuseCast = false
    @State private var shotHasAssignments = false
    @State private var shotHasVisualRefPacks = false

    private var scene: PrevisScene? {
        project.scenes.first { $0.id == sceneID }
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
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(20).frame(width: 910, height: 686)
        .onAppear {
            sceneID = session.selectedSceneID ?? project.scenes.first?.id ?? ""
            shotID = scene?.shots.first?.id ?? ""
            refresh()
        }
        .onChange(of: sceneID) { shotID = scene?.shots.first?.id ?? "" }
        .onChange(of: [sceneID, shotID], initial: true) {
            reuseCast = false
            readAssignments()
        }
        .onChange(of: session.busy) { if !session.busy { refresh() } }
    }

    @ViewBuilder private var compose: some View {
        if let original = draft.original {
            HStack {
                PhotoView(url: project.directory.appendingPathComponent(original.path)).frame(width: 62, height: 72)
                VStack(alignment: .leading) {
                    Text("Edit this picture").font(.headline)
                    Text("The original stays in the project.").font(.caption)
                    Button("Start a new picture") { draft = StillDraft(); error = nil }
                }
            }
        } else {
            Text("Cast & World").font(.headline)
            Text(
                "Choose saved still RefPacks in picture order. Audio stays out. Leave all unchecked to use text alone."
            )
            .font(.callout).foregroundStyle(.secondary)
            ForEach(project.assets) { asset in assetRow(asset) }
            Picker("Canvas", selection: Binding(get: { draft.width }, set: { value in
                draft.width = value
                draft.height = value == 768 ? 1344 : value == 1344 ? 768 : 1024
            })) {
                Text("Portrait  ·  768 × 1344").tag(768)
                Text("Landscape  ·  1344 × 768").tag(1344)
                Text("Square  ·  1024 × 1024").tag(1024)
            }
        }
        Divider()
        Text(editing ? "What should change?" : "Describe the photograph").font(.headline)
        ShotWritingEditor(title: "Picture direction", text: $session.stillDraft.prompt, readOnly: false)
            .field(height: 84)
        Picker("Pictures", selection: $session.stillDraft.count) {
            Text("One").tag(1)
            Text("Four variations").tag(4)
        }.pickerStyle(.segmented)
        Text(usesServerless
            ? "Runs on RunPod Serverless and leaves any training pod alone. Video is a separate render."
            : "Uses the current H3 rental. Animation is a separate render with its own price.")
            .font(.caption).foregroundStyle(.secondary)
        Button("Review inputs and price…") { prepare() }
            .disabled(draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @ViewBuilder private func assetRow(_ asset: ProductionAsset) -> some View {
        let route = draft.routes.first { $0.slug == asset.slug }
        let builds = project.refPackBuilds(slug: asset.slug).filter { $0.artifact(for: .refpackVisual) != nil }
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { route != nil }, set: { active in
                if active, let build = builds.first {
                    draft.routes.append(ShotRoute(slug: asset.slug, buildID: build.buildDirectory.lastPathComponent))
                    if asset.role == .outfit, people.count == 1, let person = people.first {
                        assign(asset, to: person.slug)
                    }
                } else {
                    assign(nil, to: asset.slug)
                    draft.routes.removeAll { $0.slug == asset.slug }
                }
                error = nil
            })) {
                Text(asset.title)
                Text(builds.isEmpty ? "Needs a visual RefPack" : asset.role.title).foregroundStyle(.secondary)
            }.accessibilityLabel(asset.title).disabled(builds.isEmpty)
            if let route {
                if builds.count > 1 {
                    Picker("Build", selection: Binding(get: { route.buildID ?? "" }, set: { value in
                        if let index = draft.routes.firstIndex(where: { $0.slug == asset.slug }) {
                            draft.routes[index].buildID = value
                        }
                    })) {
                        ForEach(builds, id: \.buildDirectory) { build in
                            Text(build.buildDirectory.lastPathComponent).tag(build.buildDirectory.lastPathComponent)
                        }
                    }
                }
                if asset.role == .outfit {
                    Picker("Worn by", selection: Binding(get: { route.wornBy ?? "" }, set: { assign(asset, to: $0) })) {
                        if route.wornBy == nil { Text("Select a character").tag("") }
                        ForEach(people) { Text($0.title).tag($0.slug) }
                    }
                }
            }
        }
    }

    private func assign(_ asset: ProductionAsset?, to wearer: String) {
        var plan = ShotPlan(routes: draft.routes)
        plan.assignOutfit(asset?.slug, to: wearer, assets: project.assets)
        draft.routes = plan.routes
    }

    @ViewBuilder private func review(_ batch: StillBatch) -> some View {
        let isServerless = batch.quote == nil && usesServerless
        let pending = isServerless && batch.parent == nil
            ? project.refPacksPendingPublication(for: batch.routes, matching: batch.requiredRefPackDigests) : []
        let publication = !pending.isEmpty && session.huggingFace.isConnected ? session.huggingFace.username.map {
            RefPackPublishing.Review(owner: $0, files: pending.flatMap(\.files))
        } : nil
        let operation = FilmSetup.Operation.take(
            publish: isServerless && FilmSetup.needsPublisher(localPacks: !pending.isEmpty, repositories: renderRepos),
            long: false
        )
        let remaining = isServerless ? session.filmSetup(for: .h3Image).outstanding(for: operation) : []
        let retainedBlocked = isServerless && session.compute.jobs.hasUncollectedRetainedStills(in: project.directory)

        VStack(alignment: .leading, spacing: 12) {
            Text(isServerless ? "Review serverless H3 Image" : "Review before sending").font(.headline)
            Text("\(batch.seeds.count) × \(batch.width) × \(batch.height)  ·  \(batch.steps) steps")
            if let input = batch.input {
                let size = (try? batch.sourceURLSize(in: project)) ?? "Unknown size"
                if isServerless {
                    Text(input.role == "refpack"
                        ? "\(size) of visual references go to RunPod Serverless, "
                        + "including recognisable pictures. No audio."
                        : "Your original picture (\(size)) travels inline in this RunPod Serverless request.")
                } else {
                    Text(input.role == "refpack"
                        ? "\(size) of references go to this RunPod pod, including recognisable pictures. No audio."
                        : "Your original picture (\(size)) goes to your current RunPod pod.")
                }
                Text(batch.routes.compactMap { route in
                    project.assets.first { $0.slug == route.slug }?.name
                }.joined(separator: " · ")).font(.callout.bold())
            }
            if let publication {
                Text(
                    "\(publication.files.count) local RefPack file(s) will upload to your private dataset "
                        + "\(publication.owner)/\(RefPackPublishing.repoName) before rendering."
                )
                .font(.caption).foregroundStyle(.secondary)
            }
            Text(batch.prompt).textSelection(.enabled).font(.callout)
            Text(batch.checkpoint).font(.caption.monospaced()).textSelection(.enabled)
            Divider()
            if isServerless {
                let route = ServerlessRenderRoute.h3Image
                let ceiling = StudioMoney.format(route.maximumRate * route.timeout / 3600)
                Text(
                    "RunPod Serverless · execution up to \(ceiling) at \(StudioMoney.perHour(route.maximumRate)) "
                        + "for up to \(Int(route.timeout)) seconds. " + ComputePresentation.serverlessExtras
                )
                .font(.callout)
                if retainedBlocked {
                    Text("Collect the finished H3 Image batch in Compute before rendering another.")
                        .font(.caption).foregroundStyle(.red)
                }
                if !remaining.isEmpty {
                    FilmSetupView(
                        session: session, operation: operation, route: .h3Image, transport: hubTransport
                    )
                }
            } else if let quote = batch.quote {
                Text(quote.description).font(.callout)
            }
            Text("Only these stills will run. Video needs a separate approval.").font(.caption)
            HStack {
                Button("Back") { prepared = nil; error = nil }
                Button(batch.seeds.count == 4 ? "Make four pictures" : "Make one picture") {
                    render(batch, publication: publication)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!remaining.isEmpty || retainedBlocked)
            }
        }
        .task(id: isServerless ? session.gpu.runpodKeyFingerprint + String(session.providerCredentialRevision) : "") {
            guard isServerless else { return }
            await session.loadFilmConnections(operation)
            await session.filmAccounts.refresh(
                session, route: .h3Image, transport: hubTransport, h3ImagePin: serverlessPin
            )
        }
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
            Button("Edit this one") {
                draft = StillDraft(width: batch.width, height: batch.height, original: picture, count: 1)
                prepared = nil
                error = nil
            }.disabled(preparing || session.busy)
        }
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
            if !batch.routes.isEmpty, allowsPacks {
                Toggle("Add this picture’s RefPacks and replace matching assignments", isOn: $reuseCast)
            } else if !batch.routes.isEmpty {
                Text("LTX uses the picture as a first frame. Its RefPacks require MiniMax H3.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let adding = allowsPacks && reuseCast && !batch.routes.isEmpty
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

    func prepare() {
        error = nil
        let request = draft
        let serverless = usesServerless
        session.perform("Checking the visual inputs…", gate: .edit, usesPod: !serverless) {
            do {
                let quote = serverless ? nil : quote()
                let project = project
                let batch = try await Task.detached(priority: .userInitiated) {
                    try request.freeze(in: project, quote: quote, serverless: serverless)
                }.value
                try Task.checkCancellation()
                prepared = batch
                session.message = "Review inputs and price."
            } catch { self.error = StudioSession.describe(error) }
        }
    }

    func render(_ batch: StillBatch, publication: RefPackPublishing.Review?) {
        error = nil
        let serverless = batch.quote == nil && usesServerless
        session.perform("Making H3 pictures…", usesPod: !serverless) {
            do {
                if serverless, let submitServerless {
                    guard let token = session.checkedRenderToken(for: .h3Image) else {
                        throw StudioError.message("Check RunPod and Hugging Face access above before sending.")
                    }
                    try await submitServerless(batch, renderRepos, token, publication)
                } else {
                    try await submit(batch)
                }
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
