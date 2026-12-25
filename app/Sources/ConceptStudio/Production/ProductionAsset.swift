import ConceptCore
import CoreGraphics
import Foundation
import PrevisCore
import ShotsMedia

/// One appearance of a World entry, or one piece of the film's reference material.
struct ProductionAsset: Identifiable, Codable, Equatable, Sendable {
    let assetID: UUID
    /// Permanent within a film. Shots, RefPacks and saved takes find this appearance by it.
    private(set) var slug: String
    /// The entry's name, the same for all its appearances.
    var name: String
    /// What sets this appearance apart, such as “Travelling cloak”. Nil for an entry's first, unnamed appearance.
    var appearance: String?
    var role: ReferenceAssetRole
    var description = ""
    /// True when the captioner wrote `description` (or a build used it as the RefPack text); false or absent
    /// when it is the user's own notes, which a build sends to the captioner to rewrite.
    var descriptionByCaptioner: Bool?
    var adapterID: UUID?
    var importedAdapters: [HubImportedAdapter]?

    var hubAdapters: [HubImportedAdapter] {
        importedAdapters ?? []
    }

    var pictures: [ProductionPicture] = []
    /// Movement or sound saved from a take.
    var clip: ProductionClip?
    /// Portable voice casting auditions, chosen voice, shortlist and approved performance.
    var voiceCasting: CharacterVoiceCasting?

    var id: UUID {
        assetID
    }

    /// Tells two appearances of the same entry apart wherever one is chosen. Prompts use `name`.
    var title: String {
        appearance.map { "\(name) · \($0)" } ?? name
    }

    /// The same appearance under another film's or World's reference names.
    func renamingSlugs(_ rename: (String) -> String) -> Self {
        var copy = self
        copy.slug = rename(slug)
        return copy
    }

    var kindLabel: String {
        switch role {
        case .character: "Person"
        case .location: "Place"
        default: role.displayName
        }
    }

    var requiresCut: Bool {
        role.supportsWhiteCut
    }

    var picturesNeedingCut: [ProductionPicture] {
        pictures.filter(needsPictureReview)
    }

    func needsPictureReview(_ picture: ProductionPicture) -> Bool {
        requiresCut && picture.approvedCut == nil && picture.originalApproved != true
    }

    func usedShots(in scene: PrevisScene) -> [Shot] {
        // The planning exporter merges scene entity bindings with each shot's explicit bindings.
        if scene.entities.contains(where: { $0.referenceAssetSlug == slug }) { return scene.shots }
        return scene.shots.filter { $0.referenceAssetSlugs.contains(slug) }
    }

    func currentPictureBuildInputs(in directory: URL) -> [ReferenceAssetBuildInput] {
        pictures.compactMap { picture in
            guard let file = try? picture.source(in: directory) else { return nil }
            let original = picture.approvedCut
                .flatMap { _ in try? picture.source(in: directory, useCut: false) }
            return ReferenceAssetBuildInput(
                sampleID: picture.name, fileURL: file, kind: .image, originalURL: original
            )
        }
    }

    /// Rebuilds a prior request using the asset's live pictures (after edits, crops, reorders, or re-cuts)
    /// while preserving prior build options and companion audio.
    func rebuiltRequest(
        from prior: ReferenceAssetBuildRequest,
        description: String,
        in directory: URL
    ) -> ReferenceAssetBuildRequest {
        let visuals = role.defaultMediaKind == .image && !pictures.isEmpty
            ? currentPictureBuildInputs(in: directory)
            : prior.visualInputs
        var config = prior.config
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        config.referenceDescription = trimmed
        config.descriptionAuthoredByCaptioner = !trimmed.isEmpty
        return ReferenceAssetBuildRequest(
            slug: prior.slug,
            name: name,
            trigger: prior.trigger,
            config: config,
            visualInputs: visuals.isEmpty ? prior.visualInputs : visuals,
            audioInput: prior.audioInput,
            priorAssetDescription: prior.priorAssetDescription
        )
    }
}

struct ProductionPicture: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    var original: String
    var approvedCut: String?
    /// An explicit choice. A legacy picture without a cut may never have been reviewed.
    var originalApproved: Bool?
    /// Set when the picture is a frame of a take.
    var excerpt: TakeExcerpt?

    func source(in project: URL, useCut: Bool = true) throws -> URL {
        let path = useCut ? approvedCut ?? original : original
        guard let source = ReferenceAssetCatalog.safeRelativeURL(path, base: project),
              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw StudioError.message("“\(name)” is missing from this project. Add its picture again.")
        }
        return source
    }
}

