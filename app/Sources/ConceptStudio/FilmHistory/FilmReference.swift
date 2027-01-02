import Foundation
import PrevisCore
import ShotsMedia

/// Something a film's file points to that can go away without a step of Undo: a recording someone deleted, an
/// appearance a World version no longer has, or a file removed in Finder. Undo and Redo ask for all of them here.
///
/// Blockout's own pictures and sounds are left out. Studio never deletes them, and a missing one is no reason to
/// refuse to bring back a shot.
enum FilmReference: Hashable {
    case recording(UUID, of: UUID)
    case appearance(slug: String)
    case speaker(UUID)
    case importedAdapter(UUID, slug: String)
    case refPack(build: String, slug: String)
    case shot(SceneID, ShotID)
    case take(SceneID, ShotID, UUID)
    /// By its path in the film's folder.
    case file(String)
}

extension FilmTransaction {
    /// Whether the save would bring back something that is gone. What already leads nowhere doesn't count.
    func bringsBackSomethingGone() throws -> Bool {
        let saved = FilmTransaction(film: film)
        return try writes.keys.contains { file in
            let before = (try? saved.references(in: file)) ?? []
            return try references(in: file).subtracting(before).contains { try !holds($0) }
        }
    }

    private func references(in file: FilmFile) throws -> Set<FilmReference> {
        switch file {
        case .film: try Set(assets().flatMap(\.references))
        case .scriptLinks: try read(ScreenplayLinks.self, from: file)?.references ?? []
        case let .cut(scene): try read(SceneEdit.self, from: file)?.references(in: scene) ?? []
        case .blockout: try Set(
                (read(ShotsDocument.self, from: file)?.scenes ?? []).flatMap { scene in
                    scene.entities.compactMap(\.referenceAssetSlug) + scene.shots.flatMap(\.referenceAssetSlugs)
                }.map(FilmReference.appearance)
            )
        case .cast: try Set(
                (read([SceneCastMember].self, from: file) ?? []).flatMap { [$0.slug, $0.wornBy].compactMap(\.self) }
                    .map(FilmReference.appearance)
            )
        case .style: []
        case .plan: try read(ShotPlan.self, from: file)?.references ?? []
        }
    }

    private func assets() throws -> [ProductionAsset] {
        try ProductionProject.assets(in: self)
    }

    private func holds(_ reference: FilmReference) throws -> Bool {
        switch reference {
        case let .recording(id, asset):
            return try assets().first { $0.id == asset }?.voiceCasting?.recordings.contains { $0.id == id } == true
        case let .appearance(slug): return try assets().contains { $0.slug == slug }
        case let .speaker(id): return try assets().contains { $0.id == id }
        case let .importedAdapter(id, slug):
            return try assets().first { $0.slug == slug }?.hubAdapters.contains { $0.id == id } == true
        case let .refPack(build, slug):
            let folder = ReferenceAssetCatalog.folder(inProject: film)
            return ReferenceAssetCatalog.builds(in: folder).contains {
                $0.slug == slug && $0.buildDirectory.lastPathComponent == build
            }
        case let .shot(scene, shot):
            let blockout = try read(ShotsDocument.self, from: .blockout(scene))
            return blockout?.scenes.contains { $0.shots.contains { $0.id == shot } } == true
        case let .take(scene, shot, id):
            return holdsFile("scenes/\(scene)/shots/\(shot)/takes/\(id.uuidString)/take.json")
        case let .file(path): return holdsFile(path)
        }
    }

    private func holdsFile(_ path: String) -> Bool {
        ReferenceAssetPaths.confinedURL(relativePath: path, in: film) != nil
    }
}

private extension ProductionAsset {
    var references: [FilmReference] {
        var files = pictures.flatMap { [$0.original, $0.approvedCut].compactMap(\.self) }
        files += [clip?.path].compactMap(\.self)
        files += (voiceCasting?.recordings ?? []).map(\.audioRelativePath)
        files += hubAdapters.map(\.relativePath)
        let approved = voiceCasting?.approvedRecordingID.map { FilmReference.recording($0, of: id) }
        return files.map(FilmReference.file) + [approved].compactMap(\.self)
    }
}

private extension ScreenplayLinks {
    var references: Set<FilmReference> {
        let shots = links.flatMap(\.targets).compactMap { target in
            target.shotID.map { FilmReference.shot(target.sceneID, $0) }
        }
        return Set(shots + speakers.values.map(FilmReference.speaker))
    }
}

private extension SceneEdit {
    func references(in scene: SceneID) -> Set<FilmReference> {
        let takes = chosenTakeByShot.compactMap { shot, take in
            UUID(uuidString: take).map { FilmReference.take(scene, shot, $0) }
        }
        return Set(takes + placements.map { .shot(scene, $0.shotID) })
    }
}

private extension ShotPlan {
    var references: Set<FilmReference> {
        let routed = routes.flatMap { route -> [FilmReference?] in
            [
                .appearance(slug: route.slug), route.wornBy.map(FilmReference.appearance),
                route.method == .refpack ? route.buildID.map { .refPack(build: $0, slug: route.slug) } : nil,
                route.method == .adapter
                    ? route.importedAdapterID.map { .importedAdapter($0, slug: route.slug) } : nil,
            ]
        }
        let pictures = [firstFrameSource, lastFrameSource].map { source -> String? in
            guard case let .picture(path) = source else { return nil }
            return path
        } + (timedGuide?.inputs ?? []).map(\.retainedPath)
        return Set((routed + pictures.map { $0.map(FilmReference.file) }).compactMap(\.self))
    }
}
