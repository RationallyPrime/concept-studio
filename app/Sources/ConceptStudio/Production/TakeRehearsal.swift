import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// A moment the director marked in Blockout, on the shot clock.
struct TakeCue: Codable, Hashable {
    let frame: Int
    let label: String
}

extension Shot {
    /// Everything timed in this shot's blocking: arrivals, departures from a hold, camera marks, lines and guides.
    func cues(in scene: PrevisScene) -> [TakeCue] {
        let names = Dictionary(scene.entities.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        // Frame 0 is dropped below, so a time outside the shot lands there instead of overflowing `Int`.
        func frame(_ seconds: Double) -> Int {
            let exact = (seconds * Double(FrameGrid.fps)).rounded()
            return (0 ..< Double(frameCount)).contains(exact) ? Int(exact) : 0
        }
        var cues: [TakeCue] = []
        for track in scene.blocking.first(where: { $0.id == blockingTakeID })?.tracks ?? [] {
            let name = names[track.entityID] ?? "Actor"
            for mark in track.marks {
                cues.append(.init(frame: frame(mark.time), label: "\(name) · \(mark.gait.rawValue)"))
            }
            for leaving in track.departures where track.marks[leaving.mark].hold > 0 {
                cues.append(.init(frame: frame(leaving.time), label: "\(name) · leaves mark \(leaving.mark + 1)"))
            }
        }
        for (index, mark) in camera.marks.enumerated() {
            cues.append(.init(frame: frame(mark.time), label: "Camera · mark \(index + 1)"))
        }
        for line in dialogue {
            let speaker = line.speakerID.flatMap { names[$0] } ?? "Voice"
            cues.append(.init(frame: line.startFrame, label: "\(speaker) · “\(line.text.prefix(24))”"))
        }
        cues += guideFrames.map { .init(frame: $0, label: "Guide") }
        // The first frame is where everything starts, so a mark there times nothing.
        return Set(cues.filter { $0.frame > 0 && $0.frame < frameCount })
            .sorted { ($0.frame, $0.label) < ($1.frame, $1.label) }
    }
}

/// The blocking shown beside a take, and whether it is what the take was sent.
struct TakeRehearsal {
    enum Source: Equatable {
        /// The retained blocking guide, byte for byte the file in the take's receipt.
        case submitted(BlockingGuide)
        /// Drawn again from the scene as it is now.
        case rebuilt(editedSince: Bool)

        var label: String {
            switch self {
            case .submitted(.pose): "Pose guide sent with this take"
            case .submitted(.layout): "Layout boxes sent with this take"
            case .rebuilt(editedSince: false): "Rebuilt from the blocking. Not sent with this take"
            case .rebuilt(editedSince: true): "Rebuilt from today’s blocking, edited since this take"
            }
        }
    }

    let source: Source
    let url: URL
    let media: TakeMedia
    let cues: [TakeCue]
}

extension ProductionProject {
    /// The take that was rendered from the blocking. Repairs, refinements and new sets point back to it.
    static func rehearsedTake(for take: TakeRecord, among takes: [TakeRecord]) -> TakeRecord {
        var current = take, seen: Set<UUID> = [take.id]
        while ["repair", "refine", "recompose"].contains(current.origin),
              let parent = takes.first(where: { $0.id == current.parentTakeID }), seen.insert(parent.id).inserted {
            current = parent
        }
        return current
    }

    /// The cues this take was made from. Takes from before cues were saved use the scene only while it is unedited.
    static func submittedCues(for take: TakeRecord, scene: PrevisScene, shot: Shot) -> [TakeCue] {
        take.cues ?? (unedited(take, scene: scene) ? shot.cues(in: scene) : [])
    }

    /// A reveal take was rendered from its own variation of the staging, which the scene never held.
    private static func unedited(_ take: TakeRecord, scene: PrevisScene) -> Bool {
        take.sceneRevision == scene.revision && take.reveal == nil
    }

    func rehearsal(
        for take: TakeRecord, scene: PrevisScene, shot: Shot, temporary: URL
    ) async throws -> TakeRehearsal {
        if let submitted = try await submittedRehearsal(for: take, scene: scene, shot: shot) { return submitted }
        guard shot.hasBlocking(in: scene) else {
            throw StudioError.message("This take was sent no rehearsal, and the shot has no blocking to rebuild one.")
        }
        var bare = scene
        guard let index = bare.shots.firstIndex(where: { $0.id == shot.id }) else {
            throw StudioError.message("Choose a shot in this scene.")
        }
        bare.shots[index].prompt = nil
        bare.shots[index].dialogue = []
        bare.shots[index].scratchAudio = nil
        let package = try await ShotExporter(catalog: .bundled()).export(
            scene: bare, shotID: shot.id,
            options: ExportOptions(passes: [.clean], plateFolder: PlateImages.folder(inProject: directory)),
            to: FolderDestination(parent: temporary), progress: { _ in }
        )
        guard let file = package.manifest.files.first(where: { $0.role == .reference && $0.variant == .clean }) else {
            throw StudioError.message("The rehearsal could not be drawn.")
        }
        let url = package.url.appendingPathComponent(file.path)
        return try await TakeRehearsal(
            source: .rebuilt(editedSince: !Self.unedited(take, scene: scene)), url: url,
            media: .measure(url), cues: shot.cues(in: scene)
        )
    }

    /// nil when the take was sent no moving guide. A missing or altered file is refused, never replaced quietly.
    private func submittedRehearsal(
        for take: TakeRecord, scene: PrevisScene, shot: Shot
    ) async throws -> TakeRehearsal? {
        guard let input = take.inputs.first(where: { $0.slot == H3CockpitGraph.Branch.controlVideo.rawValue })
        else { return nil }
        guard let url = ReferenceAssetPaths.confinedURL(
            relativePath: input.retainedPath, in: directory, requireExisting: true
        ) else {
            throw StudioError
                .message("The blocking guide sent with this take is missing. Restore \(input.retainedPath).")
        }
        let digest = try await Task.detached { try RunArtifacts.sha256(of: url) }.value
        guard digest == input.digest else {
            throw StudioError.message("\(input.retainedPath) is no longer the blocking guide sent with this take.")
        }
        let guide: BlockingGuide = input.sourceID?.hasSuffix("/control/layout.mp4") == true ? .layout : .pose
        return try await TakeRehearsal(
            source: .submitted(guide), url: url, media: .measure(url),
            cues: Self.submittedCues(for: take, scene: scene, shot: shot)
        )
    }
}
