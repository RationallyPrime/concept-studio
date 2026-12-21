import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// A moment the director marked in Blockout, on the shot clock.
struct TakeCue: Codable, Hashable {
    enum Source: String, Codable { case arrival, departure, camera, line, guide }

    let frame: Int
    let label: String
    /// Absent on takes frozen before this was recorded.
    var source: Source?
    /// A line's whole text. The label shortens it.
    var line: String?
    /// Whether the guide sent with the take drew this person, or anyone for a camera mark.
    var drawn: Bool?
}

extension Shot {
    func cues(in scene: PrevisScene) -> [TakeCue] {
        cues(in: scene) { _, _ in nil }
    }

    /// Everything timed in this shot's blocking: arrivals, departures from a hold, camera marks, lines and guides.
    /// `drawn` says whether the guide being sent draws an actor, or anyone, at a frame.
    func cues(
        in scene: PrevisScene, drawn: (EntityID?, Int) throws -> Bool?
    ) rethrows -> [TakeCue] {
        let names = Dictionary(scene.entities.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        // Frame 0 is dropped below, so a time outside the shot lands there instead of overflowing `Int`.
        func frame(_ seconds: Double) -> Int {
            let exact = (seconds * Double(FrameGrid.fps)).rounded()
            return (0 ..< Double(frameCount)).contains(exact) ? Int(exact) : 0
        }
        var cues: [TakeCue] = []
        let tracks = scene.blocking.first { $0.id == blockingTakeID }?.tracks ?? []
        for track in tracks {
            let name = names[track.entityID] ?? "Actor"
            for mark in track.marks {
                let at = frame(mark.time)
                try cues.append(.init(
                    frame: at, label: "\(name) · \(mark.gait.rawValue)", source: .arrival,
                    drawn: drawn(track.entityID, at)
                ))
            }
            for leaving in track.departures where track.marks[leaving.mark].hold > 0 {
                let at = frame(leaving.time)
                try cues.append(.init(
                    frame: at, label: "\(name) · leaves mark \(leaving.mark + 1)", source: .departure,
                    drawn: drawn(track.entityID, at)
                ))
            }
        }
        for (index, mark) in camera.marks.enumerated() {
            let at = frame(mark.time)
            try cues.append(.init(
                frame: at, label: "Camera · mark \(index + 1)", source: .camera, drawn: drawn(nil, at)
            ))
        }
        for line in dialogue {
            let speaker = line.speakerID.flatMap { names[$0] } ?? "Voice"
            cues.append(.init(
                frame: line.startFrame, label: "\(speaker) · “\(line.text.prefix(24))”", source: .line, line: line.text
            ))
        }
        cues += guideFrames.map { .init(frame: $0, label: "Guide", source: .guide) }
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
        case edges
        /// Drawn again from the scene as it is now.
        case rebuilt(editedSince: Bool)

        var label: String {
            switch self {
            case .edges: "Edges from the chosen take"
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
        guard let input = take.controlInput else { return nil }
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
        return try await TakeRehearsal(
            source: input.role == RestyleSource.edgeRole ? .edges : .submitted(take.sentGuide ?? .pose),
            url: url, media: .measure(url),
            cues: Self.submittedCues(for: take, scene: scene, shot: shot)
        )
    }
}
