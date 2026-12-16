import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// What Edit shows for a placement whose take is missing: the shot's chosen opening picture, or its blocking.
struct SceneBoard {
    let image: CGImage
    /// The opening picture's own file. Nil for a drawing of the blocking.
    let file: URL?
}

struct SceneBoards: ViewModifier {
    private struct Request: Equatable {
        let sceneRevision: Int
        let frames: [UUID: Int]
    }

    let project: ProductionProject
    let scene: PrevisScene
    let edit: SceneEdit?
    let cut: SceneCut?
    let store: ShotsStore?
    @Binding var boards: [UUID: SceneBoard]

    func body(content: Content) -> some View {
        content.task(id: request) {
            guard let request, let edit, let store else { return }
            boards = boards.filter { request.frames[$0.key] != nil }
            await Self.draw(
                request.frames, project: project, scene: scene, edit: edit,
                catalog: store.catalog, plateFolder: store.plateFolder
            ) { boards[$0] = $1 }
        }
    }

    private var request: Request? {
        guard let cut, edit != nil else { return nil }
        return Request(
            sceneRevision: scene.revision,
            frames: Dictionary(
                cut.placements.filter { $0.url == nil }.map { ($0.id, $0.inFrame) }, uniquingKeysWith: { $1 }
            )
        )
    }

    /// Draws the first frame each placement uses. Reads local files only.
    @MainActor static func draw(
        _ frames: [UUID: Int], project: ProductionProject, scene: PrevisScene, edit: SceneEdit,
        catalog: ContentCatalog, plateFolder: URL?, receive: (UUID, SceneBoard?) -> Void
    ) async {
        for shot in scene.shots {
            let placements = edit.placements.filter { $0.shotID == shot.id && frames[$0.placementID] != nil }
            guard !placements.isEmpty else { continue }
            let opening = placements.contains { frames[$0.placementID] == 0 }
                ? await project.openingPicture(of: shot, in: scene) : nil
            var blocked: [Int: [UUID]] = [:]
            for placement in placements {
                let frame = frames[placement.placementID] ?? 0
                if frame == 0, let opening {
                    receive(placement.placementID, opening)
                } else {
                    blocked[frame, default: []].append(placement.placementID)
                }
            }
            guard !blocked.isEmpty, !Task.isCancelled else { continue }
            guard shot.hasBlocking(in: scene) else {
                blocked.values.joined().forEach { receive($0, nil) }
                continue
            }
            await StoryboardFrames.drawKeys(
                scene, shot: shot, frames: blocked.keys.sorted(), catalog: catalog, plateFolder: plateFolder
            ) { frame, image in
                for id in blocked[frame] ?? [] {
                    receive(id, image.map { SceneBoard(image: $0, file: nil) })
                }
            }
        }
    }
}

private extension ProductionProject {
    func openingPicture(of shot: Shot, in scene: PrevisScene) async -> SceneBoard? {
        guard let plan = try? plan(sceneID: scene.id, shot: shot, scene: scene),
              case let .picture(path) = plan.source(for: .first),
              let file = ReferenceAssetPaths.confinedURL(relativePath: path, in: directory) else { return nil }
        let image = await Task.detached { PhotoThumbnails.decode(file, maxPixels: 1280) }.value
        return image.map { SceneBoard(image: $0, file: file) }
    }
}
