import ConceptCore
import Foundation

extension ServerlessMovie {
    struct CockpitDelivery {
        let report: String
        let partial: Bool
        let number: Int
        let extensions: [String]
    }

    private func cockpitIndex() throws -> FileIndex? {
        try indexedFiles { path in
            path == "state.h3run" || path.wholeMatch(of: /result-[0-9]+\.(mp4|mov)/) != nil
        }
    }

    /// The last page is durable before the last empty stream poll. A relaunch can finish from disk.
    func recoverCockpitManifest() async throws {
        guard !drained else { return }
        let found = await Task.detached(priority: .userInitiated) {
            (try? cockpitIndex()?.manifest["cockpit"]?.objectValue) != nil
        }.value
        if found { try finish() }
    }

    func saveCockpitFiles(
        in project: URL, id: UUID, key: String, number: Int, validating: Bool, assembles: Bool, prior: String?
    ) throws -> CockpitDelivery {
        guard let index = try cockpitIndex(), let info = index.manifest["cockpit"]?.objectValue,
              let report = info["report"]?.stringValue, let partial = info["partial"]?.boolValue,
              info["number"]?.intValue == number else {
            throw StudioError.message("The job is missing its Cockpit report or a file.")
        }
        let state = index.files.first { $0.path == "state.h3run" }
        let movies = index.files.filter { $0.path != state?.path }
        guard !index.files.isEmpty || (!report.isEmpty && !partial),
              validating ? state == nil : (partial || (assembles ? !movies.isEmpty : state != nil)) else {
            throw StudioError.message("The worker did not return the requested Cockpit result.")
        }
        let manager = FileManager.default
        let stage = folder.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: stage) }
        var moves: [(URL, URL)] = []
        var extensions: [String] = []
        for (offset, file) in movies.enumerated() {
            let ext = (file.path as NSString).pathExtension
            let name = H3CockpitRun.movieName(id: id, ext: ext, index: offset)
            guard file.path == "result-\(offset).\(ext)", let url = ReferenceAssetPaths.confinedURL(
                relativePath: "renders/cockpit/" + name, in: project, requireExisting: false
            ) else { throw StudioError.message("The Cockpit movie destination is invalid.") }
            let temp = stage.appendingPathComponent(file.path)
            try write(file, parts: index.parts, to: temp)
            if manager.fileExists(atPath: url.path) {
                guard try RunArtifacts.sha256(of: url) == file.sha256 else {
                    throw StudioError.message("A different Cockpit movie already exists at \(name).")
                }
            } else {
                moves.append((temp, url))
            }
            extensions.append(ext)
        }
        // Publish only after every digest matches. Retrying a partial save must not replace a newer run.
        if let state {
            let temp = stage.appendingPathComponent(state.path)
            try write(state, parts: index.parts, to: temp)
            let saved = try CockpitServerlessRequest.stateURL(in: project, key: key)
            let existing = manager.fileExists(atPath: saved.path) ? try RunArtifacts.sha256(of: saved) : nil
            guard existing == prior || existing == state.sha256 else {
                throw StudioError.message("The saved Cockpit run changed while this job was in progress.")
            }
            if existing != state.sha256 { moves.append((temp, saved)) }
        }
        for (temp, target) in moves {
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if temp.lastPathComponent == state?.path, manager.fileExists(atPath: target.path) {
                _ = try manager.replaceItemAt(target, withItemAt: temp)
            } else {
                try manager.moveItem(at: temp, to: target)
            }
        }
        return CockpitDelivery(report: report, partial: partial, number: number, extensions: extensions)
    }
}
