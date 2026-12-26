import SwiftUI

/// The World this film belongs to, and what can be done with it.
struct CastWorldControls: View {
    let session: StudioSession
    let project: ProductionProject
    /// Changes when a RefPack is built or imported, which the project itself doesn't record.
    let revision: Int
    /// Called when a World brought RefPacks into the film.
    let refresh: () -> Void
    @State private var membership: [UUID: WorldMembership] = [:]
    @State private var worlds: [WorldLibrary.World] = []
    @State private var loaded = false
    @State private var action: Action?
    @State private var hub: CastWorldHub.Purpose?

    enum Action: Identifiable {
        case save([UUID: WorldMembership]), update, use(WorldLibrary.World), versions(WorldLibrary.World)

        var id: String {
            switch self {
            case .save: "save"
            case .update: "update"
            case let .use(world): world.id.uuidString
            case .versions: "versions"
            }
        }
    }

    private struct Key: Equatable {
        let entries: [WorldEntry]
        let world: WorldPin
        let revision: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let pin = project.world
            VStack(alignment: .leading, spacing: 2) {
                Text("World").font(.caption).foregroundStyle(.secondary)
                Text(pin.name).font(.callout.weight(.semibold))
                Text(status(pin)).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }.accessibilityElement(children: .combine)
            if hasUpdate(pin) { CastLink("Update from \(pin.name)…") { action = .update } }
            if unsaved > 0, isHere(pin) { CastLink("Save to \(pin.name)…") { action = .save(membership) } }
            if let world = worlds.first(where: { $0.id == pin.worldID }), !world.isEmpty {
                CastLink("Earlier versions…") { action = .versions(world) }
                if world.isUnsent { CastLink("Publish…") { hub = .publish(world) } }
                if world.hub != nil, !world.isUnsent { CastLink("Check for changes…") { hub = .check(world) } }
            }
            if loaded, let commit = pin.hub, !hasVersion(pin) {
                CastLink("Download \(pin.name)…") { hub = .fetch(commit) }
            }
            if loaded, !isHere(pin) { CastLink("Keep \(pin.name) on this Mac") { restore() } }
            let others = worlds.filter { $0.id != pin.worldID && !$0.isEmpty }
            if !others.isEmpty {
                Menu {
                    ForEach(others) { world in Button(world.name) { action = .use(world) } }
                } label: {
                    Text("Use another World…").font(.system(size: 13, weight: .semibold)).underline()
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.leading, -3)
                .tint(StudioStyle.accent)
            }
            CastLink("Download a World…") { hub = .fetch(nil) }
        }
        .task(id: Key(entries: project.entries, world: project.world, revision: revision)) { await load() }
        .sheet(item: $hub) { purpose in
            CastWorldHub(session: session, purpose: purpose) { Task { await load() } }
        }
        .sheet(item: $action) { action in
            if case let .versions(world) = action {
                CastWorldVersions(session: session, world: world, membership: membership, finished: refresh)
            } else {
                CastWorldSheet(session: session, project: project, action: action, finished: refresh)
            }
        }
    }

    private var unsaved: Int {
        membership.values.count { $0 != .shared } + (project.styleDiffersFromWorld ? 1 : 0)
    }

    private func isHere(_ pin: WorldPin) -> Bool {
        worlds.contains { $0.id == pin.worldID }
    }

    /// The World can be here without the exact version this film uses.
    private func hasVersion(_ pin: WorldPin) -> Bool {
        worlds.contains { $0.id == pin.worldID && $0.versions.contains { $0.id == pin.version } }
    }

    private func hasUpdate(_ pin: WorldPin) -> Bool {
        worlds.first { $0.id == pin.worldID }?.versions.last.map { $0.id != pin.version } ?? false
    }

    private func status(_ pin: WorldPin) -> String {
        guard loaded else { return "" }
        if !isHere(pin) { return "Not on this Mac. The film has its own copy of everything it uses." }
        if pin.isNew, project.entries.isEmpty,
           !project.styleDiffersFromWorld { return "Made with this film. Nothing in it yet." }
        if hasUpdate(pin) { return "A newer version is ready." }
        let own = membership.values.count { $0 == .own }, changed = membership.values.count { $0 == .changed }
        let parts = [
            changed > 0 ? "\(changed) changed here" : nil, own > 0 ? "\(own) only in this film" : nil,
            project.styleDiffersFromWorld ? "style changed here" : nil,
        ].compactMap(\.self)
        return parts.isEmpty ? "Up to date" : parts.joined(separator: " · ")
    }

    /// Without the World's versions there is nothing to save to or go back to, so the film's own copy starts them here.
    private func restore() {
        guard var current = session.production, current.id == project.id else { return }
        do {
            try current.restoreWorld(in: session.worldLibrary)
            session.production = current
            refresh()
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func load() async {
        let project = project, library = session.worldLibrary
        (worlds, membership) = await Task.detached(priority: .userInitiated) {
            (library.worlds(), (try? project.worldMembership()) ?? [:])
        }.value
        loaded = true
    }
}

private struct CastWorldSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let action: CastWorldControls.Action
    let finished: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var note = ""
    @State private var chosen: Set<UUID> = []
    @State private var sendsStyle = false
    @State private var working = false
    @State private var problem: String?
    @State private var kept: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.title2.weight(.semibold))
            Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !kept.isEmpty {
                Label(
                    kept.formatted(.list(type: .and)) + " changed both here and in the World. This film kept its own.",
                    systemImage: "person.2"
                ).fixedSize(horizontal: false, vertical: true)
            } else {
                fields
            }
            if let problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
            HStack {
                if kept.isEmpty {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working)
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(kept.isEmpty ? confirm : "Done") { kept.isEmpty ? run() : dismiss() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(working || !ready)
            }
        }
        .padding(24).frame(width: 440).interactiveDismissDisabled(working)
        .onAppear {
            if case let .save(membership) = action {
                name = project.world.name
                chosen = Set(membership.filter { project.world.isNew || $0.value == .changed }.keys)
                sendsStyle = project.styleDiffersFromWorld
            }
        }
    }

    @ViewBuilder private var fields: some View {
        switch action {
        case let .save(membership):
            if project.world.isNew { TextField("World name", text: $name) }
            ForEach(project.entries.filter { membership[$0.id] != .shared }) { entry in
                Toggle(isOn: Binding(
                    get: { chosen.contains(entry.id) },
                    set: { if $0 { chosen.insert(entry.id) } else { chosen.remove(entry.id) } }
                )) {
                    Text(entry.name)
                    Text(membership[entry.id] == .own ? "New to the World" : "Changed in this film")
                        .foregroundStyle(.secondary)
                }
            }
            if project.styleDiffersFromWorld, let style = project.chosenStyle {
                Toggle(isOn: $sendsStyle) {
                    Text("Style: \(style.rawValue)")
                    Text("New shots in the World’s films start with it").foregroundStyle(.secondary)
                }
            }
            TextField("What changed", text: $note, prompt: Text("For example, Nora’s scar"))
        case .update, .use, .versions:
            EmptyView()
        }
    }

    private var title: String {
        switch action {
        case .save: "Save to \(project.world.name)"
        case .update: "Update from \(project.world.name)"
        case let .use(world), let .versions(world): "Use \(world.name)"
        }
    }

    private var explanation: String {
        switch action {
        case .save where project.world.isNew:
            "Other films can then use these characters, locations and artifacts. Scenes, takes, voice auditions, "
                + "style references, clips and sounds stay in this film."
        case .save:
            "This makes a new version. Other films keep the version they have until you update them."
        case .update:
            "Anything you changed in this film stays as it is here. Finished takes don’t change."
        case .use, .versions:
            "This film moves from “\(project.world.name)” to it. Its characters, locations and artifacts are added "
                + "beside the ones the film already has."
        }
    }

    private var confirm: String {
        switch action {
        case .save: "Save"
        case .update: "Update"
        case .use, .versions: "Use World"
        }
    }

    private var ready: Bool {
        switch action {
        case .save: (!chosen.isEmpty || sendsStyle) && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .update, .use, .versions: true
        }
    }

    private func run() {
        guard session.flushShots(), let current = session.production, current.id == project.id else { return }
        let library = session.worldLibrary, action = action, name = name, note = note, chosen = chosen
        let sendsStyle = sendsStyle
        working = true
        problem = nil
        Task {
            defer { working = false }
            do {
                let (changed, kept) = try await Task.detached(priority: .userInitiated) {
                    var changed = current
                    var kept: [String] = []
                    switch action {
                    case .save: try changed.saveToWorld(chosen, style: sendsStyle, note: note, named: name, in: library)
                    case .update: kept = try changed.updateFromWorld(in: library)
                    case let .use(world), let .versions(world):
                        guard let latest = world.versions.last else { break }
                        kept = try changed.useWorld(world.id, version: latest.id, in: library)
                    }
                    return (changed, kept)
                }.value
                if session.production?.id == changed.id { session.production = changed }
                finished()
                self.kept = kept
                if kept.isEmpty { dismiss() }
            } catch { problem = StudioSession.describe(error) }
        }
    }
}
