import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

struct LegacyImportMap: Codable {
    let sourcePath: String
    let files: [String: String]
    var problems: [String]
    var assets: [ProductionAsset] = []
    var slugs: [String: String] = [:]
    var scenes: [String: String] = [:]
    var plates: [String: String] = [:]
    var audioFiles: [String: String] = [:]
    var resources: [String] = []
    var complete = false

    static func read(in folder: URL) throws -> Self {
        try JSONDecoder().decode(
            Self.self,
            from: Data(contentsOf: LegacyProductionImport.child("map.json", of: folder))
        )
    }

    func save(in folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(encoder.encode(self), to: LegacyProductionImport.child("map.json", of: folder))
    }

    mutating func prepare(
        original: URL,
        in prepared: URL,
        destination: ProductionProject,
        importPlanning: Bool,
        key: String
    ) throws {
        var staging = try ProductionProject.create(at: prepared)
        let imports = try LegacyProductionImport.child("imports", of: destination.directory)
        let history = try FileManager.default.contentsOfDirectory(
            at: imports, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        ).compactMap { try? Self.read(in: $0) }.filter { $0.complete && $0.sourcePath == sourcePath }
        try copyAuxiliary(from: original, into: prepared, destination: destination.directory, key: key)
        try copyReferences(from: original, into: &staging, destination: destination, history: history)
        if importPlanning, files[LegacyProductionImport.planningPath] != nil {
            let planningFiles = files.filter { $0.key == LegacyProductionImport.planningPath
                || $0.key.hasPrefix(LegacyProductionImport.platesPath + "/")
            }
            if let prior = history.first(where: { previous in
                !previous.scenes.isEmpty && previous.slugs == slugs
                    && planningFiles.allSatisfy { previous.files[$0.key] == $0.value }
                    && previous.scenes.values.allSatisfy { id in destination.scenes.contains { $0.id == id } }
            }) {
                scenes = prior.scenes
                plates = prior.plates
            } else {
                try preparePlanning(from: original, into: prepared, destination: destination, key: key)
            }
        }
        assets = staging.assets
        try FileManager.default.removeItem(at: ProjectFolderKind.production.recordURL(in: prepared))
    }

    private mutating func preparePlanning(
        from original: URL,
        into prepared: URL,
        destination: ProductionProject,
        key: String
    ) throws {
        let data = try Data(contentsOf: original.appendingPathComponent(LegacyProductionImport.planningPath))
        if let document = try? JSONDecoder().decode(ShotsDocument.self, from: data),
           document.version <= ShotsDocument.currentVersion,
           Set(document.scenes.map(\.id)).count == document.scenes.count {
            for scene in document.scenes {
                try stageScene(scene, from: original, into: prepared, destination: destination, key: key)
            }
        }
    }

    private mutating func copyReferences(
        from original: URL,
        into staging: inout ProductionProject,
        destination: ProductionProject,
        history: [Self]
    ) throws {
        let root = ReferenceAssetPaths.rootFolder(in: original)
        let grouped = Dictionary(grouping: ReferenceAssetCatalog.builds(in: root), by: \.slug)
        let referencePath = LegacyProductionImport.referencePath
        for sourceSlug in grouped.keys.sorted() {
            guard let builds = grouped[sourceSlug], let newest = builds.first else { continue }
            let paths = files.filter {
                $0.key.hasPrefix("\(referencePath)/\(sourceSlug)/")
                    || $0.key.hasPrefix("\(referencePath)/\(ReferenceAssetPaths.sourcesFolderName)/\(sourceSlug)/")
            }
            let reuse = history.first { prior in
                guard let slug = prior.slugs[sourceSlug], destination.assets.contains(where: { $0.slug == slug }),
                      paths.allSatisfy({ prior.files[$0.key] == $0.value }) else { return false }
                return !paths.isEmpty
            }
            if let prior = reuse, let slug = prior.slugs[sourceSlug] {
                slugs[sourceSlug] = slug
                continue
            }
            let slug = ProjectReferenceLibrary.uniqueSlug(
                for: sourceSlug,
                in: destination.directory,
                occupiedSlugs: destination.assets
                    .map(\.slug) + Array(slugs.values)
            )
            slugs[sourceSlug] = slug
            let asset = ProductionAsset(
                assetID: UUID(),
                slug: slug,
                name: newest.name,
                role: newest.role,
                description: newest.description
            )
            try staging.storeAsset(asset)
            for build in builds.reversed() {
                try Task.checkCancellation()
                try ProjectReferenceLibrary.importBuild(build, from: original, as: slug, into: staging.directory)
                try relinkVoiceClip(build: build, slug: slug, in: staging.directory)
            }
            resources.append("\(referencePath)/\(slug)")
            let sources = "\(referencePath)/\(ReferenceAssetPaths.sourcesFolderName)/\(slug)"
            if FileManager.default.fileExists(atPath: staging.directory.appendingPathComponent(sources).path) {
                resources.append(sources)
            }
            if let request = ProjectReferenceSources.load(for: newest, in: original) {
                let pictures = request.visualInputs.filter { $0.kind == .image }
                var seen: Set<URL> = []
                for picture in pictures {
                    let file = picture.originalURL ?? picture.fileURL
                    guard seen.insert(file).inserted else { continue }
                    let cuts = picture.originalURL == nil ? [:] : [file: picture.fileURL]
                    try staging.addPictures([file], cuts: cuts, to: asset.id)
                }
                if !seen.isEmpty { resources.append("Cast & World/\(asset.id.uuidString)") }
            }
        }
        let receipts = files.keys.filter { $0.hasPrefix(referencePath + "/") && $0.hasSuffix("/receipt.json") }
        let known = Set(grouped.values.flatMap(\.self).map {
            $0.buildDirectory.appendingPathComponent("receipt.json").path
        })
        for path in receipts
            where !known.contains(original.resolvingSymlinksInPath().appendingPathComponent(path).path) {
            problems.append("Unrecognized reference receipt preserved in original/\(path).")
        }
    }

