import ConceptCore
import CoreMedia
import Foundation
import PrevisCore
import ShotsMedia

/// The facts about a whole cut: what each placement looks like, and what the film says about its shots.
@MainActor struct CutFacts {
    /// A request holds about 20 MB. Five minutes of sound leave room for the pictures.
    private static let longestSound = 300.0

    let film: FilmFacts
    let scene: SceneID
    let cut: SceneCut
    /// The shot of each placement, in the cut's order.
    let shots: [ShotID]

    func read(_ kind: ModelFact.Kind) async throws -> [ModelFact] {
        switch kind {
        case .script: try eachShot(film.script)
        case .rejections: try eachShot(film.rejections)
        case .takeFrames: try await frames()
        case .cutSound: try await sound()
        default: []
        }
    }

    /// A shot that plays twice is told about once.
    private func eachShot(_ read: (FactPlace) throws -> [ModelFact]) throws -> [ModelFact] {
        var seen = Set<ShotID>()
        return try zip(cut.placements, shots).filter { seen.insert($0.1).inserted }.flatMap { placement, shot in
            try read(FactPlace(scene: scene, shot: shot)).map {
                ModelFact($0.kind, name: $0.name, source: "\(placement.name). \($0.source)", content: $0.content)
            }
        }
    }

    /// Every first and last frame comes before any middle one. In a long cut the pictures at the joins matter most.
    private func frames() async throws -> [ModelFact] {
        var facts: [ModelFact] = []
        for moment in Moment.allCases {
            for (index, placement) in cut.placements.enumerated() {
                guard let url = placement.url, let frame = moment.frame(of: placement) else { continue }
                let content: UserContent
                do {
                    let time = placement.time(showing: frame)
                    // A crop leaves less of the picture, so it starts from a larger one.
                    let zoom = placement.crop.map { $0.isValid ? $0.zoomFactor : 1 } ?? 1
                    let image = try await MediaEditor.frame(url: url, at: time, pixels: Int(512 * zoom)).image
                    content = try .image(
                        data: TakeStills.jpeg(placement.framed(image, in: cut)), mediaType: "image/jpeg"
                    )
                } catch {
                    // One damaged movie doesn't take the other pictures with it.
                    try Task.checkCancellation()
                    content = .text("This picture could not be read.")
                }
                facts.append(ModelFact(
                    .takeFrames, name: "Placement \(index), \(moment.rawValue) frame",
                    source: "\(placement.name), source frame \(frame)", content: content
                ))
            }
        }
        return facts
    }

    private func sound() async throws -> [ModelFact] {
        guard cut.duration.seconds <= Self.longestSound else {
            throw StudioError.message("A cut longer than five minutes has too much sound to send at once.")
        }
        guard let pcm = try await SceneSoundtrack.mono(cut) else { return [] }
        return [ModelFact(
            .cutSound, name: "Sound of the cut", source: "The whole cut from its first frame, as it plays",
            content: .audio(
                data: VoiceWAV.encodePCM16Mono(pcm, sampleRate: SceneSoundtrack.rate), mediaType: "audio/wav"
            )
        )]
    }

    private enum Moment: String, CaseIterable {
        case first, last, middle

        /// Nil when a shorter placement already showed it.
        func frame(of placement: SceneCut.Placement) -> Int? {
            let first = placement.inFrame, last = placement.outFrameExclusive - 1
            switch self {
            case .first: return first
            case .last: return last > first ? last : nil
            case .middle: return last > first + 1 ? (first + last) / 2 : nil
            }
        }
    }
}

private extension SceneCut.Placement {
    /// Where the movie this placement plays shows a source frame. A collected finish is a movie of its own that starts
    /// at zero and can have another frame rate, so the take's own times are wrong there.
    func time(showing frame: Int) -> CMTime {
        func moment(_ frame: Int) -> Double {
            frameTimes.indices.contains(outFrameExclusive) ? frameTimes[frame].seconds : Double(frame)
        }
        let start = moment(inFrame), length = moment(outFrameExclusive) - start
        guard frame > inFrame, length > 0 else { return range.start }
        // A millisecond in, so a time the container rounded up doesn't show the frame before.
        return range.start + CMTime(
            seconds: range.duration.seconds * (moment(frame) - start) / length + 0.001, preferredTimescale: 240_000
        )
    }
}
