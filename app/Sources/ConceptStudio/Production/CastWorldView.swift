import PrevisCore
import ShotsMedia
import SwiftUI

struct CastWorldView: View {
    @Bindable var session: StudioSession

    @Environment(\.colorScheme) private var scheme
    @State private var makingStills = false
    @State private var showingVoiceCasting = false
    @State private var castingRoleID: UUID?
    @State private var adding = false
    @State private var importing = false
    @State private var importingHub = false
    @State private var records: [ReferenceAssetRecord] = []
    @State private var revision = 0
    @State private var adapterStates: [UUID: String] = [:]
    @State private var width: CGFloat = 0

    /// Voice casting needs the width, and has its own way back, so the list goes when there is not room for both.
    private var showsList: Bool {
        !(session.showsVoiceCasting && showingVoiceCasting) || width >= 170 + VoiceCastingView.minimumWidth
    }

    var body: some View {
        if let project = session.production {
            HSplitView {
                if showsList {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Cast & World").font(.system(size: 17, weight: .bold))
                            Spacer()
                            CastLink("Add…") { adding = true }
                        }
                        List(selection: Binding(
                            get: { showingVoiceCasting ? nil : session.castSelection },
                            set: { newValue in
                                showingVoiceCasting = false
                                session.castSelection = newValue
                            }
                        )) {
                            ForEach(CastGroup.allCases, id: \.self) { group in
                                let assets = project.assets.filter { CastGroup(role: $0.role) == group }
                                if !assets.isEmpty {
                                    Section(group.rawValue) {
                                        ForEach(assets) { asset in
                                            HStack(spacing: 9) {
                                                let preview = asset.pictures.first
                                                    .flatMap { try? $0.source(in: project.directory) }
                                                    ?? records.first { $0.slug == asset.slug }?.previewURL
                                                if let preview {
                                                    PhotoView(url: preview, fill: true).frame(width: 32, height: 32)
                                                        .clipped()
                                                } else {
                                                    Image(systemName: "photo").frame(width: 32, height: 32)
                                                }
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(asset.name).font(.callout.weight(.semibold))
                                                    if let appearance = asset.appearance {
                                                        Text(appearance).font(.caption)
                                                    }
                                                    Text(status(of: asset)).font(.caption)
                                                        .foregroundStyle(asset.picturesNeedingCut
                                                            .isEmpty ? AnyShapeStyle(.secondary) :
                                                            AnyShapeStyle(scheme == .dark ? InstantPrint
                                                                .attention : InstantPrint.attentionText))
                                                }
                                            }.tag(asset.id)
                                        }
                                    }
                                }
                            }
                        }.listStyle(.plain).scrollContentBackground(.hidden)
                        Divider()
                        CastWorldControls(session: session, project: project, revision: revision) { revision += 1 }
                        if session.showsVoiceCasting {
                            CastLink("Voice casting…") { openVoiceCasting(in: project) }
                        }
                        CastLink("H3 Image…") { makingStills = true }
                        CastLink("Bring in from another project…") { importing = true }
                        CastLink("Import from Hugging Face…") { importingHub = true }
                    }
                    .padding(12).frame(
                        minWidth: 170,
                        idealWidth: 232,
                        maxWidth: 254,
                        maxHeight: .infinity,
                        alignment: .top
                    )
                }
                if session.showsVoiceCasting, showingVoiceCasting {
                    VoiceCastingView(
                        session: session,
                        project: project,
                        selectedRoleID: $castingRoleID,
                        onClose: {
                            if let roleID = castingRoleID { session.castSelection = roleID }
                            showingVoiceCasting = false
                        }
                    )
                } else if let asset = project.assets.first(where: { $0.id == session.castSelection }) {
                    CastAssetPage(
                        session: session,
                        asset: asset,
                        project: project,
                        build: records.first { $0.slug == asset.slug },
                        refresh: { revision += 1 },
                        onOpenVoiceCasting: session.showsVoiceCasting ? {
                            castingRoleID = project.voiceOwner(of: asset).id
                            showingVoiceCasting = true
                        } : nil
                    )
                    .id(asset.id)
                } else {
                    ContentUnavailableView(
                        "Your shared cast and world",
                        systemImage: "person.2",
                        description: Text("Add a person, outfit, item, place or style for your scenes.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .preference(key: ShotPrimaryAction.self, value: .init(
                        title: "Add asset…",
                        context: "Cast & World",
                        detail: "\(project.assets.count) assets"
                    ) {
                        adding = true
                    })
                }
            }
            // Takes the width offered, whatever the panes inside would like.
            .frame(minWidth: 0, maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .task(id: revision) {
                let folder = project.directory
                records = await Task.detached(priority: .userInitiated) {
                    ProjectReferenceLibrary.records(in: folder)
                }.value
                for id in Set(project.assets.compactMap(\.adapterID)) {
                    guard let training = try? session.adapterLibrary.trainingRecord(for: id) else {
                        adapterStates[id] = "Reconnect adapter"
                        continue
                    }
                    switch training.latestAdapterResult?.state {
                    case .pushed, .saved: adapterStates[id] = "Adapter ready"
                    case .training: adapterStates[id] = "Adapter training"
                    case .pending: adapterStates[id] = "Awaiting delivery"
                    case .failed: adapterStates[id] = "Training failed"
                    case nil: adapterStates[id] = "Linked adapter"
                    }
                }
                if !project.assets
                    .contains(where: { $0.id == session.castSelection }) {
                    session.castSelection = project.assets.first?.id
                }
            }
            .sheet(isPresented: $makingStills) {
                StillSheet(
                    session: session, project: project,
                    submitServerless: { batch, token, publication in
                        try await session.submitServerlessStills(
                            batch, in: project, token: token, publication: publication
                        )
                    }
                )
            }
            .sheet(isPresented: $adding) {
                CastAssetEditor(session: session) { asset in session.castSelection = asset.id }
            }
            .sheet(isPresented: $importingHub) {
                HubArtifactImportSheet(session: session, project: project) { asset, _ in
                    session.castSelection = asset.id
                    revision += 1
                }
            }
            .sheet(isPresented: $importing) {
                CastAssetCopySheet(session: session) { asset in session.castSelection = asset.id; revision += 1 }
            }
            .onAppear {
                if session.screenplay.takeVoices() { openVoiceCasting(in: project) }
            }
            .onChange(of: session.showsVoiceCasting) { _, visible in
                if !visible { showingVoiceCasting = false }
            }
        }
    }

    private func openVoiceCasting(in project: ProductionProject) {
        if let selected = project.assets.first(where: { $0.id == session.castSelection }),
           selected.role == .character || selected.voiceCasting != nil {
            castingRoleID = project.voiceOwner(of: selected).id
        } else {
            castingRoleID = project.characterAssets.first?.id
        }
        showingVoiceCasting = true
    }

    private func status(of asset: ProductionAsset) -> String {
        let count = asset.picturesNeedingCut.count
        if count > 0 { return count == 1 ? "1 picture needs work" : "\(count) pictures need work" }
        if records.contains(where: { $0.slug == asset.slug && $0.hasRefPack }) { return "RefPack ready" }
        if !asset.hubAdapters.isEmpty { return "Imported adapter ready" }
        if let id = asset.adapterID { return adapterStates[id] ?? "Linked adapter" }
        return asset.pictures.isEmpty ? "Not built yet" : "Ready to build RefPack"
    }
}

