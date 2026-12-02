import ConceptCore
import Foundation
import ShotsMedia

enum ProjectReferenceLibrary {
    static func records(in project: URL) -> [ReferenceAssetRecord] {
        ReferenceAssetCatalog.scan(in: ReferenceAssetPaths.rootFolder(in: project))
    }

    static func writableRoot(in project: URL) throws -> URL {
        guard let folder = ReferenceAssetCatalog.safeRelativeURL(
            "\(ProjectAppState.folderName)/\(ReferenceAssetPaths.rootFolderName)", base: project
        ) else { throw StudioError.message("The reference files must be inside this project.") }
        return folder
    }

    static func uniqueSlug(for name: String, in project: URL) -> String {
        let base = ReferenceAssetSlug.sanitize(name)
        let root = ReferenceAssetPaths.rootFolder(in: project)
        let occupied = Set(records(in: project).map { $0.slug.lowercased() })
            .union(ReferenceAssetSlug.reservedFolderNames)
        var index = 1
        while true {
            let suffix = index == 1 ? "" : "-\(index)"
            let slug = String(base.prefix(ReferenceAssetSlug.maxLength - suffix.count)) + suffix
            if !occupied.contains(slug),
               !FileManager.default.fileExists(atPath: root.appendingPathComponent(slug).path) {
                return slug
            }
            index += 1
        }
    }

    static func importBuild(
        _ source: ReferenceAssetRecord, from sourceProject: URL, as slug: String, into project: URL
    ) throws {
        guard ReferenceAssetSlug.isValid(slug), !ReferenceAssetSlug.reservedFolderNames.contains(slug.lowercased())
        else { throw StudioError.message("Choose a different reference name.") }
        let root = try writableRoot(in: project)
        let current = records(in: project).first { $0.slug.caseInsensitiveCompare(slug) == .orderedSame }
        let buildID = source.buildDirectory.lastPathComponent
        let sources = ProjectReferenceSources.load(for: source, in: sourceProject).map {
            ReferenceAssetBuildRequest(
                slug: slug, name: $0.name, trigger: nil, config: $0.config,
                visualInputs: $0.visualInputs, audioInput: $0.audioInput
            )
        }
        if let current {
            if let sources, sameBuild(current, as: source),
               ProjectReferenceSources.load(for: current, in: project) == nil {
                try ProjectReferenceSources.save(sources, buildID: buildID, replacing: true, in: project)
                return
            }
            guard current.slug == slug, canUpdate(current, from: source) else {
                throw StudioError.message("This project already contains this build or a newer one.")
            }
        }
        // A build's name participates in the catalog's ordering for builds made in the same second.
        guard let target = ReferenceAssetCatalog.safeRelativeURL("\(slug)/\(buildID)", base: root)
        else { throw StudioError.message("The reference has an invalid build folder.") }

        let manager = FileManager.default
        let parent = target.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        for artifact in source.receipt.artifacts {
            try copyArtifact(artifact, from: source.buildDirectory, into: staging)
        }
        if let preview = source.previewURL {
            let relative = source.receipt.previewPath ?? "preview.png"
            try copyFile(preview, as: relative, into: staging)
        }
        guard let receiptURL = ReferenceAssetCatalog.safeRelativeURL("receipt.json", base: source.buildDirectory),
              (try? receiptURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw StudioError.message("The source build is missing its receipt.") }
        let receiptBytes = try Data(contentsOf: receiptURL)
        let receipt = try JSONDecoder().decode(ShotsMedia.ReferenceAssetReceipt.self, from: receiptBytes)
        guard receipt == source.receipt, !receipt.artifacts.isEmpty else {
            throw StudioError.message("The source receipt changed. Choose the reference again.")
        }
        let destinationReceipt = staging.appendingPathComponent("receipt.json")
        if receipt.slug == slug {
            try AtomicFile.write(receiptBytes, to: destinationReceipt)
        } else {
            // Keep every pod receipt field, including those the shared catalog does not project.
            guard var fields = try JSONSerialization.jsonObject(with: receiptBytes) as? [String: Any] else {
                throw StudioError.message("The source receipt is invalid.")
            }
            fields["slug"] = slug
            let bytes = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            try AtomicFile.write(bytes, to: destinationReceipt)
        }
        var copiedSources: URL?
        do {
            if let sources {
                copiedSources = try ProjectReferenceSources.save(sources, buildID: buildID, in: project)
            }
            try manager.moveItem(at: staging, to: target)
        } catch {
            if let copiedSources { try? manager.removeItem(at: copiedSources) }
            throw error
        }
    }

