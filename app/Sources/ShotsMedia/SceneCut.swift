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
        public let name: String
        public let source: Source?
        public var url: URL? {
            source?.url
        }

        public let range: CMTimeRange
        public let issue: String?
        public let frameCount: Int
        public let inFrame: Int
        public let outFrameExclusive: Int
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
            outFrameExclusive: Int
        ) {
            self.id = id
            self.name = name
            self.source = source
            self.range = range
            duration = range.duration
            self.issue = issue
            self.frameCount = frameCount
            self.inFrame = inFrame
            self.outFrameExclusive = outFrameExclusive
        }
    }

    public let name: String
    public let size: CGSize
    public let frameDuration: CMTime
    public let placements: [Placement]
    public let duration: CMTime

    public func withCanvas(_ size: CGSize) -> SceneCut {
        SceneCut(name: name, size: size, frameDuration: frameDuration, placements: placements)
    }

    public init(name: String, size: CGSize, frameDuration: CMTime, placements: [Placement]) {
        self.name = name
        self.size = size
        self.frameDuration = frameDuration
        var cursor = CMTime.zero
        self.placements = placements.map { placement in
            var entry = placement
            entry.offset = cursor
            let frames = max(1, (entry.range.duration.seconds / frameDuration.seconds).rounded())
            entry.duration = CMTimeMultiplyByFloat64(frameDuration, multiplier: frames)
            cursor = CMTimeAdd(cursor, entry.duration)
            return entry
        }
        duration = cursor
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