struct CastLink: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 13, weight: .semibold)).underline()
        }.buttonStyle(.plain).foregroundStyle(StudioStyle.accent)
    }
}

private enum CastGroup: String, CaseIterable {
    case people = "People"
    case outfits = "Outfits"
    case items = "Items"
    case places = "Places"
    case styles = "Styles"
    case other = "Other references"

    init(role: ReferenceAssetRole) {
        self = switch role {
        case .character: .people
        case .outfit: .outfits
        case .item: .items
        case .location: .places
        case .style: .styles
        case .subject, .reference, .video, .motion, .audio: .other
        }
    }
}

struct CastAssetEditor: View {
    @Bindable var session: StudioSession
    let asset: ProductionAsset?
    let onSave: (ProductionAsset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var role: ReferenceAssetRole

    init(session: StudioSession, asset: ProductionAsset? = nil, onSave: @escaping (ProductionAsset) -> Void) {
        self.session = session
        self.asset = asset
        self.onSave = onSave
        _name = State(initialValue: asset?.name ?? "")
        _role = State(initialValue: asset?.role ?? .character)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(asset == nil ? "Add to Cast & World" : "Rename asset").font(.title2.weight(.semibold))
            TextField("Name", text: $name)
            Picker("Role", selection: $role) {
                ForEach(ReferenceAssetRole.allCases) { role in Text(role.title).tag(role) }
            }.disabled(asset != nil)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 400)
    }

    private func save() {
        guard var project = session.production else { return }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = asset ?? project.newAsset(name: title, role: role)
        changed.name = title
        do {
            try project.storeAsset(changed)
            session.production = project
            onSave(changed)
            dismiss()
        } catch { session.errorMessage = StudioSession.describe(error) }
    }
}
