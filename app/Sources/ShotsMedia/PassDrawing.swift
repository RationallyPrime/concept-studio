import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import PrevisCore
import UniformTypeIdentifiers

package enum BlockingGuide: String, Codable {
    case pose, layout

    package func image(_ frame: SceneFrame) throws -> CGImage {
        try PassDrawing.image(size: frame.canvas.pixelSize) { context in
            switch self {
            case .pose: PassDrawing.drawPose(frame, in: context)
            case .layout: _ = PassDrawing.drawLayout(frame, in: context)
            }
        }
    }
}

package extension ShotEvaluator {
    /// Measure the first joint or piece of limb that the pose pass actually draws.
    func firstPoseFrame(of actorID: EntityID) throws -> Int? {
        let mask = try PoseMask(size: frame(0).canvas.pixelSize)
        for index in 0 ..< frameCount {
            try Task.checkCancellation()
            if mask.shows(actorID, in: frame(index)) { return index }
        }
        return nil
    }

    /// Whether the guide draws this actor at a frame, or anyone when no actor is named.
    func guide(_ guide: BlockingGuide, shows actorID: EntityID?, at index: Int) throws -> Bool {
        let frame = frame(index)
        if guide == .pose { return try PoseMask(size: frame.canvas.pixelSize).shows(actorID, in: frame) }
        var visible = false
        _ = try PassDrawing.image(size: frame.canvas.pixelSize) { context in
            visible = PassDrawing.drawLayout(PoseMask.only(actorID, in: frame), in: context)
        }
        return visible
    }
}

private struct PoseMask {
    private let context: CGContext
    private let pixels: UnsafeMutableRawPointer
    private let black: [UInt8]

    init(size: PixelSize) throws {
        guard let context = CGContext(
            data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: size.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let pixels = context.data else { throw ShotsMediaError("Could not measure the pose guide.") }
        context.translateBy(x: 0, y: CGFloat(size.height))
        context.scaleBy(x: 1, y: -1)
        self.context = context
        self.pixels = pixels
        black = [UInt8](repeating: 0, count: size.width * size.height)
    }

    func shows(_ actorID: EntityID?, in frame: SceneFrame) -> Bool {
        PassDrawing.drawPose(Self.only(actorID, in: frame), in: context)
        return memcmp(pixels, black, black.count) != 0
    }

    /// Keep the set and props for occlusion, but exclude the other performers.
    static func only(_ actorID: EntityID?, in frame: SceneFrame) -> SceneFrame {
        guard let actorID else { return frame }
        var frame = frame
        frame.entities.removeAll { $0.isActor && $0.id != actorID }
        return frame
    }
}

/// The passes drawn in 2D from evaluated frames: pose skeletons and layout boxes (CONTRACTS section 8.3).
enum PassDrawing {
    static let formationPoseMinimumHeight = 32.0

    /// OpenPose's COCO-18 colours, in keypoint order. Limb i takes colour i too.
    static let openPoseColors: [(Int, Int, Int)] = [
        (255, 0, 0), (255, 85, 0), (255, 170, 0), (255, 255, 0), (170, 255, 0), (85, 255, 0), (0, 255, 0),
        (0, 255, 85), (0, 255, 170), (0, 255, 255), (0, 170, 255), (0, 85, 255), (0, 0, 255), (85, 0, 255),
        (170, 0, 255), (255, 0, 255), (255, 0, 170), (255, 0, 85),
    ]

    /// OpenPose's limbs, in drawing order.
    static let limbs: [(KeypointName, KeypointName)] = [
        (.neck, .rightShoulder), (.neck, .leftShoulder), (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist),
        (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist), (.neck, .rightHip), (.rightHip, .rightKnee),
        (.rightKnee, .rightAnkle), (.neck, .leftHip), (.leftHip, .leftKnee), (.leftKnee, .leftAnkle),
        (.neck, .nose), (.nose, .rightEye), (.rightEye, .rightEar), (.nose, .leftEye), (.leftEye, .leftEar),
    ]

    /// Layout colours for actors without a label, in actor order.
    static let layoutPalette: [(Int, Int, Int)] = [
        (230, 25, 75), (60, 180, 75), (0, 130, 200), (245, 130, 48), (145, 30, 180), (70, 240, 240),
        (240, 50, 230), (210, 245, 60),
    ]