    static func sameBuild(_ current: ReferenceAssetRecord, as source: ReferenceAssetRecord) -> Bool {
        current.receipt == source.receipt
            && current.buildDirectory.lastPathComponent == source.buildDirectory.lastPathComponent
    }

    static func canUpdate(_ current: ReferenceAssetRecord, from source: ReferenceAssetRecord) -> Bool {
        (source.receipt.createdAt ?? "", source.buildDirectory.lastPathComponent)
            > (current.receipt.createdAt ?? "", current.buildDirectory.lastPathComponent)
    }

    static func remove(_ slug: String, in project: URL) throws {
        let root = try writableRoot(in: project)
        let manager = FileManager.default
        let builds = ReferenceAssetCatalog.builds(in: root).filter { $0.slug == slug }
        for build in builds {
            let directory = build.buildDirectory
            if directory.deletingLastPathComponent().path == root.resolvingSymlinksInPath().standardizedFileURL.path {
                // A legacy flat receipt can share its directory with later builds.
                let artifacts = build.receipt.artifacts.compactMap { build.artifactURL(for: $0.kind) }
                let files = Set(artifacts + [build.previewURL].compactMap(\.self))
                for file in files {
                    try manager.trashItem(at: file, resultingItemURL: nil)
                }
                try manager.trashItem(at: directory.appendingPathComponent("receipt.json"), resultingItemURL: nil)
            } else {
                try manager.trashItem(at: directory, resultingItemURL: nil)
            }
        }
        if let folder = ReferenceAssetCatalog.safeRelativeURL(
               "\(ReferenceAssetPaths.sourcesFolderName)/\(slug)",
               base: root
           ),
           manager.fileExists(atPath: folder.path) {
            try manager.trashItem(at: folder, resultingItemURL: nil)
        }
    }

    private static func copyArtifact(
        _ artifact: ShotsMedia.ReferenceAssetArtifact, from source: URL, into staging: URL
    ) throws {
        guard let url = ReferenceAssetCatalog.safeRelativeURL(artifact.path, base: source),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw StudioError.message("The source build is missing \(artifact.path).")
        }
        let copied = try copyFile(url, as: artifact.path, into: staging)
        let size = try copied.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let hash = artifact.sha256
        let matchesHash = hash.isEmpty ? true : try RunArtifacts.sha256(of: copied) == hash.lowercased()
        guard artifact.sizeBytes == 0 || artifact.sizeBytes == size, matchesHash
        else { throw StudioError.message("\(artifact.path) differs from the reference build receipt.") }
    }

    @discardableResult
    private static func copyFile(_ file: URL, as relative: String, into directory: URL) throws -> URL {
        guard let target = ReferenceAssetCatalog.safeRelativeURL(relative, base: directory) else {
            throw StudioError.message("The reference contains an invalid artifact path.")
        }
        let manager = FileManager.default
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: file, to: target)
        return target
    }
}

struct ProjectReferenceSources: Codable, Sendable {
    struct Source: Codable, Sendable {
        var name: String
        var kind: RefPackMediaKind
        var file: String
        var original: String?
        var mask: String?
    }

    var name: String
    var trigger: String?
    var config: ConceptReferenceConfig
    var media: [Source]

    static func folder(for slug: String, buildID: String, in project: URL) throws -> URL {
        let root = try ProjectReferenceLibrary.writableRoot(in: project)
        guard let folder = ReferenceAssetCatalog.safeRelativeURL(
            "\(ReferenceAssetPaths.sourcesFolderName)/\(slug)/\(buildID)", base: root
        ) else { throw StudioError.message("The reference source folder is invalid.") }
        return folder
    }

