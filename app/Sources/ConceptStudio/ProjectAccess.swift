import AppKit
import ConceptCore
import Foundation
import UniformTypeIdentifiers

enum ProjectFolderKind: String {
    case adapter = "job.yaml"
    case production = "production.json"

    func recordURL(in folder: URL) -> URL {
        folder.appendingPathComponent(rawValue)
    }

    /// Read the directory so a denied grant cannot masquerade as a folder with no project files.
    static func identify(at folder: URL) throws -> Self? {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        switch (names.contains(adapter.rawValue), names.contains(production.rawValue)) {
        case (true, true):
            throw StudioError.message(
                "“\(folder.lastPathComponent)” contains both job.yaml and production.json. "
                    + "Keep the adapter and production in separate folders before opening either."
            )
        case (true, false): return .adapter
        case (false, true): return .production
        case (false, false): return nil
        }
    }
}

/// Both Open Recent and the adapter library use the folder grant issued by the native panel.
enum ProjectBookmark {
    static func create(_ url: URL) throws -> Data {
        try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func resolve(_ data: Data) throws -> (url: URL, stale: Bool) {
        var stale = false
        let url = try URL(
            resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI], relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        return (url, stale)
    }
}

/// Open panels for the view layer. Session methods never present UI: a view runs the panel and
/// hands the chosen URL to the session (`createProject(at:)`, `openProject(url:)`, ...).
@MainActor
enum ProjectAccess {
    static func chooseNewProject(name: String = "Untitled Project", kind: ProjectFolderKind = .adapter) -> URL? {
        let panel = NSSavePanel()
        // AppKit remembers this panel's directory, including the sandbox-aware navigation state.
        panel.identifier = NSUserInterfaceItemIdentifier("ConceptStudio.newProject")
        let delegate = NewProjectPanelDelegate()
        panel.delegate = delegate
        panel.title = "New project"
        panel.prompt = "Create project"
        panel.nameFieldLabel = "Project name:"
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        panel.isExtensionHidden = true
        let response = panel.runModal()
        if let existing = delegate.existingURL {
            // A cancelled Save panel grants no access. A directory selection grants access to
            // the existing project's contents without presenting an overwrite question.
            let open = NSOpenPanel()
            if kind == .production {
                open.title = "Select an empty production folder"
                open.message = "This name is already in use. Select an empty folder to create your production in it."
                open.prompt = "Use folder"
            } else {
                open.title = "Open existing adapter"
                open.message = "This folder already exists. Open it to continue its training journey."
                open.prompt = "Open adapter"
            }
            open.canChooseDirectories = true
            open.canChooseFiles = false
            open.directoryURL = existing
            return open.runModal() == .OK ? open.url : nil
        }
        return response == .OK ? panel.url : nil
    }

    /// New project may open a saved project, but must never adopt an unrelated existing folder.
    static func existingProject(at url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard try ProjectFolderKind.identify(at: url) == .adapter else {
            throw StudioError.message(
                "A folder named “\(url.lastPathComponent)” already exists and has no adapter job.yaml. "
                    + "Choose another project name or location."
            )
        }
        return true
    }

    static func chooseFolder(prompt: String) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    static func chooseImages(multiple: Bool = true) -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = multiple
        return panel.runModal() == .OK ? panel.urls : []
    }

    static func chooseMedia() -> [URL] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .movie]
        panel.allowsMultipleSelection = true
        return panel.runModal() == .OK ? panel.urls : []
    }
}

/// Intercept a named existing folder before NSSavePanel offers to overwrite it. The session
/// decides whether to open its project or explain the name collision, without replacing anything.
@MainActor
final class NewProjectPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    private(set) var existingURL: URL?

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed: Bool) -> String? {
        guard confirmed, let panel = sender as? NSSavePanel,
              let parent = panel.directoryURL else { return filename }
        let path = (filename as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: path, relativeTo: parent).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return filename }
        existingURL = url
        // This delegate callback precedes the system's replacement question. Returning nil cancels
        // filename processing; cancel ends runModal so the caller can open or refuse this URL.
        panel.cancel(nil)
        return nil
    }
}

