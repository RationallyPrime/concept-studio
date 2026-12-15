@testable import ConceptStudio
import Foundation
import Testing

extension PreviewRenderTests {
    func captureProductionLauncher(
        project: ProductionProject, session: StudioSession, output: URL, filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        guard filter.isEmpty || filter.contains("production-launcher") else { return }
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let launcher = StudioSession(
            preferences: preferences,
            secrets: MemorySecretStore(),
            adapterLibrary: session.adapterLibrary,
            computeURL: temporaryTestDirectory().appendingPathComponent("compute.json")
        )
        var visits: [String: Date] = [:]
        for (index, name) in ["Rooftop scene", "Morning after"].enumerated() {
            if let scene = project.scenes.first(where: { $0.name == name }) {
                visits[scene.id] = Date().addingTimeInterval(Double(-index * 60))
            }
        }
        // The offscreen host has no code-signing identity for security-scoped bookmarks.
        var entries = [
            RecentProjects.Entry(
                path: project.directory.path,
                bookmark: Data(project.directory.path.utf8),
                lastOpened: .now,
                sceneVisits: visits
            ),
        ]
        for (index, entry) in launcher.adapterLibrary.entries.enumerated() {
            let url = try launcher.adapterLibrary.resolve(entry.id)
            entries.append(.init(
                path: url.path,
                bookmark: Data(url.path.utf8),
                lastOpened: Date().addingTimeInterval(Double(-3600 - index))
            ))
        }
        try preferences.set(JSONEncoder().encode(entries), forKey: RecentProjects.key)
        launcher.recentPaths = launcher.recents.paths
        try await capture(
            "production-launcher",
            view: WelcomeView(session: launcher, resolveRecent: {
                try URL(fileURLWithPath: #require(String(data: $0, encoding: .utf8)), isDirectory: true)
            }),
            output: output,
            filter: filter,
            captures: &captures,
            renderSizes: [("canvas", CGSize(width: 880, height: 560))],
            settleFor: .milliseconds(800)
        )
    }

    func captureProductionNewScene(
        project: ProductionProject,
        output: URL,
        filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        guard filter.isEmpty || filter.contains("production-new-scene") else { return }
        let (defaults, suite) = try temporaryPreferences()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sheet = makeTestSession(preferences: defaults)
        sheet.production = project
        let folder = temporaryTestDirectory("Harbour")
        defer { try? FileManager.default.removeItem(at: folder) }
        var harbour = try ProductionProject.create(at: folder, name: "Harbour lookbook")
        _ = try harbour.createScene(named: "Pier")
        for asset in project.assets.suffix(3) {
            _ = try harbour.copyAsset(asset, from: project.directory, build: nil)
        }
        let entry = RecentProjects.Entry(
            path: folder.path,
            bookmark: Data(folder.path.utf8),
            lastOpened: .now.addingTimeInterval(-5 * 86400)
        )
        try defaults.set(JSONEncoder().encode([entry]), forKey: RecentProjects.key)
        try await capture(
            "production-new-scene",
            view: NewSceneSheet(session: sheet, name: "Night market", resolveRecent: {
                try URL(fileURLWithPath: #require(String(data: $0, encoding: .utf8)), isDirectory: true)
            }),
            output: output,
            filter: filter,
            captures: &captures,
            renderSizes: [("sheet", CGSize(width: 720, height: 600))],
            settleFor: .milliseconds(400)
        )
    }
}
