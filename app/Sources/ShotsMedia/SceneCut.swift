import AVFoundation
import Foundation

/// An edit resolved against local media once. All consumers use the same half-open ranges.
/// A source range is in the movie's presentation timebase, independent of the edit's in/out frame labels.
public struct SceneCut: Sendable {
    public struct Source: Sendable {
        public let url: URL
        public let span: CMTimeRange
        public let size: CGSize
        public let frameDuration: CMTime
        public let hasAudio: Bool

        public init(url: URL, span: CMTimeRange, size: CGSize, frameDuration: CMTime, hasAudio: Bool) {
            self.url = url
            self.span = span
            self.size = size
            self.frameDuration = frameDuration
            self.hasAudio = hasAudio
        }
    }

    public struct Placement: Identifiable, Sendable {
        public let id: UUID
        public var name: String
        public let source: Source?
        public var url: URL? {
            source?.url
        }

        public let range: CMTimeRange
        public var finishStatus: String?
        /// The finish asked for here that has no movie yet, so the cut plays the take without it.
        public var missingFinish: String?
        /// A level change for this placement alone, added to the gain of the whole movie.
        public var gainDB = 0.0
        /// The unprocessed take size used to quote another finish of this placement.
        public var originalSize: CGSize?
        public let issue: String?
        public let frameCount: Int
        public let inFrame: Int
        public let outFrameExclusive: Int
        /// Optional reversible framing crop applied inside this placement without altering the source take.
        public var crop: SceneCrop?
        /// The canvas the picture was framed for, when it isn't the cut's own. A film sets it to the scene's canvas.
        public var frame: CGSize?
        /// When each frame of the whole take starts, then when the last one ends. Empty when the movie wasn't measured.
        public var frameTimes: [CMTime] = []
        /// Length on the sequence frame grid. A coarse source clock can put a cut between two output frames.
        public fileprivate(set) var duration: CMTime
        public fileprivate(set) var offset = CMTime.zero

        public init(
            id: UUID,
            name: String,
            source: Source?,
            range: CMTimeRange,
            issue: String? = nil,
            frameCount: Int,
            inFrame: Int,
            outFrameExclusive: Int,
            crop: SceneCrop? = nil
        ) {
            self.id = id
            self.name = name
            self.source = source
            originalSize = source?.size
            self.range = range
            duration = range.duration
            self.issue = issue
            self.frameCount = frameCount
            self.inFrame = inFrame
            self.outFrameExclusive = outFrameExclusive
            self.crop = crop
        }
    }

    public let name: String
    public let size: CGSize
    public let frameDuration: CMTime
    /// Output cadence can increase after interpolation. Cut boundaries keep the editor's frame grid.
    let editFrameDuration: CMTime
    public let placements: [Placement]
    public let duration: CMTime

    public func withCanvas(_ size: CGSize) -> SceneCut {
        SceneCut(
            name: name,
            size: size,
            frameDuration: frameDuration,
            editFrameDuration: editFrameDuration,
            placements: placements
        )
    }

    public init(
        name: String,
        size: CGSize,
        frameDuration: CMTime,
        editFrameDuration: CMTime? = nil,
        placements: [Placement]
    ) {
        self.name = name
        self.size = size
        self.frameDuration = frameDuration
        let grid = editFrameDuration ?? frameDuration
        self.editFrameDuration = grid
        var cursor = CMTime.zero
        self.placements = placements.map { placement in
            var entry = placement
            entry.offset = cursor
            let frames = Self.editFrames(entry.range.duration, grid: grid)
            entry.duration = CMTimeMultiplyByFloat64(grid, multiplier: frames)
            cursor = CMTimeAdd(cursor, entry.duration)
            return entry
        }
        duration = cursor
    }

    /// Each placement is rounded to whole edit frames on its own.
    static func editFrames(_ duration: CMTime, grid: CMTime) -> Double {
        max(1, (duration.seconds / grid.seconds).rounded())
    }
}

public enum SceneCodec: String, CaseIterable, Sendable {
    case h264 = "H.264"
    case proRes = "ProRes 422"

    var fileExtension: String {
        self == .h264 ? "mp4" : "mov"
    }
}

public enum SceneExportMode: String, CaseIterable, Sendable {
    case movie = "One movie"
    case clips = "Each placement"
    case fcpxml = "Final Cut edit list"
}
