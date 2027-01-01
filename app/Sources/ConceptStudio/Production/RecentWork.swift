import AppKit

/// One film or adapter on the opening screen.
struct RecentWork: Identifiable {
    enum Kind { case film, adapter, unreadable }

    let path: String
    let kind: Kind
    var name: String
    var detail: String
    var picture: NSImage?
    var opened: Date?
    /// Where a film was left: the scene last opened, or its first.
    var scene: (id: String, name: String)?
    var adapter: UUID?
    /// What the film is waiting for, newest first.
    var waiting: [Decision] = []

    struct Decision: Identifiable {
        let id: String
        let title: String
        let scene: String
    }

    var id: String {
        path
    }

    /// Newest first. The first one is drawn large, so it alone gets a large picture and its open decisions.
    /// `show` gets the first one as soon as it is ready, then the whole list.
    @MainActor static func read(
        _ session: StudioSession, resolve: (Data) throws -> URL, show: ([Self]) -> Void
    ) async {
        var rows: [Self] = []
        let entries = session.recents.entries.sorted {
            ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast)
        }
        for entry in entries {
            if Task.isCancelled { return }
            do {
                let url = try resolve(entry.bookmark)
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let isFirst = rows.isEmpty
                switch try ProjectFolderKind.identify(at: url) {
                case .adapter: try await rows.append(adapter(at: url, entry: entry, session: session, large: isFirst))
                case .production where !LocalFile.isPlaceholder(ProjectFolderKind.production.recordURL(in: url)):
                    try await rows.append(film(at: url, entry: entry, session: session, large: isFirst))
                case .production: rows.append(unreadable(entry, "Still in iCloud. Open it to download."))
                case nil: rows.append(unreadable(entry, "No project file in this folder."))
                }
            } catch { rows.append(unreadable(entry, "Can’t be read now. Open it to see why.")) }
            if rows.count == 1, !Task.isCancelled { show(rows) }
        }
        if !Task.isCancelled { show(rows) }
    }

    private static func unreadable(_ entry: RecentProjects.Entry, _ detail: String) -> Self {
        Self(
            path: entry.path, kind: .unreadable, name: URL(fileURLWithPath: entry.path).lastPathComponent,
            detail: detail, opened: entry.lastOpened
        )
    }

    @MainActor private static func adapter(
        at url: URL, entry: RecentProjects.Entry, session: StudioSession, large: Bool
    ) async throws -> Self {
        let summary = try await AdapterDisplaySummary(directory: url)
        let item = session.adapterLibrary.entry(for: url)
        let step = item?.lastStep
        let amount = step == .review ? "\(summary.finalCount) of \(summary.count)"
            : "\(summary.count) \(summary.hasClips ? "samples" : summary.count == 1 ? "photo" : "photos")"
        return await Self(
            path: entry.path, kind: .adapter, name: summary.trigger ?? url.lastPathComponent,
            detail: "\(step?.title ?? "Images") · \(amount)", picture: picture(summary.thumbnail, large: large),
            opened: entry.lastOpened, adapter: item?.id
        )
    }

    @MainActor private static func film(
        at url: URL, entry: RecentProjects.Entry, session: StudioSession, large: Bool
    ) async throws -> Self {
        let project = try ProductionProject.open(at: url)
        let last = entry.sceneVisits?.max { $0.value < $1.value }?.key
        let scene = project.scenes.first { $0.id == last } ?? project.scenes.first
        let count = project.scenes.count
        var row = Self(
            path: entry.path, kind: .film, name: project.name,
            detail: count == 0 ? "No scenes yet" : "\(count) \(count == 1 ? "scene" : "scenes")",
            opened: entry.lastOpened, scene: scene.map { ($0.id, $0.name) }
        )
        let source = scene.flatMap { project.representativePicture(for: $0) } ?? project.representativePicture()
        row.picture = await picture(source, large: large)
        if large, let summary = try? await ProductionHomeSummary.load(project, defaults: session.preferences) {
            row.waiting = summary.waiting.map { item in
                switch item.action {
                case let .failure(scene, _): .init(id: item.key, title: item.title, scene: scene)
                case let .review(scene, _, _, _): .init(id: item.key, title: item.title, scene: scene.id)
                }
            }
        }
        return row
    }

    @MainActor private static func picture(_ url: URL?, large: Bool) async -> NSImage? {
        guard let url, !LocalFile.isPlaceholder(url) else { return nil }
        return await PhotoThumbnails.load(.init(url: url, pixels: large ? 2048 : 512))
    }
}