    private mutating func relinkVoiceClip(build: ReferenceAssetRecord, slug: String, in directory: URL) throws {
        let buildID = build.buildDirectory.lastPathComponent
        guard let (savedSources, folder) = ProjectReferenceSources.stored(slug: slug, buildID: buildID, in: directory),
              let old = savedSources.config.voiceClipRelativePath else { return }
        var sources = savedSources
        let linked = audioFiles[old]
        guard linked != old else { return }
        if linked == nil { problems.append("Missing voice clip for \(slug): \(old). Choose its original again.") }
        sources.config.voiceClipRelativePath = linked
        try AtomicFile.write(JSONEncoder().encode(sources), to: folder.appendingPathComponent("sources.json"))
    }

    private mutating func copyAuxiliary(from original: URL, into prepared: URL, destination: URL, key: String) throws {
        let prefix = LegacyProductionImport.referencePath + "/"
        let audio = prefix + ReferenceAssetPaths.audioFolderName + "/"
        let bundles = prefix + ReferenceAssetPaths.bundlesFolderName + "/"
        let sourceBundles = ReferenceAssetCatalog.scanBundles(in: ReferenceAssetPaths.rootFolder(in: original))
        let existingBundles = ReferenceAssetCatalog.scanBundles(in: ReferenceAssetPaths.rootFolder(in: destination))
        for path in files.keys.sorted() where path.hasPrefix(audio) || path.hasPrefix(bundles)
            || (path.hasPrefix(prefix) && path.hasSuffix(ReferenceAssetPaths.referencesSuffix)) {
            let source = try LegacyProductionImport.child(path, of: original)
            if let bundle = sourceBundles.first(where: { $0.url.path == source.path }),
               let existing = existingBundles.first(where: { $0.slug == bundle.slug }) {
                if try RunArtifacts.sha256(of: existing.url) != files[path] {
                    problems
                        .append("Existing bundle “\(bundle.slug)” kept. The incoming bundle is in original/\(path).")
                }
                continue
            }
            let target = try LegacyProductionImport.child(path, of: destination)
            let isAudio = path.hasPrefix(audio)
            if FileManager.default.fileExists(atPath: target.path) {
                if try RunArtifacts.sha256(of: target) == files[path] {
                    if isAudio { audioFiles[path] = path }
                    continue
                }
                if isAudio {
                    let copy = audio + key + "/" + String(path.dropFirst(audio.count))
                    try stageFile(source, as: copy, in: prepared)
                    audioFiles[path] = copy
                } else {
                    problems.append("Existing file kept; imported bytes are available in original/\(path).")
                }
                continue
            }
            try stageFile(source, as: path, in: prepared)
            if isAudio { audioFiles[path] = path }
        }
    }

