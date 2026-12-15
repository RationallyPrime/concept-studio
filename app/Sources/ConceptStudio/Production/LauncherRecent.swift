import AppKit

struct LauncherRecent: Identifiable {
    let path: String
    var scene: String?
    var adapter: UUID?
    var kind: ProjectFolderKind?
    var name: String
    var detail: String
    var picture: NSImage?
    var opened: Date?
    var id: String {
        path + "\u{0}" + (scene ?? "")
    }

    @MainActor static func read(_ session: StudioSession, resolve: (Data) throws -> URL) async -> [Self] {
        var rows: [Self] = []
        for entry in session.recents.entries {
            if Task.isCancelled { break }
            let fallback = Self(
                path: entry.path,
                name: URL(fileURLWithPath: entry.path).lastPathComponent,
                detail: "Project folder",
                opened: entry.lastOpened
            )
            do {
                let url = try resolve(entry.bookmark)
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                switch try ProjectFolderKind.identify(at: url) {
                case .adapter:
                    let summary = try await AdapterDisplaySummary(directory: url)
                    let item = session.adapterLibrary.entry(for: url)
                    let step = item?.lastStep
                    let amount = step == .review ? "\(summary.finalCount) of \(summary.count)"
                        : "\(summary.count) \(summary.hasClips ? "samples" : summary.count == 1 ? "photo" : "photos")"
                    await rows.append(Self(
                        path: entry.path,
                        adapter: item?.id,
                        kind: .adapter,
                        name: summary.trigger ?? url.lastPathComponent,
                        detail: "Adapter · \(step?.title ?? "Images"), \(amount)",
                        picture: picture(summary.thumbnail),
                        opened: entry.lastOpened
                    ))
                case .production where LocalFile.isPlaceholder(ProjectFolderKind.production.recordURL(in: url)):
                    rows.append(fallback)
                case .production:
                    let project = try ProductionProject.open(at: url)
                    let visits = project.scenes.compactMap { scene in
                        entry.sceneVisits?[scene.id].map { (scene, $0) }
                    }
                    if visits.isEmpty {
                        await rows.append(Self(
                            path: entry.path,
                            kind: .production,
                            name: project.name,
                            detail: project.membershipLabel,
                            picture: picture(project.representativePicture()),
                            opened: entry.lastOpened
                        ))
                    }
                    for (scene, date) in visits {
                        let count = scene.shots.count
                        let label = "\(count) \(count == 1 ? "shot" : "shots")"
                        await rows.append(Self(
                            path: entry.path,
                            scene: scene.id,
                            kind: .production,
                            name: scene.name,
                            detail: "\(project.name) · \(label)",
                            picture: picture(project.representativePicture(for: scene)),
                            opened: date
                        ))
                    }
                case nil: rows.append(fallback)
                }
            } catch { rows.append(fallback) }
        }
        return Array(
            rows.sorted { ($0.opened ?? .distantPast) > ($1.opened ?? .distantPast) }
                .prefix(RecentProjects.limit)
        )
    }

    @MainActor private static func picture(_ url: URL?) async -> NSImage? {
        guard let url, !LocalFile.isPlaceholder(url) else { return nil }
        return await PhotoThumbnails.load(.init(url: url, pixels: 512))
    }
}
