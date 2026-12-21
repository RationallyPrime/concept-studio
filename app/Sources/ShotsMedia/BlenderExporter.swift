import Foundation
import PrevisCore

/// Writes one blocked shot as a folder an animator can work from in Blender: a USD layer with the set, the
/// stand-ins and the camera, the shot's scratch audio, the plate behind a locked-off camera, and the script that
/// sets them up. The Shots document is only read.
@MainActor public struct BlenderExporter {
    static let script = "set-up-in-blender.py"
    static let audio = "guide-audio.m4a"
    static let backdrop = "backdrop.png"

    public let catalog: ContentCatalog

    public init(catalog: ContentCatalog) {
        self.catalog = catalog
    }

    /// The finished folder, inside the shot's own folder in `parent`.
    public func export(
        scene: PrevisScene, shotID: ShotID, options: ExportOptions, to parent: URL
    ) async throws -> URL {
        guard let shot = scene.shots.first(where: { $0.id == shotID }), shot.frameCount > 0 else {
            throw ShotsMediaError("Choose a shot to export it.")
        }
        let evaluator = try ShotEvaluator(scene: scene, shotID: shotID, catalog: catalog)
        guard let bundled = Bundle.module.url(
            forResource: "set-up-in-blender", withExtension: "py", subdirectory: "Resources/Blender"
        ) else { throw ShotsMediaError("ConceptStudio is missing its Blender setup script. Install the app again.") }

        let files = FileManager.default
        let staging = try FolderDestination(parent: parent).stagingDirectory()
        defer { try? files.removeItem(at: staging) }
        let slug = PackageNames.slug(shot.name)
        let details = Self.details(of: shot, in: scene)
        let frames = try await Task.detached(priority: .userInitiated) {
            let frames = (0 ..< shot.frameCount).map(evaluator.frame)
            try Data(ShotUSD.layer(details, frames: frames).utf8)
                .write(to: staging.appendingPathComponent(slug + ".usda"))
            return frames
        }.value
        try Task.checkCancellation()
        try files.copyItem(at: bundled, to: staging.appendingPathComponent(Self.script))
        _ = try await ScratchAudioMix.write(
            shots: [(shot, 0, shot.frameCount)], sourceDirectory: options.audioDirectory,
            to: staging.appendingPathComponent(Self.audio)
        )
        // One picture can only stand behind a camera that never moves.
        if let plate = frames[0].plate, frames.allSatisfy({ $0.camera == frames[0].camera }) {
            guard let plates = options.plateFolder else {
                throw ShotsMediaError("Open the project folder to export this shot’s plate.")
            }
            let picture = try await ShotCompositionGuide.background(
                for: frames[0], plate: plate, images: PlateImages(folder: plates),
                plates: scene.plates, sensor: shot.camera.sensor, size: shot.canvas.pixelSize
            )
            try StillWriter.writePNG(picture, to: staging.appendingPathComponent(Self.backdrop))
        }
        try Task.checkCancellation()

        let folder = parent.appendingPathComponent(slug, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = PackageNames.stamp(Date()) + "-blender"
        var target = folder.appendingPathComponent(stamp, isDirectory: true), number = 2
        while files.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(stamp)-\(number)", isDirectory: true)
            number += 1
        }
        try files.moveItem(at: staging, to: target)
        return target
    }

    static func details(of shot: Shot, in scene: PrevisScene) -> ShotUSD.Details {
        let names = Dictionary(scene.entities.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var cues = shot.dialogue.map { line in
            (line.startFrame, (line.speakerID.flatMap { names[$0] } ?? "Voice") + ": " + line.text)
        }
        // Where a move begins is on the first frame already, so only later marks are cues.
        func arrivals(_ who: String, _ times: [Double]) {
            for (index, time) in times.sorted().enumerated() where time > 0 {
                cues.append((Int((time * Double(FrameGrid.fps)).rounded()), "\(who), mark \(index + 1)"))
            }
        }
        let take = scene.blocking.first { $0.id == shot.blockingTakeID } ?? scene.blocking.first
        for track in take?.tracks ?? [] {
            arrivals(names[track.entityID] ?? "Stand-in", track.marks.map(\.time))
        }
        arrivals("Camera", shot.camera.marks.map(\.time))
        cues += shot.guideFrames.map { ($0, "Guide frame") }
        return ShotUSD.Details(
            id: shot.id, name: shot.name, width: shot.canvas.width, height: shot.canvas.height,
            fps: FrameGrid.fps, frames: shot.frameCount, sensor: shot.camera.sensor,
            cues: cues.filter { (0 ..< shot.frameCount).contains($0.0) }.sorted { $0.0 < $1.0 }
                .map { .init(frame: $0.0, name: $0.1) }
        )
    }
}
