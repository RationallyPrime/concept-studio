import SwiftUI

/// The World's versions on this Mac, and what this film changed since the one it uses.
struct CastWorldVersions: View {
    let session: StudioSession
    let world: WorldLibrary.World
    let membership: [UUID: WorldMembership]
    let finished: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var working = false
    @State private var message: String?
    @State private var restored: Set<UUID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Versions of \(world.name)").font(.title2.weight(.semibold))
            Text("Only this film moves. Finished takes, and RefPacks built since, stay in it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List {
                Section("Versions") {
                    ForEach(world.versions.reversed()) { version in
                        row(version.note.isEmpty ? "Saved" : version.note, detail: version.date.formatted(
                            date: .abbreviated, time: .shortened
                        )) {
                            if session.production?.world?.version == version.id {
                                Text("In this film").foregroundStyle(.secondary)
                            } else {
                                Button("Use") { run { try $0.useWorldVersion(version.id, in: $1) } }
                            }
                        }
                    }
                }
                if !changed.isEmpty {
                    Section("Changed in this film") {
                        ForEach(changed) { entry in
                            row(entry.name, detail: nil) {
                                Button("Undo changes") {
                                    run {
                                        try $0.undoChanges(to: entry.id, in: $1)
                                        return []
                                    } done: { restored.insert(entry.id) }
                                }
                            }
                        }
                    }
                }
            }
            if let message { StudioNotice(message, symbol: "info.circle") }
            HStack {
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 480, height: 440).disabled(working).interactiveDismissDisabled(working)
    }

    private var changed: [WorldEntry] {
        (session.production?.entries ?? []).filter { membership[$0.id] == .changed && !restored.contains($0.id) }
    }

    private func row(_ title: String, detail: String?, @ViewBuilder trailing: () -> some View) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            trailing()
        }
    }

    private func run(
        _ change: @escaping @Sendable (inout ProductionProject, WorldLibrary) throws -> [String],
        done: @escaping () -> Void = {}
    ) {
        guard session.flushShots(), let current = session.production else { return }
        let library = session.worldLibrary
        working = true
        message = nil
        Task {
            defer { working = false }
            do {
                let (project, kept) = try await Task.detached(priority: .userInitiated) {
                    var project = current
                    let kept = try change(&project, library)
                    return (project, kept)
                }.value
                if session.production?.id == project.id { session.production = project }
                done()
                finished()
                if !kept.isEmpty {
                    message = "\(kept.formatted(.list(type: .and))) changed in this film, so this film kept its own."
                }
            } catch { message = StudioSession.describe(error) }
        }
    }
}
