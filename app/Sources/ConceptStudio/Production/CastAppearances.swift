import SwiftUI

/// Chooses which of an entry's appearances the page shows, and adds or names one.
struct CastAppearances: View {
    let session: StudioSession
    let asset: ProductionAsset
    let project: ProductionProject
    @State private var naming: Naming?

    private enum Naming: String, Identifiable {
        case copy, rename
        var id: Self {
            self
        }
    }

    var body: some View {
        if let entry = project.entry(of: asset) {
            controls(for: entry)
            if asset.role == .character { wardrobe }
        }
    }

    private var wardrobe: some View {
        let outfits = project.assets.filter { $0.role == .outfit }
        let worn = outfits.filter { asset.wears?.contains($0.slug) == true }
        return HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("Wears").font(.callout.weight(.semibold))
            Text(asset.wears == nil ? "Not chosen. Earlier shots keep their own outfits."
                : worn.isEmpty ? "No outfit" : worn.map(\.title).formatted(.list(type: .and)))
                .foregroundStyle(asset.wears == nil ? .secondary : .primary)
            Menu("Change") {
                ForEach(outfits) { outfit in
                    Toggle(outfit.title, isOn: Binding(
                        get: { asset.wears?.contains(outfit.slug) == true },
                        set: {
                            wear($0 ? worn.map(\.slug) + [outfit.slug] : worn.map(\.slug).filter { $0 != outfit.slug })
                        }
                    ))
                }
                if !outfits.isEmpty { Divider() }
                Button("No outfit") { wear([]) }
            }.fixedSize().accessibilityLabel("Change what \(asset.name) wears")
        }
    }

    private func wear(_ outfits: [String]) {
        guard var current = session.production,
              var changed = current.assets.first(where: { $0.id == asset.id }) else { return }
        changed.wears = outfits
        do {
            try current.storeAsset(changed)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func controls(for entry: WorldEntry) -> some View {
        HStack(spacing: 14) {
            if entry.appearances.count > 1 {
                Picker("Appearance", selection: Binding(
                    get: { asset.id }, set: { session.castSelection = $0 }
                )) {
                    ForEach(entry.appearances) { Text($0.appearance ?? "Default").tag($0.id) }
                }.fixedSize()
                CastLink("Name…") { naming = .rename }
            }
            CastLink("New appearance…") { naming = .copy }
        }
        .sheet(item: $naming) { naming in
            CastAppearanceSheet(session: session, asset: asset, copying: naming == .copy) {
                session.castSelection = $0.id
            }
        }
    }
}

/// Names a new appearance, or renames one.
private struct CastAppearanceSheet: View {
    let session: StudioSession
    let asset: ProductionAsset
    let copying: Bool
    let onSave: (ProductionAsset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var problem: String?

    private var title: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(copying ? "New appearance of \(asset.name)" : "Name this appearance").font(.title2.weight(.semibold))
            TextField("Name", text: $name, prompt: Text("For example, soaked travelling cloak"))
            if copying {
                Text("Starts with the same pictures and description. Change those, then build its RefPack.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(copying ? "Create" : "Save") { save() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint).disabled(title.isEmpty)
            }
        }.padding(24).frame(width: 420)
            .onAppear { if !copying { name = asset.appearance ?? "" } }
    }

    private func save() {
        guard var project = session.production else { return }
        do {
            let saved: ProductionAsset
            if copying {
                saved = try project.addAppearance(named: title, copying: asset.id)
            } else {
                guard var current = project.assets.first(where: { $0.id == asset.id }) else { return }
                current.appearance = title
                try project.storeAsset(current)
                saved = current
            }
            session.production = project
            onSave(saved)
            dismiss()
        } catch { problem = StudioSession.describe(error) }
    }
}