    /// Drawn the way ComfyUI's DWPose preprocessor draws: on black, limbs at 60 % of their colour, then joints at full
    /// colour on top, without antialiasing, so a keypoint's pixel carries its exact colour. A keypoint behind the
    /// camera is left out, with its limbs.
    static func drawPose(_ frame: SceneFrame, in context: CGContext) {
        let size = frame.canvas.pixelSize
        context.setShouldAntialias(false)
        context.setFillColor(color((0, 0, 0)))
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        // OpenPose's stickwidth: the limb's half-width and the joint radius, 4 px on a 640 px canvas.
        let stick = max(1, Double(size.width) / 160)
        // A set piece or prop in front hides what is behind it, so the control never asks for a leg in front of
        // the table it stands behind.
        let sight = SightLines(frame: frame)
        let bodies = poseKeypoints(in: frame).map { keypoints in
            Dictionary(keypoints.map { ($0.name, $0.position) }, uniquingKeysWith: { first, _ in first })
        }
        let people = bodies.map { body in
            body.filter { !sight.isHidden($0.value) }.compactMapValues { frame.camera.project($0, size: size) }
        }
        func limb(from start: Point2, to end: Point2, index: Int) {
            let (red, green, blue) = openPoseColors[index]
            context.setFillColor(color((red * 3 / 5, green * 3 / 5, blue * 3 / 5)))
            context.saveGState()
            context.translateBy(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            context.rotate(by: atan2(end.y - start.y, end.x - start.x))
            let length = hypot(end.x - start.x, end.y - start.y)
            context.fillEllipse(in: CGRect(x: -length / 2, y: -stick, width: length, height: 2 * stick))
            context.restoreGState()
        }
        for body in bodies {
            for (index, pair) in limbs.enumerated() {
                guard let from = body[pair.0], let to = body[pair.1],
                      let start = frame.camera.project(from, size: size),
                      let end = frame.camera.project(to, size: size)
                else { continue }
                if sight.isEmpty {
                    limb(from: start, to: end, index: index)
                    continue
                }
                // The visible stretches of the limb, found by walking along it.
                let steps = 16
                var runStart: Int?
                for step in 0 ... steps {
                    let visible = step < steps && !sight.isHidden(Self.mix(
                        from,
                        to,
                        (Double(step) + 0.5) / Double(steps)
                    ))
                    if visible, runStart == nil { runStart = step }
                    if !visible, let first = runStart {
                        // The run's ends are projected from the limb itself: seen in perspective, a fraction of
                        // the way along a limb is not the same fraction of the way along its picture.
                        let near = Double(first) / Double(steps), far = Double(step) / Double(steps)
                        let a = frame.camera.project(Self.mix(from, to, near), size: size)
                            ?? Self.mix(start, end, near)
                        let b = frame.camera.project(Self.mix(from, to, far), size: size)
                            ?? Self.mix(start, end, far)
                        limb(from: a, to: b, index: index)
                        runStart = nil
                    }
                }
            }
        }
        for pixels in people {
            for (name, pixel) in pixels.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                context.setFillColor(color(openPoseColors[name.rawValue]))
                context.fillEllipse(in: CGRect(
                    x: pixel.x - stick,
                    y: pixel.y - stick,
                    width: 2 * stick,
                    height: 2 * stick
                ))
            }
        }
    }

    private static func poseKeypoints(in frame: SceneFrame) -> [[Keypoint]] {
        frame.entities.flatMap { entity -> [[Keypoint]] in
            var groups = entity.formationPoses.compactMap { member in
                isLargeEnough(member.bounds, in: frame) ? member.keypoints : nil
            }
            if !entity.keypoints.isEmpty,
               entity.formationID == nil || isLargeEnough(entity.bounds, in: frame) {
                groups.append(entity.keypoints)
            }
            return groups
        }
    }

    private static func isLargeEnough(_ bounds: Box3, in frame: SceneFrame) -> Bool {
        let height = projectedBounds(bounds, camera: frame.camera, size: frame.canvas.pixelSize)?.height ?? 0
        return height >= formationPoseMinimumHeight
    }