/// Recently opened projects: most recent first, at most `limit`, each with the security-scoped
/// bookmark that reopens it under the sandbox. Stored in the session's injected preferences.
struct RecentProjects {
    static let key = "recentProjects"
    static let limit = 10
    /// Before recency was tracked: an unordered `[path: bookmark]` dictionary.
    static let legacyKey = "projectBookmarks"
    /// Before custom skills were copied into projects: `[path: bookmark]` for skill folders.
    static let legacySkillKey = "skillBookmarks"

    struct Entry: Codable, Equatable {
        var path: String
        var bookmark: Data
        var lastOpened: Date?
        var sceneVisits: [String: Date]?
    }

    let preferences: UserDefaults

    static func parentLabel(_ path: String) -> String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        return (parent as NSString).abbreviatingWithTildeInPath
    }

    static func menuLabel(_ path: String, among paths: [String]) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard paths.filter({ URL(fileURLWithPath: $0).lastPathComponent == name }).count > 1 else { return name }
        return "\(name) — \(parentLabel(path))"
    }

    var entries: [Entry] {
        if let data = preferences.data(forKey: Self.key),
           let entries = try? JSONDecoder().decode([Entry].self, from: data) {
            return entries
        }
        let legacy = preferences.dictionary(forKey: Self.legacyKey) as? [String: Data] ?? [:]
        return legacy.keys.sorted().prefix(Self.limit).compactMap { path in
            legacy[path].map { Entry(path: path, bookmark: $0) }
        }
    }

    var paths: [String] {
        entries.map(\.path)
    }

    /// Put `url` first, dropping its older entry and anything past the limit.
    func remember(_ url: URL) throws {
        let bookmark = try ProjectBookmark.create(url)
        let current = entries
        let previous = current.first { $0.path == url.path }
        let entry = Entry(path: url.path, bookmark: bookmark, lastOpened: .now, sceneVisits: previous?.sceneVisits)
        write([entry] + current.filter { $0.path != url.path })
    }

    func rememberScene(_ sceneID: String, in folder: URL, at date: Date = .now) {
        let current = entries
        guard var entry = current.first(where: { $0.path == folder.path }) else { return }
        var visits = entry.sceneVisits ?? [:]
        visits[sceneID] = date
        entry.sceneVisits = Dictionary(
            uniqueKeysWithValues: visits.sorted { $0.value > $1.value }.prefix(Self.limit)
                .map { ($0.key, $0.value) }
        )
        entry.lastOpened = date
        write([entry] + current.filter { $0.path != folder.path })
    }

    func forgetScene(_ sceneID: String, in path: String) {
        var current = entries
        guard let index = current.firstIndex(where: { $0.path == path }) else { return }
        current[index].sceneVisits?.removeValue(forKey: sceneID)
        write(current)
    }

    func forget(_ path: String) {
        write(entries.filter { $0.path != path })
    }

    /// Resolve a recent project's bookmark. Only a confirmed missing folder is removed;
    /// access and bookmark failures keep the entry so the user can grant access again.
    func restore(_ path: String) throws -> URL {
        guard let entry = entries.first(where: { $0.path == path }) else {
            throw StudioError.message("Choose Open project and select this folder again.")
        }
        var target = URL(fileURLWithPath: path)
        do {
            let (url, stale) = try ProjectBookmark.resolve(entry.bookmark)
            target = url
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            guard try ProjectFolderKind.identify(at: url) != nil else {
                throw StudioError.message(
                    "\(target.lastPathComponent) has no job.yaml project file or production.json. "
                        + "Restore the file from your backup, open a different project, "
                        + "or remove this entry from Recent projects."
                )
            }
            if stale || url.path != path {
                // The folder moved or was renamed: keep its place in the list under the new path.
                var updated = entry
                updated.bookmark = try ProjectBookmark.create(url)
                updated.path = url.path
                write(entries.compactMap { item in
                    item.path == path ? updated : item.path == url.path ? nil : item
                })
            }
            return url
        } catch {
            var missing = false
            do {
                _ = try FileManager.default.attributesOfItem(atPath: target.path)
            } catch {
                let cause = error as? CocoaError
                missing = cause?.code == .fileNoSuchFile || cause?.code == .fileReadNoSuchFile
            }
            if missing {
                forget(path)
                throw StudioError.message(
                    "\(target.lastPathComponent) could not be found any more, so it was removed "
                        + "from recent projects. If you moved it, choose Open project and select its new location."
                )
            }
            if let cause = error as? StudioError { throw cause }
            throw StudioError.message(
                "Access to \(target.lastPathComponent) could not be restored. "
                    + "macOS may ask again after the app is rebuilt or signed differently. "
                    + "Choose Open project and select the folder again to grant access. "
                    + error.localizedDescription
            )
        }
    }

    /// A skill folder chosen before skills were copied into projects, if its bookmark still resolves.
    func legacySkill(_ path: String) -> URL? {
        guard let data = (preferences.dictionary(forKey: Self.legacySkillKey) as? [String: Data])?[path] else {
            return nil
        }
        var stale = false
        return try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale)
    }

    private func write(_ entries: [Entry]) {
        if let data = try? JSONEncoder().encode(Array(entries.prefix(Self.limit))) {
            preferences.set(data, forKey: Self.key)
            preferences.removeObject(forKey: Self.legacyKey)
        }
    }
}

