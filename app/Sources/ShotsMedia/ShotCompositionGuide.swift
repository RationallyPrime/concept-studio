import CoreGraphics
import PrevisCore

/// The same camera, photographed background and stand-ins for the Staging well and the exported key.
@MainActor package struct ShotCompositionGuide {
    private let frame: SceneFrame
    private let background: CGImage
    private let sensor: Sensor
    private let size: PixelSize

    static func canvas(shot: Shot, plate: LocationPlate?) -> ShotCanvas {
        shot.keyCanvas ?? plate.map { ShotCanvas(width: $0.size.width, height: $0.size.height) } ?? shot.canvas
    }

    package init(frame: SceneFrame, scene: PrevisScene, shot: Shot, plate: LocationPlate, images: PlateImages)
    async throws {
        sensor = shot.camera.sensor
        size = Self.canvas(shot: shot, plate: plate).pixelSize
        var frame = frame
        let camera = frame.camera
        frame.camera.verticalFOV = CameraFrame.make(
            position: camera.position, pan: camera.pan, tilt: camera.tilt, roll: camera.roll,
            focalLength: camera.focalLength, sensor: sensor, aspect: size.aspect
        ).verticalFOV
        self.frame = frame
        background = try await Self.background(
            for: frame,
            plate: plate,
            images: images,
            scene: scene,
            shot: shot,
            size: size
        )
    }

    package func image(renderer: ShotFrameRenderer, look: PrevisLook, options: StandInOptions) async throws -> CGImage {
        try await renderer.image(of: frame, over: background, look: look, options: options, sensor: sensor, size: size)
    }

    /// At a matched viewpoint, keep the original photograph, including details outside the modeled set.
    /// For a different viewpoint only photographed surfaces visible from a source camera supply pixels.
    private static func background(
        for frame: SceneFrame,
        plate: LocationPlate,
        images: PlateImages,
        scene: PrevisScene, shot: Shot, size: PixelSize
    ) async throws -> CGImage {
        func matchesView(_ source: LocationPlate) -> Bool {
            source.match?.sensor == shot.camera.sensor && source.match?.agrees(with: frame.camera) == true
        }
        let activeImage = try images.image(for: plate)
        guard plate.match != nil, !matchesView(plate) else { return activeImage }
        let auxiliary = scene.plates.filter { $0.id != plate.id && $0.match != nil }
        for source in auxiliary where matchesView(source) {
            if let image = try? images.image(for: source) { return image }
        }
        var sources = [(plate: plate, image: activeImage)]
        for source in auxiliary where !matchesView(source) {
            if let image = try? images.image(for: source) { sources.append((source, image)) }
        }
        return try await PlateReprojection.image(for: frame, size: size, sources: sources)
    }
}
