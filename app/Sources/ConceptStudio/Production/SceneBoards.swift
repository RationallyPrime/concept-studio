import ConceptCore
import CoreMedia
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
    let time: CMTime
    let playback: SceneBoardPlayback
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
        .onChange(of: Self.moving(
            at: time,
            cut: cut,
            edit: edit,
            boards: boards,
            sceneRevision: scene.revision
        )) { _, frame in
            guard let store else { return }
            playback.show(frame) { [scene, store] id in
                guard let shot = scene.shots.first(where: { $0.id == id }), ShotFrameRenderer.isAvailable,
                      let renderer = try? ShotFrameRenderer() else { return nil }
                return StoryboardFrames.Drawer(
                    scene, shot: shot, catalog: store.catalog,
                    plates: store.plateFolder.map(PlateImages.init(folder:)), renderer: renderer
                )
            }
        }
    }

    /// Only blocking moves. A chosen opening picture stays, and a part's first frame is already drawn.
    static func moving(
        at time: CMTime, cut: SceneCut?, edit: SceneEdit?, boards: [UUID: SceneBoard], sceneRevision: Int
    ) -> SceneBoardPlayback.Frame? {
        guard let item = cut?.placement(at: time), item.url == nil, let board = boards[item.id], board.file == nil,
              let shot = edit?.placements.first(where: { $0.placementID == item.id })?.shotID else { return nil }
        let index = item.boardFrame(at: time)
        guard index != item.inFrame else { return nil }
        return .init(placement: item.id, shot: shot, sceneRevision: sceneRevision, index: index)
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
            guard !Task.isCancelled else { return }
            var blocked: [Int: [UUID]] = [:]
            for placement in placements {
                let frame = frames[placement.placementID] ?? 0
                if frame == 0, let opening {
                    receive(placement.placementID, opening)
                } else {
                    blocked[frame, default: []].append(placement.placementID)
                }
            }
            guard !blocked.isEmpty else { continue }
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

extension StudioSession {
    /// Follow a placement back to its shot: its takes, or without one its staging at the frame on screen.
    func openShot(of item: SceneCut.Placement, at time: CMTime, in scene: PrevisScene, edit: SceneEdit?) {
        guard let shotID = edit?.placements.first(where: { $0.placementID == item.id })?.shotID,
              scene.shots.contains(where: { $0.id == shotID }) else { return }
        openScene(scene.id, shotID: shotID)
        guard showsSteps(for: shotID, in: scene.id) else { return }
        guard item.url == nil else { return showShotStep(.takes) }
        showShotStep(.staging)
        sceneShots?.playhead = item.boardFrame(at: time)
    }
}
