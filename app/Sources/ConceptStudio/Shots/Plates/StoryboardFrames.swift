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
        guard ShotFrameRenderer.isAvailable, let renderer = try? ShotFrameRenderer() else { return }
        let plates = plateFolder.map(PlateImages.init(folder:))
        let look = PrevisLook(scene: scene)
        for shot in scene.shots {
            if Task.isCancelled { return }
            guard let evaluator = try? ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog) else {
                continue
            }
            let frame = evaluator.frame(0)
            let height = 480
            let size = PixelSize(width: max(2, Int((Double(height) * shot.canvas.aspect).rounded())), height: height)
            var picture: CGImage?
            if let plate = frame.plate, let image = try? plates?.image(for: plate) {
                picture = try? await renderer.image(
                    of: frame, over: image, look: look, options: .labelledGuide, sensor: shot.camera.sensor, size: size
                )
            }
            if picture == nil { picture = try? await renderer.image(of: frame, look: look, size: size) }
            guard !Task.isCancelled else { return }
            receive(shot.id, picture)
        }
    }
}
