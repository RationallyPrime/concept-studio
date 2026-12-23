import PrevisCore
import ShotsMedia
import SwiftUI

/// Who and what is in a scene, how they look, and who wears which outfit.
struct SceneCastSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let scene: PrevisScene
    @Environment(\.dismiss) private var dismiss
    @State private var draft: [SceneCastMember]
    @State private var problem: String?
    @State private var kept: [String] = []

    init(
        session: StudioSession, project: ProductionProject, store: ShotsStore, scene: PrevisScene,
        start: [SceneCastMember]
    ) {
        self.session = session
        self.project = project
        self.store = store
        self.scene = scene
        _draft = State(initialValue: project.savedSceneCast(scene.id) == nil ? start : project.sceneCast(scene.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Cast of \(scene.name)").font(.title2.weight(.semibold))
            if kept.isEmpty {
                Text(
                    "New shots start with this cast. Shots that already use it follow. A shot you gave its own cast "
                        + "changes only where it has the same person, place or outfit."
                )
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(draft, id: \.slug) { member in
                            row(member)
                            Divider()
                        }
                    }
                }
                .frame(minHeight: 120, maxHeight: 340)
                addMenu
            } else {
                Label(
                    kept.formatted(.list(type: .and)) + " kept the cast they had, because their blocking or their "
                        + "text depends on it. The other shots changed.",
                    systemImage: "person.2"
                ).fixedSize(horizontal: false, vertical: true)
            }
            if let problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
            HStack {
                if kept.isEmpty { Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction) }
                Spacer()
                Button(kept.isEmpty ? "Save cast" : "Done") { kept.isEmpty ? save() : dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
            }
        }
        .padding(24).frame(width: 480)
    }

    private func row(_ member: SceneCastMember) -> some View {
        let asset = project.assets.first { $0.slug == member.slug }
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 6) {
                Text(asset?.name ?? member.slug).fontWeight(.semibold)
                ShotAppearancePicker(project: project, slug: member.slug) { next in
                    draft = project.swapping(member.slug, for: next, in: draft)
                }
                if asset?.role == .outfit {
                    Picker("Worn by", selection: wearer(of: member)) {
                        Text("Nobody").tag(String?.none)
                        ForEach(people) { Text($0.title).tag(String?.some($0.slug)) }
                    }
                }
            }
            Spacer()
            Button("Remove") {
                draft.removeAll { $0.slug == member.slug }
                for index in draft.indices where draft[index].wornBy == member.slug {
                    draft[index].wornBy = nil
                }
            }.buttonStyle(.link)
        }
    }

    private var people: [ProductionAsset] {
        draft.compactMap { member in project.assets.first { $0.slug == member.slug && $0.role == .character } }
    }

    private func wearer(of member: SceneCastMember) -> Binding<String?> {
        Binding(get: { member.wornBy }, set: { person in
            for index in draft.indices {
                if draft[index].slug == member.slug {
                    draft[index].wornBy = person
                } else if person != nil, draft[index].wornBy == person { draft[index].wornBy = nil }
            }
        })
    }

    /// Another look of someone already here is a choice of appearance, so it isn't offered again.
    private var addMenu: some View {
        let used = Set(draft.map(\.slug))
        let free = project.assets.filter { asset in
            !used.contains(asset.slug) && !project.appearances(besides: asset.slug).contains { used.contains($0.slug) }
        }
        return Menu {
            ForEach(free) { asset in Button(asset.title) { draft.append(SceneCastMember(slug: asset.slug)) } }
        } label: {
            Label("Add from Cast & World", systemImage: "plus")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(free.isEmpty)
    }

    private func save() {
        guard session.flushShots(), let current = session.production, current.id == project.id else { return }
        do {
            kept = try current.changeSceneCast(draft, for: scene.id, in: store)
            if kept.isEmpty { dismiss() }
        } catch { problem = StudioSession.describe(error) }
    }
}

/// The scene's cast, from the shot in front of you.
struct SceneCastControls: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let plan: ShotPlan
    @State private var editing = false

    var body: some View {
        let own = plan.cast
        let whole = project.cast(own, bringingIn: cast)
        VStack(alignment: .leading, spacing: 8) {
            Button("Scene cast…") { editing = true }
                .help("Choose who and what is in this scene, and who wears which outfit.")
            if whole != own {
                Button("Use the scene’s cast") {
                    do {
                        try project.recast(shot, to: whole, in: store)
                    } catch { session.errorMessage = StudioSession.describe(error) }
                }
                .help("Bring in what the scene has. Anything only this shot has stays.")
            }
        }
        .buttonStyle(.link).controlSize(.small)
        .sheet(isPresented: $editing) {
            SceneCastSheet(session: session, project: project, store: store, scene: scene, start: own)
        }
    }

    /// Read from the scene's file, which undo and redo change too.
    private var cast: [SceneCastMember] {
        _ = store.historyRestores
        return project.sceneCast(scene.id)
    }
}

/// Which look of this person, place or thing is used.
struct ShotAppearancePicker: View {
    let project: ProductionProject
    let slug: String
    let choose: (String) -> Void

    var body: some View {
        if !project.appearances(besides: slug).isEmpty, let asset = project.assets.first(where: { $0.slug == slug }) {
            Picker("Appearance", selection: Binding(get: { slug }, set: { if $0 != slug { choose($0) } })) {
                ForEach(project.entry(of: asset)?.appearances ?? []) { Text($0.appearance ?? "Default").tag($0.slug) }
            }
        }
    }
}