    private mutating func stageScene(
        _ source: PrevisScene,
        from original: URL,
        into prepared: URL,
        destination: ProductionProject,
        key: String
    ) throws {
        var scene = source
        let existing = destination.scenes.map(\.id) + Array(scenes.values)
        if existing.contains(where: { $0.caseInsensitiveCompare(scene.id) == .orderedSame }) || scene.id
            .hasPrefix(".") || scene.id.contains("/")
            || scene.id.contains("\\") || scene.id.isEmpty {
            scene.id = UUID().uuidString
        }
        for index in scene.plates.indices {
            let plate = scene.plates[index]
            if let name = plates[plate.file] {
                scene.plates[index].file = name
                continue
            }
            let base = LegacyProductionImport.platesPath
            let available = plate.hasPlainFileName && files["\(base)/\(plate.file)"] != nil
            let originalName = plate.hasPlainFileName ? plate.file : "missing-plate"
            let url = URL(fileURLWithPath: originalName)
            var name = originalName
            var suffix = 0
            while FileManager.default
                .fileExists(atPath: destination.directory.appendingPathComponent("\(base)/\(name)").path)
                || plates.values.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                suffix += 1
                name = "\(url.deletingPathExtension().lastPathComponent)-\(key)-\(suffix)"
                if !url.pathExtension.isEmpty { name += "." + url.pathExtension }
            }
            scene.plates[index].file = name
            plates[plate.file] = name
            if available {
                try stageFile(
                    LegacyProductionImport.child("\(base)/\(plate.file)", of: original),
                    as: "\(base)/\(name)",
                    in: prepared
                )
            }
        }
        func binding(_ slug: String) -> String {
            if let copy = slugs[slug] { return copy }
            let missing = ProjectReferenceLibrary.uniqueSlug(
                for: slug,
                in: destination.directory,
                occupiedSlugs: destination.assets
                    .map(\.slug) + Array(slugs.values)
            )
            slugs[slug] = missing
            problems.append("Missing reference “\(slug)” used by \(scene.name).")
            return missing
        }
        for index in scene.entities.indices {
            scene.entities[index].referenceAssetSlug = scene.entities[index].referenceAssetSlug.map(binding)
        }
        for index in scene.shots.indices {
            scene.shots[index].referenceAssetSlugs = scene.shots[index].referenceAssetSlugs.map(binding)
        }
        let document = ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene])
        let errors = try ShotsValidation.problems(in: document, catalog: .bundled()).filter { $0.severity == .error }
        guard errors.isEmpty else {
            problems += errors.map { "Scene “\(scene.name)” preserved in the import: \($0.message)" }
            return
        }
        scenes[source.id] = scene.id
        let path = "scenes/\(scene.id)"
        let folder = try LegacyProductionImport.child(path, of: prepared)
        try ShotsDocumentFile.save(document, to: folder.appendingPathComponent("shots.json"))
        try AtomicFile.write(JSONEncoder().encode(SceneEdit()), to: folder.appendingPathComponent("scene.json"))
    }

    private mutating func stageFile(_ source: URL, as path: String, in prepared: URL) throws {
        let target = try LegacyProductionImport.child(path, of: prepared)
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: source, to: target)
        resources.append(path)
    }

    mutating func publish(from archive: URL, to destination: URL) throws {
        guard !complete else { return }
        let prepared = try LegacyProductionImport.child("prepared", of: archive)
        let manager = FileManager.default
        func move(_ path: String) throws {
            let from = try LegacyProductionImport.child(path, of: prepared)
            let to = try LegacyProductionImport.child(path, of: destination)
            if !manager.fileExists(atPath: from.path), manager.fileExists(atPath: to.path) { return }
            try manager.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.moveItem(at: from, to: to)
        }
        var production = try ProductionProject.open(at: destination)
        let additions = assets.filter { asset in !production.assets.contains { $0.id == asset.id } }
        for asset in additions
            where production.assets.contains(where: { $0.slug.caseInsensitiveCompare(asset.slug) == .orderedSame }) {
            throw StudioError
                .message("“\(asset.slug)” was added during this copy. Resolve the name collision before resuming.")
        }
        for path in resources {
            try move(path)
        }
        if !additions.isEmpty { try production.saveAssets(production.assets + additions) }
        for id in scenes.values.sorted() {
            try move("scenes/\(id)")
        }
        complete = true
        try save(in: archive)
        try? manager.removeItem(at: prepared)
    }
}
