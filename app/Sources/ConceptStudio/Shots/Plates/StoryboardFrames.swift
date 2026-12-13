import PrevisCore
import ShotsMedia
import SwiftUI

@MainActor
enum StoryboardFrames {
    /// Draws each shot's first frame at a small size, over its plate when it has one.
    static func draw(
        _ scene: PrevisScene, catalog: ContentCatalog, plateFolder: URL?,
        receive: (ShotID, CGImage?) -> Void
    ) async {
        await draw(
            scene,
            samples: scene.shots.map { ($0, [0]) },
            catalog: catalog,
            plateFolder: plateFolder
        ) { shot, _, image in
            receive(shot, image)
        }
    }

    static func drawKeys(
        _ scene: PrevisScene, shot: Shot, frames: [Int], catalog: ContentCatalog, plateFolder: URL?,
        receive: (Int, CGImage?) -> Void
    ) async {
        await draw(scene, samples: [(shot, frames)], catalog: catalog, plateFolder: plateFolder) { _, index, image in
            receive(index, image)
        }
    }

    private static func draw(
        _ scene: PrevisScene,
        samples: [(Shot, [Int])],
        catalog: ContentCatalog,
        plateFolder: URL?,
        receive: (ShotID, Int, CGImage?) -> Void
    ) async {
        guard ShotFrameRenderer.isAvailable, let renderer = try? ShotFrameRenderer() else { return }
        let plates = plateFolder.map(PlateImages.init(folder:))
        let look = PrevisLook(scene: scene)
        for (shot, frames) in samples {
            guard let evaluator = try? ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog) else { continue }
            for index in frames {
                guard !Task.isCancelled else { return }
                let frame = evaluator.frame(index)
                let height = 480
                let size = PixelSize(
                    width: max(2, Int((Double(height) * shot.canvas.aspect).rounded())),
                    height: height
                )
                var picture: CGImage?
                if let plate = frame.plate, let plates {
                    let guide = try? await ShotCompositionGuide(
                        frame: frame, scene: scene, shot: shot, plate: plate, images: plates, outputSize: size
                    )
                    picture = try? await guide?.image(renderer: renderer, look: look, options: .labelledGuide)
                }
                if picture == nil { picture = try? await renderer.image(of: frame, look: look, size: size) }
                guard !Task.isCancelled else { return }
                receive(shot.id, index, picture)
            }
        }
    }
}
