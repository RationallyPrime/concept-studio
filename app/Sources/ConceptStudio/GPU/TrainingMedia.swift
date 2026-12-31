import ConceptCore
import Foundation

/// What a training run looks at: still pictures, and clips of known or unknown length.
struct TrainingMedia: Codable, Equatable, Sendable {
    var pictures = 0
    /// The number of frames in each clip, or nil where nobody has counted them.
    var clipFrames: [Int?] = []

    /// A set that holds clips, when nothing else is known about it. The stop time then expects the slowest one.
    static func unknown(count: Int) -> TrainingMedia {
        TrainingMedia(clipFrames: Array(repeating: nil, count: max(1, count)))
    }

    var containsVideo: Bool {
        !clipFrames.isEmpty
    }

    var count: Int {
        pictures + clipFrames.count
    }
}

extension StudioProject {
    /// Clips cut in Studio have a recorded length. Others stay unknown until they are read.
    func trainingMedia(of images: [ProjectImage]) -> TrainingMedia {
        let clips = images.filter { Sources.isVideo(Sources.suffix(of: $0.id)) }
        return TrainingMedia(
            pictures: images.count - clips.count, clipFrames: clips.map { mediaState.selections[$0.id]?.frameCount }
        )
    }

    /// The same, with every readable clip's length.
    func measuredTrainingMedia(of images: [ProjectImage]) async -> TrainingMedia {
        var media = trainingMedia(of: images)
        let clips = images.filter { Sources.isVideo(Sources.suffix(of: $0.id)) }
        for (index, clip) in clips.enumerated() where media.clipFrames[index] == nil {
            guard let info = try? await MediaEditor.videoInfo(url: clip.url), info.fps > 0 else { continue }
            media.clipFrames[index] = max(1, Int((info.duration * info.fps).rounded()))
        }
        return media
    }
}

extension TrainingRun {
    var trainingMedia: TrainingMedia {
        media ?? (datasetContainsVideo ? .unknown(count: itemCount ?? 1) : TrainingMedia(pictures: itemCount ?? 1))
    }
}

@MainActor
extension GPUWorkspace {
    /// What the next run trains on: a repeated run's published set, or this project's.
    var nextTrainingMedia: TrainingMedia {
        if let run = publishedRepeatRun { return run.trainingMedia }
        guard trainingDatasetContainsVideo else { return TrainingMedia(pictures: datasetItemCount) }
        if let datasetMedia, datasetMedia.containsVideo { return datasetMedia }
        return .unknown(count: datasetItemCount)
    }
}

@MainActor
extension StudioSession {
    /// Reads the clips Studio did not cut itself, so the stop time shown before renting fits them.
    func measureTrainingClips() async {
        guard let project, gpu.datasetMedia?.clipFrames.contains(nil) == true else { return }
        let media = await project.measuredTrainingMedia(of: project.images)
        guard !Task.isCancelled, self.project?.directory == project.directory,
              gpu.datasetMedia == project.trainingMedia(of: project.images) else { return }
        gpu.datasetMedia = media
    }
}
