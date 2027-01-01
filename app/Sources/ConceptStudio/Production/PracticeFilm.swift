import Foundation

/// *City Lights* ships inside the app with the manual. The app itself must not change, so it opens a copy.
enum PracticeFilm {
    static let name = "City Lights"
    static let archive = Bundle.main.url(forResource: name, withExtension: "zip", subdirectory: "Manual")

    /// Fill `destination` with a fresh copy. A folder that already holds a film is left exactly as it is.
    static func copy(_ archive: URL, to destination: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
            let files = FileManager.default
            let exists = files.fileExists(atPath: destination.path)
            if exists {
                if try ProjectFolderKind.identify(at: destination) == .production { return }
                let names = try files.contentsOfDirectory(atPath: destination.path).filter { $0 != ".DS_Store" }
                guard names.isEmpty else {
                    throw StudioError.message(
                        "“\(destination.lastPathComponent)” already has other files in it. "
                            + "Choose a new name or an empty folder for the practice film."
                    )
                }
            }
            // The tool can write to Studio's own temporary folder but not to a folder picked in a panel.
            let work = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try files.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: work) }
            let unpack = Process()
            unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            unpack.arguments = ["-x", "-k", archive.path, work.path]
            try unpack.run()
            unpack.waitUntilExit()
            let film = work.appendingPathComponent(name, isDirectory: true)
            guard unpack.terminationStatus == 0, try ProjectFolderKind.identify(at: film) == .production else {
                throw StudioError.message("The practice film in this copy of ConceptStudio is damaged. Reinstall it.")
            }
            if exists {
                for item in try files.contentsOfDirectory(at: film, includingPropertiesForKeys: nil) {
                    try files.copyItem(at: item, to: destination.appendingPathComponent(item.lastPathComponent))
                }
            } else {
                try files.copyItem(at: film, to: destination)
            }
        }.value
    }
}

extension StudioSession {
    func openPracticeFilm(from archive: URL, at destination: URL) {
        guard !refuseWhileComputerBusy(
            "Finish the current cloud GPU action or Stop everything before changing projects.", opensProject: true
        ) else { return }
        whenConfirmed(discardDraftsConfirmation) {
            self.perform("Copying City Lights…", reporting: .project) {
                let scoped = destination.startAccessingSecurityScopedResource()
                defer { if scoped { destination.stopAccessingSecurityScopedResource() } }
                try await PracticeFilm.copy(archive, to: destination)
                guard self.flushShots() else { return }
                let film = try ProductionProject.open(at: destination)
                guard await self.releaseProject() else { return }
                self.enterProduction(film)
            }
        }
    }
}