    /// On white, one filled box per actor covering its projected bounds, in entity order. The colour is the label's,
    /// or else the palette's in actor order. Named members draw over the formation they currently occupy.
    @discardableResult static func drawLayout(_ frame: SceneFrame, in context: CGContext) -> Bool {
        var visible = false
        let size = frame.canvas.pixelSize
        context.setShouldAntialias(false)
        context.setFillColor(color((255, 255, 255)))
        context.fill(CGRect(x: 0, y: 0, width: size.width, height: size.height))
        let staged = StagingAnalysis.characters(in: frame)
        let actors = Array(frame.entities.filter(\.isActor).enumerated())
        let layers = actors.filter { $0.element.formationID == nil } + actors.filter { $0.element.formationID != nil }
        for (index, entity) in layers {
            guard let box = layoutRect(of: entity, staged: staged[index], camera: frame.camera, size: size)
            else { continue }
            if let label = entity.label {
                context.setFillColor(CGColor(
                    srgbRed: label.color.r,
                    green: label.color.g,
                    blue: label.color.b,
                    alpha: 1
                ))
            } else {
                context.setFillColor(color(layoutPalette[index % layoutPalette.count]))
            }
            context.fill(box)
            visible = true
        }
        return visible
    }

    /// An actor's layout box: its projected bounds, cut where a set piece or prop hides the rest of it. Nil when
    /// nothing of the actor shows.
    static func layoutRect(
        of entity: EntityFrame, staged: StagedCharacter, camera: CameraFrame, size: PixelSize
    ) -> CGRect? {
        guard entity.isFormation else {
            return staged.layoutRect(bounds: entity.bounds, camera: camera, size: size).map(cgRect)
        }
        guard let box = staged.box else { return nil }
        let width = Double(size.width), height = Double(size.height)
        return CGRect(x: box.x * width, y: box.y * height, width: box.width * width, height: box.height * height)
    }

    static func mix(_ a: Vec3, _ b: Vec3, _ t: Double) -> Vec3 {
        Vec3(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t)
    }

    static func mix(_ a: Point2, _ b: Point2, _ t: Double) -> Point2 {
        Point2(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }

    static func projectedBounds(_ box: Box3, camera: CameraFrame, size: PixelSize) -> CGRect? {
        box.projectedRect(camera: camera, size: size).map(cgRect)
    }

    private static func cgRect(_ rect: PlateFit.Rect) -> CGRect {
        CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    static func pose(_ frame: SceneFrame, into buffer: CVPixelBuffer) throws {
        try draw(into: buffer) { drawPose(frame, in: $0) }
    }

    static func layout(_ frame: SceneFrame, into buffer: CVPixelBuffer) throws -> Bool {
        var visible = false
        try draw(into: buffer) { visible = drawLayout(frame, in: $0) }
        return visible
    }

    /// Runs `draw` on a context over `buffer`'s pixels, with the origin at the top left and y down.
    static func draw(into buffer: CVPixelBuffer, _ draw: (CGContext) -> Void) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = context(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: CVPixelBufferGetWidth(buffer),
            height: CVPixelBufferGetHeight(buffer),
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer)
        ) else { throw ShotsMediaError("Shots couldn't draw into a frame buffer.") }
        draw(context)
    }

    /// An image of `size` made by `draw`, in the renderer's pixel format.
    static func image(size: PixelSize, _ draw: (CGContext) throws -> Void) throws -> CGImage {
        guard let context = context(data: nil, width: size.width, height: size.height, bytesPerRow: 0) else {
            throw ShotsMediaError("Shots couldn't draw a \(size.width) × \(size.height) image.")
        }
        try draw(context)
        guard let image = context.makeImage() else { throw ShotsMediaError("Shots couldn't finish a drawn image.") }
        return image
    }

    private static func context(
        data: UnsafeMutableRawPointer?,
        width: Int,
        height: Int,
        bytesPerRow: Int
    ) -> CGContext? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: data,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              )
        else { return nil }
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        return context
    }

    private static func color(_ rgb: (Int, Int, Int)) -> CGColor {
        CGColor(srgbRed: Double(rgb.0) / 255, green: Double(rgb.1) / 255, blue: Double(rgb.2) / 255, alpha: 1)
    }
}

/// Stills as external tools expect them: 8-bit RGB PNG in sRGB, with no alpha, exactly the image's size.
package enum StillWriter {
    package static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: image.width,
                  height: image.height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { throw ShotsMediaError("Shots couldn't prepare \(url.lastPathComponent).") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let rgb = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw ShotsMediaError("Shots couldn't write \(url.lastPathComponent).") }
        CGImageDestinationAddImage(destination, rgb, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ShotsMediaError("Shots couldn't finish writing \(url.lastPathComponent).")
        }
    }
}
