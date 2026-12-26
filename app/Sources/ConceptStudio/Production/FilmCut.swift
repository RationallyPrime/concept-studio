import AVFoundation
import Foundation
import PrevisCore
import ShotsMedia

/// Every scene's saved cut, one after another in story order.
struct FilmCut {
    struct Section: Identifiable {
        let number: Int
        let scene: PrevisScene
        let edit: SceneEdit
        let cut: SceneCut
        /// Where the scene begins in the film.
        fileprivate(set) var start = CMTime.zero
        /// The scene has another shape than the film, so it plays with black bars.
        fileprivate(set) var barred = false

        var id: SceneID {
            scene.id
        }
    }

    struct LeftOut: Identifiable, Equatable {
        let id: SceneID
        let name: String
        let reason: String
    }

    let cut: SceneCut
    let sections: [Section]
    let leftOut: [LeftOut]

    func section(at time: CMTime) -> Section? {
        sections.last { $0.start <= time }
    }

    /// Placements that have no movie to play, named with their scene.
    var missing: [String] {
        cut.placements.compactMap { item in item.issue.map { "\(item.name): \($0)" } }
    }

    /// The picture shape most of the running time has, at the largest size any scene of that shape has.
    fileprivate static func canvas(of cuts: [SceneCut]) -> CGSize {
        func shape(_ size: CGSize) -> Double {
            size.height > 0 ? (size.width / size.height * 100).rounded() : 0
        }
        var seconds: [Double: Double] = [:]
        for cut in cuts {
            seconds[shape(cut.size), default: 0] += cut.duration.seconds
        }
        // The earliest scene settles a tie.
        guard let first = cuts.first else { return .zero }
        let main = cuts.map { shape($0.size) }.reduce(shape(first.size)) { best, next in
            (seconds[next] ?? 0) > (seconds[best] ?? 0) ? next : best
        }
        return cuts.map(\.size).filter { shape($0) == main }.max { $0.width < $1.width } ?? first.size
    }
}

extension ProductionProject {
    func resolveFilm() async throws -> FilmCut {
        var sections: [FilmCut.Section] = []
        var leftOut: [FilmCut.LeftOut] = []
        for (index, scene) in scenes.enumerated() {
            let edit = try edit(for: scene.id)
            guard !edit.placements.isEmpty else {
                leftOut.append(.init(id: scene.id, name: scene.name, reason: "Nothing in its cut yet."))
                continue
            }
            try await sections.append(.init(
                number: index + 1, scene: scene, edit: edit, cut: resolveCut(scene: scene, edit: edit)
            ))
        }
        leftOut += brokenScenes.map { .init(id: $0.id, name: $0.id, reason: $0.reason) }
        let size = FilmCut.canvas(of: sections.map(\.cut))
        var start = CMTime.zero
        for index in sections.indices {
            let own = sections[index].cut.size
            let scale = min(size.width / own.width, size.height / own.height)
            sections[index].barred = max(size.width - own.width * scale, size.height - own.height * scale)
                > size.width * 0.01
            sections[index].start = start
            start = CMTimeAdd(start, sections[index].cut.duration)
        }
        let cut = SceneCut(
            name: name, size: size,
            frameDuration: sections.map(\.cut.frameDuration).min() ?? TakeReviewTiming.shotTime(1),
            editFrameDuration: TakeReviewTiming.shotTime(1),
            placements: sections.flatMap { section in
                section.cut.placements.map { item in
                    var item = item
                    item.name = section.scene.name + " · " + item.name
                    // A crop fills the scene's own frame. The film then shows that frame whole.
                    if section.cut.size != size { item.frame = section.cut.size }
                    return item
                }
            }
        )
        return FilmCut(cut: cut, sections: sections, leftOut: leftOut)
    }

    /// Writes the whole film as one movie. Each scene keeps the loudness saved with it, then `target` levels the
    /// result. Every scene also gets the lineage receipt it would get on its own.
    func export(
        _ film: FilmCut, codec: SceneCodec, target: LoudnessTarget = .noChange, subtitles: Bool, to folder: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        try SceneExport.validate(film.cut, mode: .movie, allowGaps: false)
        var gains: [Double] = []
        for section in film.sections {
            let saved = section.edit.loudness ?? .noChange
            let gain = saved == .noChange ? 0 : try await SceneLoudness.measure(section.cut, target: saved).gainDB
            gains += Array(repeating: gain, count: section.cut.placements.count)
        }
        let levelled = SceneCut(
            name: film.cut.name, size: film.cut.size, frameDuration: film.cut.frameDuration,
            editFrameDuration: TakeReviewTiming.shotTime(1),
            placements: zip(film.cut.placements, gains).map { item, gain in
                var item = item
                item.gainDB = gain
                return item
            }
        )
        let gain = target == .noChange ? 0 : try await SceneLoudness.measure(levelled, target: target).gainDB
        let output = try await SceneExport.write(
            levelled, mode: .movie, codec: codec, gainDB: gain, allowGaps: false,
            lines: subtitles ? spokenLines(in: film) : [:], to: folder, progress: progress
        )
        for section in film.sections {
            let report = deliveryProvenance(
                scene: section.scene, edit: section.edit, cut: section.cut, exportMode: .movie, exportCodec: codec
            )
            _ = try? saveLocalDeliveryProvenanceReceipt(
                report, sceneID: section.id, exportedStem: output.deletingPathExtension().lastPathComponent
            )
        }
        return output
    }

    func spokenLines(in film: FilmCut) throws -> [UUID: [SceneSubtitles.Line]] {
        try film.sections.reduce(into: [:]) { lines, section in
            try lines.merge(spokenLines(in: section.scene, edit: section.edit).lines) { first, _ in first }
        }
    }
}