extension ProductionProject {
    mutating func storeAsset(_ asset: ProductionAsset) throws {
        var entries = entries
        var materials = materials
        let refiled = WorldEntry(asset)
        if let index = materials.firstIndex(where: { $0.id == asset.id }) {
            if let refiled {
                materials.remove(at: index)
                entries.append(refiled)
            } else { materials[index] = asset }
        } else if let index = entries.firstIndex(where: { $0.appearances.contains { $0.id == asset.id } }) {
            if refiled?.kind == entries[index].kind {
                try entries[index].update(asset)
            } else if entries[index].appearances.count > 1 {
                throw StudioError.message("“\(asset.name)” has other appearances, so its role can’t change.")
            } else if let refiled {
                entries[index] = refiled
            } else {
                entries.remove(at: index)
                materials.append(asset)
            }
        } else {
            try requireFreeSlug(asset.slug)
            if let refiled { entries.append(refiled) } else { materials.append(asset) }
        }
        try saveWorld(entries: entries, materials: materials)
    }

    private func requireFreeSlug(_ slug: String) throws {
        guard !assets.contains(where: { $0.slug.caseInsensitiveCompare(slug) == .orderedSame })
        else { throw StudioError.message("Another asset already uses this reference slug.") }
    }

    /// Adds an appearance that starts as a copy of one the entry already has, so changing one thing is quick.
    /// It has its own pictures and no RefPack: a RefPack belongs to the pictures it was built from.
    @discardableResult
    mutating func addAppearance(named name: String, copying sourceID: UUID) throws -> ProductionAsset {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw StudioError.message("Enter a name for this appearance.") }
        var entries = entries
        guard let index = entries.firstIndex(where: { $0.appearances.contains { $0.id == sourceID } }),
              let source = entries[index].appearances.first(where: { $0.id == sourceID }) else {
            throw StudioError.message("Choose a character, location or artifact in Cast & World.")
        }
        var copy = newAsset(name: "\(source.name) \(title)", role: source.role)
        copy.name = source.name
        copy.appearance = title
        copy.description = source.description
        copy.descriptionByCaptioner = source.descriptionByCaptioner
        copy.adapterID = source.adapterID
        copy.importedAdapters = source.importedAdapters
        var written: [URL] = []
        do {
            for picture in source.pictures {
                var copied = try copyPicture(
                    picture.source(in: directory, useCut: false),
                    cut: picture.approvedCut.map { _ in try picture.source(in: directory) },
                    name: picture.name, assetID: copy.id, written: &written
                )
                copied.originalApproved = picture.originalApproved
                copied.excerpt = picture.excerpt
                copy.pictures.append(copied)
            }
            try entries[index].add(copy)
            try saveWorld(entries: entries, materials: materials)
            return copy
        } catch {
            for file in written {
                try? FileManager.default.removeItem(at: file)
            }
            throw error
        }
    }

    func newAsset(name: String, role: ReferenceAssetRole) -> ProductionAsset {
        ProductionAsset(
            assetID: UUID(), slug: ProjectReferenceLibrary.uniqueSlug(
                for: name,
                in: directory,
                occupiedSlugs: assets.map(\.slug)
            ),
            name: name, role: role
        )
    }

    mutating func addPictures(_ files: [URL], cuts: [URL: URL], originals: Set<URL> = [], to assetID: UUID) throws {
        guard var asset = assets.first(where: { $0.id == assetID }) else {
            throw StudioError.message("Choose a cast or world asset for these pictures.")
        }
        var written: [URL] = []
        do {
            for file in files {
                var picture = try copyPicture(
                    file,
                    cut: cuts[file],
                    name: file.lastPathComponent,
                    assetID: assetID,
                    written: &written
                )
                if cuts[file] == nil, originals.contains(file) { picture.originalApproved = true }
                asset.pictures.append(picture)
            }
            try storeAsset(asset)
        } catch {
            for file in written {
                try? FileManager.default.removeItem(at: file)
            }
            throw error
        }
    }

    /// Apply reviewed cuts to the existing pictures. Shot routes keep the picture IDs they selected.
    mutating func approveCuts(_ cuts: [URL: URL], originals: Set<URL> = [], for assetID: UUID) throws {
        guard !cuts.isEmpty || !originals.isEmpty, var asset = assets.first(where: { $0.id == assetID }) else { return }
        var written: [URL] = []
        do {
            for index in asset.pictures.indices where asset.pictures[index].approvedCut == nil {
                let picture = asset.pictures[index]
                let original = try picture.source(in: directory, useCut: false)
                guard let cut = cuts[original] else {
                    if originals.contains(original) { asset.pictures[index].originalApproved = true }
                    continue
                }
                asset.pictures[index].originalApproved = nil
                let path = "Cast & World/\(asset.id.uuidString)/pictures/\(UUID().uuidString)-cut.png"
                guard let target = ReferenceAssetCatalog.safeRelativeURL(path, base: directory) else {
                    throw StudioError.message("Restore this asset’s picture folder.")
                }
                try FileManager.default.copyItem(at: cut, to: target)
                written.append(target)
                asset.pictures[index].approvedCut = path
            }
            try storeAsset(asset)
        } catch {
            for url in written {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    /// Replaces an existing picture's approved white cutout with a fresh cut, or reverts to its original (`nil`).
    mutating func replaceCut(_ cutURL: URL?, for pictureID: UUID, in assetID: UUID) throws {
        guard var asset = assets.first(where: { $0.id == assetID }),
              let index = asset.pictures.firstIndex(where: { $0.id == pictureID }) else { return }
        let oldCutPath = asset.pictures[index].approvedCut
        var written: URL?
        do {
            asset.pictures[index].originalApproved = cutURL == nil ? true : nil
            if let cutURL {
                let path = "Cast & World/\(asset.id.uuidString)/pictures/\(UUID().uuidString)-cut.png"
                guard let target = ReferenceAssetCatalog.safeRelativeURL(path, base: directory) else {
                    throw StudioError.message("Restore this asset’s picture folder.")
                }
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try FileManager.default.copyItem(at: cutURL, to: target)
                written = target
                asset.pictures[index].approvedCut = path
            } else {
                asset.pictures[index].approvedCut = nil
            }
            try storeAsset(asset)
        } catch {
            if let written { try? FileManager.default.removeItem(at: written) }
            throw error
        }
        if let oldCutPath,
           let oldURL = ReferenceAssetCatalog.safeRelativeURL(oldCutPath, base: directory) {
            try? FileManager.default.removeItem(at: oldURL)
        }
    }

    /// Crops an existing picture to `rectangle` (normalized top-left coordinates) at native pixel resolution
    /// without scaling. Clears any prior white cutout so it can be re-cut against the cropped pixels.
    mutating func cropPicture(_ pictureID: UUID, to rectangle: CGRect, in assetID: UUID) throws {
        guard var asset = assets.first(where: { $0.id == assetID }),
              let index = asset.pictures.firstIndex(where: { $0.id == pictureID }) else { return }
        let originalURL = try asset.pictures[index].source(in: directory, useCut: false)
        let croppedData = try MediaEditor.cropped(Data(contentsOf: originalURL), rectangle: rectangle)
        let oldOriginalPath = asset.pictures[index].original
        let oldCutPath = asset.pictures[index].approvedCut
        let newPath = "Cast & World/\(asset.id.uuidString)/pictures/\(UUID().uuidString).png"
        guard let target = ReferenceAssetCatalog.safeRelativeURL(newPath, base: directory) else {
            throw StudioError.message("Restore this asset’s picture folder.")
        }
        var written: URL?
        do {
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try croppedData.write(to: target, options: .atomic)
            written = target
            if let receipt = PictureReceipt.read(originalURL) { try receipt.write(beside: target) }
            asset.pictures[index].original = newPath
            asset.pictures[index].originalApproved = nil
            asset.pictures[index].approvedCut = nil
            try storeAsset(asset)
        } catch {
            if let written {
                try? FileManager.default.removeItem(at: written)
                try? FileManager.default.removeItem(at: PictureReceipt.sidecar(written))
            }
            throw error
        }
        try? FileManager.default.removeItem(at: PictureReceipt.sidecar(originalURL))
        for oldPath in [oldOriginalPath, oldCutPath].compactMap(\.self) where oldPath != newPath {
            if let oldURL = ReferenceAssetCatalog.safeRelativeURL(oldPath, base: directory) {
                try? FileManager.default.removeItem(at: oldURL)
            }
        }
    }

    /// Removes one source picture from an asset and cleans up its stored original and cutout files.
    mutating func removePicture(_ pictureID: UUID, from assetID: UUID) throws {
        guard var asset = assets.first(where: { $0.id == assetID }),
              let index = asset.pictures.firstIndex(where: { $0.id == pictureID }) else { return }
        let removed = asset.pictures.remove(at: index)
        try storeAsset(asset)
        for relative in [removed.original, removed.approvedCut].compactMap(\.self) {
            if let url = ReferenceAssetCatalog.safeRelativeURL(relative, base: directory) {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(at: PictureReceipt.sidecar(url))
            }
        }
    }

    /// Moves a picture by `offset` (`-1` earlier, `+1` later) within the asset's ordered reference pictures.
    mutating func movePicture(_ pictureID: UUID, offset: Int, in assetID: UUID) throws {
        guard offset != 0, var asset = assets.first(where: { $0.id == assetID }),
              let index = asset.pictures.firstIndex(where: { $0.id == pictureID }) else { return }
        let destination = index + offset
        guard asset.pictures.indices.contains(destination) else { return }
        let item = asset.pictures.remove(at: index)
        asset.pictures.insert(item, at: destination)
        try storeAsset(asset)
    }

    /// A copy has a fresh asset identity and independent picture/build bytes. The library link stays cross-project.
    @discardableResult
    mutating func copyAsset(
        _ source: ProductionAsset,
        from sourceDirectory: URL,
        build: ReferenceAssetRecord?
    ) throws -> ProductionAsset {
        let original = sourceDirectory.resolvingSymlinksInPath().standardizedFileURL
        guard original != directory.resolvingSymlinksInPath().standardizedFileURL else {
            throw StudioError.message("Choose a different project to copy from.")
        }
        let slug = ProjectReferenceLibrary.uniqueSlug(
            for: source.slug,
            in: directory,
            occupiedSlugs: assets.map(\.slug)
        )
        var copy = ProductionAsset(
            assetID: UUID(),
            slug: slug,
            name: source.name,
            appearance: source.appearance,
            role: source.role,
            description: source.description,
            descriptionByCaptioner: source.descriptionByCaptioner,
            adapterID: source.adapterID,
            importedAdapters: source.importedAdapters
        )
        let destinationAccess = directory.startAccessingSecurityScopedResource()
        defer { if destinationAccess { directory.stopAccessingSecurityScopedResource() } }
        let access = sourceDirectory.startAccessingSecurityScopedResource()
        defer { if access { sourceDirectory.stopAccessingSecurityScopedResource() } }
        var written: [URL] = []
        do {
            for picture in source.pictures {
                let file = try picture.source(in: original, useCut: false)
                let cut = try picture.approvedCut.map { _ in try picture.source(in: original) }
                var copied = try copyPicture(file, cut: cut, name: picture.name, assetID: copy.id, written: &written)
                copied.originalApproved = picture.originalApproved
                copied.excerpt = picture.excerpt
                copy.pictures.append(copied)
            }
            if let clip = source.clip {
                copy.clip = try copyClip(
                    clip.source(in: original), clip.excerpt, sha256: clip.sha256, assetID: copy.id, written: &written
                )
            }
            // A character's first appearance holds the voice for all of them.
            let owner = source.role == .character
                ? (try? ProductionProject.open(at: original))?.voiceOwner(of: source) : nil
            if let voiceCasting = source.voiceCasting ?? owner?.voiceCasting {
                copy.voiceCasting = try copyVoiceCasting(
                    voiceCasting, from: original, toAssetID: copy.id, written: &written
                )
            }
            for adapter in source.hubAdapters {
                if let existing = ReferenceAssetPaths.confinedURL(relativePath: adapter.relativePath, in: directory) {
                    guard try RunArtifacts.sha256(of: existing) == adapter.source.sha256 else {
                        throw StudioError.message("Restore the imported adapter in this project.")
                    }
                    continue
                }
                guard let file = ReferenceAssetPaths.confinedURL(relativePath: adapter.relativePath, in: original)
                else {
                    throw StudioError.message("Restore the imported adapter in the source project.")
                }
                try adapter.install(file, into: directory)
                written.append(adapter.folder(in: directory))
            }
            if let build {
                try ProjectReferenceLibrary.importBuild(build, from: original, as: slug, into: directory)
                let root = try ProjectReferenceLibrary.writableRoot(in: directory)
                let buildID = build.buildDirectory.lastPathComponent
                written.append(root.appendingPathComponent(slug).appendingPathComponent(buildID))
                try written.append(ProjectReferenceSources.folder(for: slug, buildID: buildID, in: directory))
            }
            try storeAsset(copy)
            return copy
        } catch {
            for file in written {
                try? FileManager.default.removeItem(at: file)
            }
            throw error
        }
    }

    func copyPicture(
        _ file: URL,
        cut: URL?,
        name: String,
        assetID: UUID,
        written: inout [URL]
    ) throws -> ProductionPicture {
        let pictureID = UUID()
        let folder = "Cast & World/\(assetID.uuidString)/pictures"
        let path = "\(folder)/\(pictureID.uuidString).\(file.pathExtension)"
        let cutPath = cut.map { _ in "\(folder)/\(pictureID.uuidString)-cut.png" }

        func copy(_ url: URL, to relative: String) throws {
            guard let destination = ReferenceAssetCatalog.safeRelativeURL(relative, base: directory)
            else { throw StudioError.message("The picture folder must be inside this production.") }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw StudioError.message("Choose a picture file for “\(name)”.")
            }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: url, to: destination)
            written.append(destination)
        }

        try copy(file, to: path)
        if let receipt = PictureReceipt.read(file), let target = ReferenceAssetCatalog.safeRelativeURL(
            path,
            base: directory
        ) {
            try receipt.write(beside: target)
            written.append(PictureReceipt.sidecar(target))
        }
        if let cut, let cutPath { try copy(cut, to: cutPath) }
        return ProductionPicture(id: pictureID, name: name, original: path, approvedCut: cutPath)
    }
}