/// Recent projects and the project's skill folder.
@MainActor
extension StudioSession {
    func forgetRecent(_ path: String) {
        recents.forget(path)
        recentPaths = recents.paths
    }

    func openRecent(_ path: String, sceneID: String? = nil) {
        do {
            try openProject(url: recents.restore(path), sceneID: sceneID)
        } catch {
            recentPaths = recents.paths
            errorMessage = Self.describe(error)
        }
    }

    func rememberRecent(_ url: URL) {
        do { try recents.remember(url) } catch {
            message = "Project opened, but it could not be added to recent projects."
        }
        recentPaths = recents.paths
    }

    /// Use a skill folder the user chose: it is copied into the project and job.yaml refers to the copy.
    func chooseSkill(_ url: URL) {
        guard var project else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let skill = try project.adoptSkill(from: url)
            self.project = project
            message = "Copied the “\(skill.name)” skill into this project. Edit it there; "
                + "the original folder is no longer used."
        } catch { errorMessage = Self.describe(error) }
    }

    /// Back to the bundled skill; job.yaml gets no `skill` key.
    func useBundledSkill() {
        do {
            try project?.useBundledSkill()
            message = "Using the bundled caption instructions."
        } catch { errorMessage = Self.describe(error) }
    }

    /// A project whose job.yaml points at a skill outside the project (an earlier app version, or a
    /// job written by hand) gets that skill copied in when it can still be read.
    func migrateOutsideSkill() {
        guard var project, project.skillIsOutsideProject, let path = project.job.skill,
              let url = recents.legacySkill(path) ?? project.skillURL else { return }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard (try? project.adoptSkill(from: url)) != nil else { return }
        self.project = project
        message += " Its skill folder was copied into the project."
    }

    func selectedSkill() throws -> Skill {
        guard let project, project.job.skill != nil else { return try Skills.load() }
        guard !project.skillIsOutsideProject, let url = project.skillURL else {
            throw StudioError.message(
                "This project's skill folder is outside the project. Choose the skill folder again on Captioning "
                    + "and it will be copied into the project."
            )
        }
        return try Skills.load(url)
    }
}