    static func load(for asset: ReferenceAssetRecord, in project: URL) -> ReferenceAssetBuildRequest? {
        guard let folder = try? folder(for: asset.slug, buildID: asset.buildDirectory.lastPathComponent, in: project),
              let bytes = try? Data(contentsOf: folder.appendingPathComponent("sources.json")),
              let sources = try? JSONDecoder().decode(Self.self, from: bytes)
        else { return nil }
        return try? sources.request(slug: asset.slug, from: folder)
    }

    @discardableResult
    static func save(
        _ request: ReferenceAssetBuildRequest, buildID: String, approvedCuts: ApprovedCharacterCuts? = nil,
        replacing: Bool = false, in project: URL
    ) throws -> URL {
        let target = try folder(for: request.slug, buildID: buildID, in: project)
        let staging = target.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: staging) }
        _ = try store(request, approvedCuts: approvedCuts, in: staging)
        if replacing, manager.fileExists(atPath: target.path) {
            _ = try manager.replaceItemAt(target, withItemAt: staging)
        } else {
            try manager.moveItem(at: staging, to: target)
        }
        return target
    }

    static func store(
        _ request: ReferenceAssetBuildRequest, approvedCuts: ApprovedCharacterCuts?, in folder: URL
    ) throws -> ReferenceAssetBuildRequest {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var media: [Source] = []
        let inputs = request.visualInputs + [request.audioInput].compactMap(\.self)
        for (index, input) in inputs.enumerated() {
            try Task.checkCancellation()
            let cut = approvedCuts?.files[input.fileURL]
            let originalURL = cut == nil ? input.originalURL : input.fileURL
            let mediaURL = cut ?? input.fileURL
            let file = "\(index + 1).\(mediaURL.pathExtension.lowercased())"
            try copySource(mediaURL, to: folder.appendingPathComponent(file))
            var original: String?
            var mask: String?
            if let originalURL {
                let filename = "\(index + 1)-original.\(originalURL.pathExtension.lowercased())"
                try copySource(originalURL, to: folder.appendingPathComponent(filename))
                original = filename
            } else if request.config.useMasksForRefMod, let maskURL = input.maskURL {
                let filename = "\(index + 1)-mask.png"
                try copySource(maskURL, to: folder.appendingPathComponent(filename))
                mask = filename
            }
            media.append(Source(name: input.sampleID, kind: input.kind, file: file, original: original, mask: mask))
        }
        let sources = Self(name: request.name, trigger: request.trigger, config: request.config, media: media)
        try AtomicFile.write(JSONEncoder().encode(sources), to: folder.appendingPathComponent("sources.json"))
        return try sources.request(slug: request.slug, from: folder)
    }

    private func request(slug: String, from folder: URL) throws -> ReferenceAssetBuildRequest {
        let inputs = try media.map { source in
            let url = try Self.sourceURL(source.file, in: folder)
            let mask = try source.mask.map { try Self.sourceURL($0, in: folder) }
            let original = try source.original.map { try Self.sourceURL($0, in: folder) }
            return ReferenceAssetBuildInput(
                sampleID: source.name, fileURL: url, kind: source.kind, maskURL: mask, originalURL: original
            )
        }
        let request = ReferenceAssetBuildRequest(
            slug: slug, name: name, trigger: trigger, config: config,
            visualInputs: inputs.filter { $0.kind != .audio }, audioInput: inputs.first { $0.kind == .audio }
        )
        try GPUWorkspace.validateReferenceAssetRequest(request)
        return request
    }

    private static func sourceURL(_ relative: String, in folder: URL) throws -> URL {
        guard let url = ReferenceAssetCatalog.safeRelativeURL(relative, base: folder),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw StudioError.message("A saved reference source is missing. Add it again to rebuild.") }
        return url
    }

    private static func copySource(_ source: URL, to target: URL) throws {
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false else {
            throw StudioError.message("Choose a regular media file for ‘\(source.lastPathComponent)’.")
        }
        try FileManager.default.copyItem(at: source, to: target)
    }
}
