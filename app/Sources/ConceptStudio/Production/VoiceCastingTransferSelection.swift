import ConceptCore
import Foundation

extension VoiceCastingTransfer {
    /// Returns containing folders that require a user-approved sandbox grant before reading audio files
    /// referenced by any selected standalone JSON sidecar or role bundle.
    static func requiredFolderGrants(for urls: [URL]) throws -> [URL] {
        var grantedDirs: [URL] = []
        var selectedFiles: Set<String> = []
        var jsonFiles: [URL] = []

        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let standardized = url.resolvingSymlinksInPath().standardizedFileURL
            if isDirectory {
                grantedDirs.append(standardized)
            } else {
                selectedFiles.insert(standardized.path)
                if standardized.pathExtension.lowercased() == "json" {
                    jsonFiles.append(url)
                }
            }
        }

        var required: [URL] = []
        for jsonURL in jsonFiles {
            let folder = jsonURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            if grantedDirs.contains(where: { folderGrant($0, covers: folder) }) { continue }
            if try jsonNeedsFolderGrant(jsonURL, folder: folder, selectedFiles: selectedFiles),
               !required.contains(folder) {
                required.append(folder)
            }
        }
        return required
    }

    @MainActor
    static func requestFolderGrantsIfNeeded(
        for urls: [URL],
        chooseFolder: @MainActor (URL, String) -> URL? = ProjectAccess.chooseVoiceImportFolder(at:message:)
    ) throws -> [URL] {
        let needed = try requiredFolderGrants(for: urls)
        var granted: [URL] = []
        for folder in needed {
            let message = "Select “\(folder.lastPathComponent)” to grant ConceptStudio access to the audio "
                + "recordings referenced by the selected voice casting JSON."
            guard let chosen = chooseFolder(folder, message) else {
                throw CancellationError()
            }
            guard folderGrant(chosen, covers: folder) else {
                throw StudioError.message(
                    "Choose “\(folder.lastPathComponent)” (or a folder containing it) so ConceptStudio can read "
                        + "the referenced audio recordings."
                )
            }
            granted.append(chosen)
        }
        return granted
    }

    static func importStatusMessage(recordingCount: Int, restoredChoice: VoiceChoice?, roleName: String) -> String {
        if recordingCount == 1 { return "Imported 1 voice recording for \(roleName)." }
        if recordingCount > 1 { return "Imported \(recordingCount) voice recordings for \(roleName)." }
        if let choice = restoredChoice { return "Imported chosen voice \(choice.label) for \(roleName)." }
        return "Imported casting settings for \(roleName)."
    }

    static func folderGrant(_ granted: URL, covers targetFolder: URL) -> Bool {
        let base = granted.resolvingSymlinksInPath().standardizedFileURL.path
        let target = targetFolder.resolvingSymlinksInPath().standardizedFileURL.path
        if base == target { return true }
        let prefix = base.hasSuffix("/") ? base : base + "/"
        return target.hasPrefix(prefix)
    }

    static func prepareFiles(
        _ urls: [URL],
        roleName: String,
        defaults: ImportDefaults = ImportDefaults(),
        grantedFolders: [URL] = []
    ) async throws -> [PreparedVoiceImport] {
        let scoped = (grantedFolders + urls).filter { $0.startAccessingSecurityScopedResource() }
        defer { for url in scoped {
            url.stopAccessingSecurityScopedResource()
        } }

        let expanded = try expandSelection(urls)
        let jsonURLs = expanded.filter { $0.pathExtension.lowercased() == "json" }
        let audioURLs = expanded.filter { $0.pathExtension.lowercased() != "json" }
        let grantedAudioByPath = Dictionary(
            uniqueKeysWithValues: audioURLs.map { ($0.resolvingSymlinksInPath().standardizedFileURL.path, $0) }
        )

        var batches: [PreparedVoiceImport] = []
        var consumedAudioPaths: Set<String> = []
        for json in jsonURLs where isBundleJSON(json) {
            try Task.checkCancellation()
            let prepared = try await prepareJSON(
                jsonURL: json,
                roleName: roleName,
                defaults: defaults,
                grantedAudioByPath: grantedAudioByPath
            )
            batches.append(prepared)
            let folder = json.deletingLastPathComponent()
            for rec in prepared.recordings {
                let candidate = folder.appendingPathComponent(rec.originalFilename)
                    .resolvingSymlinksInPath().standardizedFileURL.path
                consumedAudioPaths.insert(candidate)
            }
        }
        for audio in audioURLs {
            try Task.checkCancellation()
            let path = audio.resolvingSymlinksInPath().standardizedFileURL.path
            if consumedAudioPaths.contains(path) { continue }
            let matchingJSON = jsonURLs.first {
                !isBundleJSON($0)
                    && $0.deletingLastPathComponent().standardizedFileURL
                    == audio.deletingLastPathComponent().standardizedFileURL
                    && $0.deletingPathExtension().lastPathComponent == audio.deletingPathExtension().lastPathComponent
            }
            try await batches.append(prepareLocalAudio(
                audioURL: audio,
                metadataURL: matchingJSON,
                defaults: defaults
            ))
        }
        for json in jsonURLs where !isBundleJSON(json) {
            try Task.checkCancellation()
            let alreadyPaired = audioURLs.contains {
                $0.deletingLastPathComponent().standardizedFileURL
                    == json.deletingLastPathComponent().standardizedFileURL
                    && $0.deletingPathExtension().lastPathComponent == json.deletingPathExtension().lastPathComponent
            }
            if alreadyPaired { continue }
            try await batches.append(prepareJSON(
                jsonURL: json,
                roleName: roleName,
                defaults: defaults,
                grantedAudioByPath: grantedAudioByPath
            ))
        }
        return batches
    }

    static func jsonNeedsFolderGrant(_ jsonURL: URL, folder: URL, selectedFiles: Set<String>) throws -> Bool {
        let accessed = jsonURL.startAccessingSecurityScopedResource()
        defer { if accessed { jsonURL.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: jsonURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if let castArray = root["cast"] as? [[String: Any]] {
            if castArray.isEmpty { return false }
            return castArray.contains { entry in
                let filename = (entry["master"] as? String) ?? (entry["audio_file"] as? String)
                guard let name = filename?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else { return true }
                let expected = folder.appendingPathComponent(name).resolvingSymlinksInPath().standardizedFileURL.path
                return !selectedFiles.contains(expected)
            }
        }
        if let filename = ((root["master"] as? String) ?? (root["audio_file"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !filename.isEmpty {
            let expected = folder.appendingPathComponent(filename).resolvingSymlinksInPath().standardizedFileURL.path
            return !selectedFiles.contains(expected)
        }
        let stem = jsonURL.deletingPathExtension().lastPathComponent
        let hasPairedAudio = selectedFiles.contains { path in
            let url = URL(fileURLWithPath: path)
            return url.deletingLastPathComponent().standardizedFileURL == folder
                && url.deletingPathExtension().lastPathComponent == stem
                && url.pathExtension.lowercased() != "json"
        }
        return !hasPairedAudio
    }

    static func expandSelection(_ urls: [URL]) throws -> [URL] {
        let supportedAudioExtensions: Set = ["wav", "m4a", "mp3", "aiff", "aif", "flac", "caf"]
        var result: [URL] = []
        var seen: Set<String> = []
        func appendUnique(_ url: URL) {
            let key = url.resolvingSymlinksInPath().standardizedFileURL.path
            if seen.insert(key).inserted { result.append(url) }
        }
        for url in urls {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDirectory {
                let children = try FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: .skipsHiddenFiles
                )
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    let vals = try? child.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard vals?.isRegularFile == true, vals?.isSymbolicLink != true else { continue }
                    let ext = child.pathExtension.lowercased()
                    if ext == "json" || supportedAudioExtensions.contains(ext) {
                        appendUnique(child)
                    }
                }
            } else {
                appendUnique(url)
            }
        }
        return result
    }

    static func isBundleJSON(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "json",
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return root["cast"] is [[String: Any]]
    }
}
