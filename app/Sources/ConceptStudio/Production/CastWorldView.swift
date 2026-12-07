import PrevisCore
import ShotsMedia
import SwiftUI

struct CastWorldView: View {
    @Bindable var session: StudioSession

    @State private var adding = false
    @State private var importing = false
    @State private var records: [ReferenceAssetRecord] = []
    @State private var revision = 0

    var body: some View {
        if let project = session.production {
            HSplitView {
                VStack(alignment: .leading, spacing: 12) {
                    Button("Add asset…", systemImage: "plus") { adding = true }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    List(selection: $session.castSelection) {
                        ForEach(CastGroup.allCases, id: \.self) { group in
                            let assets = project.assets.filter { CastGroup(role: $0.role) == group }
                            if !assets.isEmpty {
                                Section(group.rawValue) {
                                    ForEach(assets) { asset in
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(asset.name)
                                            Text(status(of: asset)).font(.caption).foregroundStyle(.secondary)
                                        }.tag(asset.id)
                                    }
                                }
                            }
                        }
                    }.listStyle(.sidebar)
                    Button("Bring in from another project…") { importing = true }
                }
                .padding(12).frame(minWidth: 170, idealWidth: 208, maxWidth: 280, maxHeight: .infinity, alignment: .top)
                if let asset = project.assets.first(where: { $0.id == session.castSelection }) {
                    CastAssetPage(
                        session: session,
                        asset: asset,
                        project: project,
                        build: records.first { $0.slug == asset.slug },
                        refresh: { revision += 1 }
                    )
                    .id(asset.id)
                } else {
                    ContentUnavailableView(
                        "Your shared cast and world",
                        systemImage: "person.2",
                        description: Text("Add a person, outfit, item, place or style for your scenes.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .task(id: revision) {
                let folder = project.directory
                records = await Task.detached(priority: .userInitiated) {
                    ProjectReferenceLibrary.records(in: folder)
                }.value
                if !project.assets
                    .contains(where: { $0.id == session.castSelection }) {
                    session.castSelection = project.assets.first?.id
                }
            }
            .sheet(isPresented: $adding) {
                CastAssetEditor(session: session) { asset in session.castSelection = asset.id }
            }
            .sheet(isPresented: $importing) {
                CastAssetCopySheet(session: session) { asset in session.castSelection = asset.id; revision += 1 }
            }
        }
    }

    private func status(of asset: ProductionAsset) -> String {
        if asset.adapterID != nil { return "Linked adapter" }
        if records.contains(where: { $0.slug == asset.slug }) { return "Reference built" }
        return asset.pictures.isEmpty ? "Text only" : "\(asset.pictures.count) pictures"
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
        case .character, .subject: .people
        case .outfit: .outfits
        case .item: .items
        case .location: .places
        case .style: .styles
        case .reference, .video, .motion, .audio: .other
        }
    }
}

struct CastAssetEditor: View {
    @Bindable var session: StudioSession
    let asset: ProductionAsset?
    let onSave: (ProductionAsset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var description: String
    @State private var role: ReferenceAssetRole

    init(session: StudioSession, asset: ProductionAsset? = nil, onSave: @escaping (ProductionAsset) -> Void) {
        self.session = session
        self.asset = asset
        self.onSave = onSave
        _name = State(initialValue: asset?.name ?? "")
        _description = State(initialValue: asset?.description ?? "")
        _role = State(initialValue: asset?.role ?? .character)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(asset == nil ? "Add to Cast & World" : "Edit asset").font(.title2.weight(.semibold))
            TextField("Name", text: $name)
            Picker("Role", selection: $role) {
                ForEach(ReferenceAssetRole.allCases) { role in Text(role.title).tag(role) }
            }.disabled(asset != nil)
            TextField("Description for shots", text: $description, axis: .vertical).lineLimit(2 ... 5)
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
        changed.description = description
        do {
            try project.storeAsset(changed)
            session.production = project
            onSave(changed)
            dismiss()
        } catch { session.errorMessage = StudioSession.describe(error) }
    }
}
