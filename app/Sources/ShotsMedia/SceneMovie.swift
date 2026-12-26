import AVFoundation

/// The same composition drives the Scene viewer, the loudness meter and both movie exports.
public enum SceneMovie {
    /// An exact clock for NTSC frames and 48 kHz samples.
    static let clockScale: CMTimeScale = 240_000

    struct Timeline {
        let asset = AVMutableComposition()
        let picture = AVMutableVideoComposition()
    }

    public static func composition(_ cut: SceneCut) async throws -> AVMutableComposition {
        try await timeline(cut).asset
    }

    @MainActor public static func playerItem(_ cut: SceneCut) async throws -> AVPlayerItem {
        let timeline = try await timeline(cut)
        let item = AVPlayerItem(asset: timeline.asset)
        item.videoComposition = timeline.picture
        return item
    }

    /// `soundFolder` holds converted copies of sound that is not at the export rate. It has to outlive the timeline.
    static func timeline(_ cut: SceneCut, soundFolder: URL? = nil) async throws -> Timeline {
        let timeline = Timeline()
        var prepared: [URL: [SceneSound.Source]] = [:]
        defer { withExtendedLifetime(prepared) {} }
        let video = try track(.video, in: timeline.asset)
        var audioTracks: [AVMutableCompositionTrack] = []
        var instructions: [AVMutableVideoCompositionInstruction] = []
        for placement in cut.placements {
            try Task.checkCancellation()
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: placement.offset, duration: placement.duration)
            instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
            instruction.layerInstructions = []
            instructions.append(instruction)
            guard let url = placement.url else {
                try await holdStoryboard(in: video, for: instruction.timeRange)
                continue
            }
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let source = try await asset.loadTracks(withMediaType: .video).first else {
                throw ShotsMediaError("\(placement.name) has no readable video in \(url.lastPathComponent).")
            }
            try video.insertTimeRange(placement.range, of: source, at: placement.offset)
            if placement.duration != placement.range.duration {
                video.scaleTimeRange(
                    CMTimeRange(start: placement.offset, duration: placement.range.duration),
                    toDuration: placement.duration
                )
            }
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: video)
            let frame = placement.frame ?? cut.size
            let framed = try await fit(source, into: frame, crop: placement.crop)
            layer.setTransform(
                framed.concatenating(fit(CGRect(origin: .zero, size: frame), into: cut.size)), at: placement.offset
            )
            // A crop fills its frame and runs over the edges. They must not show beside it on a wider canvas.
            if placement.frame != nil {
                layer.setCropRectangle(
                    CGRect(origin: .zero, size: frame).applying(framed.inverted()), at: placement.offset
                )
            }
            instruction.layerInstructions = [layer]
            for (index, audio) in try await asset.loadTracks(withMediaType: .audio).enumerated() {
                var sound: SceneSound.Source?
                if let soundFolder {
                    if prepared[url]?.indices.contains(index) != true {
                        try await prepared[url, default: []]
                            .append(SceneSound.prepare(audio, of: asset, in: soundFolder))
                    }
                    sound = prepared[url]?[index]
                }
                let span = try await audio.load(.timeRange).intersection(placement.range)
                guard span.isValid, !span.isEmpty else { continue }
                while audioTracks.count <= index {
                    try audioTracks.append(track(.audio, in: timeline.asset))
                }
                let target = instruction.timeRange
                // CoreMedia maps through a nanosecond clock. Preserve exact edit boundaries at a cut.
                let start = span.start == placement.range.start ? target.start :
                    CMTimeMapTimeFromRangeToRange(span.start, fromRange: placement.range, toRange: target)
                let end = span.end == placement.range.end ? target.end :
                    CMTimeMapTimeFromRangeToRange(span.end, fromRange: placement.range, toRange: target)
                let length = end - start
                let source = sound?.movedFrom.map { CMTimeRange(start: span.start - $0, duration: span.duration) }
                try audioTracks[index].insertTimeRange(source ?? span, of: sound?.track ?? audio, at: start)
                if length != span.duration {
                    audioTracks[index].scaleTimeRange(
                        CMTimeRange(start: start, duration: span.duration),
                        toDuration: length
                    )
                }
            }
        }
        timeline.picture.frameDuration = cut.frameDuration
        timeline.picture.renderSize = cut.size
        timeline.picture.instructions = instructions
        return timeline
    }

    /// AVFoundation discards trailing empty edits. Hold one black frame to give the storyboard
    /// (including a wholly unshot scene) a real, seekable interval at the end of the player item.
    private static func holdStoryboard(in video: AVMutableCompositionTrack, for range: CMTimeRange) async throws {
        guard let url = Bundle.module.url(forResource: "scene-gap", withExtension: "mov", subdirectory: "Resources")
        else { throw ShotsMediaError("The storyboard viewing frame is missing from the app.") }
        let asset = AVURLAsset(url: url)
        guard let frame = try await asset.loadTracks(withMediaType: .video).first else {
            throw ShotsMediaError("The storyboard viewing frame is unreadable.")
        }
        let span = try await frame.load(.timeRange)
        try video.insertTimeRange(span, of: frame, at: range.start)
        video.scaleTimeRange(CMTimeRange(start: range.start, duration: span.duration), toDuration: range.duration)
    }

    private static func track(_ type: AVMediaType, in asset: AVMutableComposition) throws -> AVMutableCompositionTrack {
        guard let track = asset.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ShotsMediaError("Couldn't create a \(type.rawValue) track for the scene.") }
        // A default 600-tick movie clock rounds NTSC and 48 kHz audio boundaries independently.
        track.naturalTimeScale = clockScale
        return track
    }

    private static func fit(
        _ track: AVAssetTrack,
        into canvas: CGSize,
        crop: SceneCrop? = nil
    ) async throws -> CGAffineTransform {
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let oriented = CGRect(origin: .zero, size: size).applying(transform)
        guard oriented.width > 0, oriented.height > 0 else {
            throw ShotsMediaError("A placement has no readable frame dimensions.")
        }
        if let crop, crop.isValid, !crop.isIdentity {
            let cropWidth = crop.width * oriented.width
            let cropHeight = crop.height * oriented.height
            let cropCenterX = oriented.minX + (crop.x + crop.width / 2) * oriented.width
            let cropCenterY = oriented.minY + (crop.y + crop.height / 2) * oriented.height
            let scale = max(canvas.width / cropWidth, canvas.height / cropHeight)
            return transform
                .concatenating(CGAffineTransform(translationX: -cropCenterX, y: -cropCenterY))
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: canvas.width / 2, y: canvas.height / 2))
        }
        return transform.concatenating(fit(oriented, into: canvas))
    }

    /// Centres the whole of `picture` on the canvas.
    private static func fit(_ picture: CGRect, into canvas: CGSize) -> CGAffineTransform {
        let scale = min(canvas.width / picture.width, canvas.height / picture.height)
        return CGAffineTransform(translationX: -picture.minX, y: -picture.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(
                translationX: (canvas.width - picture.width * scale) / 2,
                y: (canvas.height - picture.height * scale) / 2
            ))
    }
}
