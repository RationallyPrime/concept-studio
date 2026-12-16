import CoreGraphics
import CoreImage
import PrevisCore

/// The same camera, photographed background and stand-ins for the Staging well and the exported key.
@MainActor package struct ShotCompositionGuide {
    private let frame: SceneFrame
    private let background: CGImage
    private let sensor: Sensor
    private let size: PixelSize

    package nonisolated static func canvas(shot: Shot, plate: LocationPlate?) -> ShotCanvas {
        shot.keyCanvas ?? plate.map { ShotCanvas(width: $0.size.width, height: $0.size.height) } ?? shot.canvas
    }

    /// The lens as it frames the guide, whose shape can differ from the shot's.
    package nonisolated static func verticalFOV(of camera: CameraFrame, sensor: Sensor, aspect: Double) -> Double {
        CameraFrame.make(
            position: camera.position, pan: camera.pan, tilt: camera.tilt, roll: camera.roll,
            focalLength: camera.focalLength, sensor: sensor, aspect: aspect
        ).verticalFOV
    }

    package init(
        frame: SceneFrame,
        scene: PrevisScene,
        shot: Shot,
        plate: LocationPlate,
        images: PlateImages,
        outputSize: PixelSize? = nil
    )
    async throws {
        sensor = shot.camera.sensor
        size = outputSize ?? Self.canvas(shot: shot, plate: plate).pixelSize
        var frame = frame
        frame.camera.verticalFOV = Self.verticalFOV(of: frame.camera, sensor: sensor, aspect: size.aspect)
        self.frame = frame
        background = try await Self.background(
            for: frame,
            plate: plate,
            images: images,
            plates: scene.plates,
            sensor: sensor,
            size: size
        )
    }

    package func image(renderer: ShotFrameRenderer, look: PrevisLook, options: StandInOptions) async throws -> CGImage {
        try await renderer.image(of: frame, over: background, look: look, options: options, sensor: sensor, size: size)
    }

    private static let context = CIContext()

    /// Rectify the photographed quadrilateral before compositing. Core Image uses bottom-left coordinates.
    private static func reframe(_ image: CGImage, corners: [Point2], size: PixelSize) throws -> CGImage {
        let points = corners.map { CIVector(x: $0.x, y: Double(image.height) - $0.y) }
        let crop = CIImage(cgImage: image).applyingFilter("CIPerspectiveCorrection", parameters: [
            "inputTopLeft": points[0], "inputTopRight": points[1],
            "inputBottomRight": points[2], "inputBottomLeft": points[3],
        ])
        let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        let scaled = crop.transformed(by: CGAffineTransform(
            scaleX: bounds.width / crop.extent.width, y: bounds.height / crop.extent.height
        ))
        guard let result = context.createCGImage(scaled, from: bounds) else {
            throw ShotsMediaError("The camera crop could not be drawn.")
        }
        return result
    }

    /// At a matched viewpoint, keep the original photograph, including details outside the modeled set.
    /// For a different viewpoint only photographed surfaces visible from a source camera supply pixels.
    package static func background(
        for frame: SceneFrame,
        plate: LocationPlate,
        images: PlateImages,
        plates: [LocationPlate], sensor: Sensor, size: PixelSize
    ) async throws -> CGImage {
        func matchesView(_ source: LocationPlate) -> Bool {
            source.match?.sensor == sensor && source.match?.agrees(with: frame.camera) == true
        }
        let activeImage = try images.image(for: plate)
        guard plate.match != nil, !matchesView(plate) else { return activeImage }
        let auxiliary = plates.filter { $0.id != plate.id && $0.match != nil }
        for source in auxiliary where matchesView(source) {
            if let image = try? images.image(for: source) { return image }
        }
        if let corners = plate.match?.cropCorners(for: frame.camera, output: size, source: plate.size) {
            return try reframe(activeImage, corners: corners, size: size)
        }
        var sources = [(plate: plate, image: activeImage)]
        for source in auxiliary where !matchesView(source) {
            if let image = try? images.image(for: source) { sources.append((source, image)) }
        }
        return try await PlateReprojection.image(for: frame, size: size, sources: sources)
    }
}
