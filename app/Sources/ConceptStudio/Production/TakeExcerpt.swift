import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// The part of a take that a Cast & World source was cut from.
struct TakeExcerpt: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case still = "Still", movement = "Movement", sound = "Sound"

        var roles: [ReferenceAssetRole] {
            switch self {
            case .still: [.character, .outfit, .item, .location, .style]
            case .movement: [.motion, .video]
            case .sound: [.audio]
            }
        }
    }

    let kind: Kind
    let sceneID: SceneID
    let shotID: ShotID
    let takeID: UUID
    let movieSHA256: String
    /// Inclusive, on the 24 fps shot clock.
    let firstFrame: Int
    let lastFrame: Int
    /// Where the excerpt starts and ends in the take's movie.
    let startSeconds: Double
    let endSeconds: Double
    var audioTrack: Int?

    var rangeLabel: String {
        firstFrame == lastFrame ? "frame \(firstFrame)" : "frames \(firstFrame)–\(lastFrame)"
    }
}

/// A movement clip or sound kept with its asset. A movement clip never carries the take's sound.
struct ProductionClip: Codable, Equatable {
    var path: String
    let sha256: String
    let excerpt: TakeExcerpt

    func source(in project: URL) throws -> URL {
        guard let url = ReferenceAssetPaths.confinedURL(relativePath: path, in: project) else {
            throw StudioError
                .message(
                    "The clip saved from a take is missing. Save the same part from Take review again to restore it."
                )
        }
        return url
    }

    /// The clip for a build. A changed file is refused, so the pack is made from what was approved.
    func buildInput(in project: URL) throws -> ReferenceAssetBuildInput {
        let url = try source(in: project)
        guard try RunArtifacts.sha256(of: url) == sha256 else {
            throw StudioError
                .message(
                    "The clip saved from a take has changed. Save the same part from Take review again to restore it."
                )
        }
        return ReferenceAssetBuildInput(
            sampleID: url.lastPathComponent, fileURL: url, kind: excerpt.kind == .sound ? .audio : .video
        )
    }
}

extension ProductionProject {
    /// Cuts the chosen part out of a take's own movie into `folder`. The take is only read.
    func extract(
        _ kind: TakeExcerpt.Kind, from take: TakeRecord, sceneID: SceneID, frames: ClosedRange<Int>,
        audioTrack: Int = 0, into folder: URL
    ) async throws -> (file: URL, excerpt: TakeExcerpt) {
        guard let output = take.completedMovie, let media = output.media,
              let timing = TakeReviewTiming(media: media) else {
            throw StudioError.message("Choose a take with a finished movie.")
        }
        let movie = try reviewMovieURL(output, sceneID: sceneID, shotID: take.shotID, takeID: take.id)
        guard try await Task.detached(operation: { try RunArtifacts.sha256(of: movie) }).value == output.digest else {
            throw StudioError.message("This take’s movie has changed since delivery. Restore the original file.")
        }
        let timeline = try await MediaEditor.videoTimeline(url: movie)
        func index(_ frame: Int) -> Int? {
            timing.presentationTime(at: frame).flatMap { timing.timeline.times.firstIndex(of: $0) }
        }
        guard timeline.times.count == media.frameCount,
              let first = index(frames.lowerBound), let last = index(frames.upperBound) else {
            throw StudioError.message("Choose frames inside this take.")
        }
        let start = timeline.times[first]
        let end = last + 1 < timeline.times.count ? timeline.times[last + 1] : timeline.end
        let range = CMTimeRange(start: start, end: end)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file: URL
        switch kind {
        case .still:
            file = folder.appendingPathComponent("\(UUID().uuidString).png")
            let image = try await MediaEditor.frame(url: movie, at: start, pixels: 0).image
            try MediaEditor.png(image).write(to: file, options: .atomic)
        case .movement:
            file = folder.appendingPathComponent("\(UUID().uuidString).mp4")
            try await TakeExcerptWriter.movement(movie, range: range, frames: last - first + 1, to: file)
        case .sound:
            file = folder.appendingPathComponent("\(UUID().uuidString).wav")
            try await TakeExcerptWriter.sound(movie, track: audioTrack, range: range, to: file)
        }
        return (file, TakeExcerpt(
            kind: kind, sceneID: sceneID, shotID: take.shotID, takeID: take.id, movieSHA256: output.digest,
            firstFrame: frames.lowerBound, lastFrame: frames.upperBound,
            startSeconds: start.seconds, endSeconds: end.seconds, audioTrack: kind == .sound ? audioTrack : nil
        ))
    }

    /// The asset already made from exactly this part of this take for this role.
    func asset(from excerpt: TakeExcerpt, role: ReferenceAssetRole) -> ProductionAsset? {
        assets.first { asset in
            asset.role == role
                && (asset.clip?.excerpt == excerpt || asset.pictures.contains { $0.excerpt == excerpt })
        }
    }

    /// Adds a new asset holding the excerpt, or puts back the file an earlier one lost. Nothing is built, uploaded or
    /// assigned to a shot.
    @discardableResult
    mutating func saveExcerpt(
        _ file: URL, _ excerpt: TakeExcerpt, name: String, role: ReferenceAssetRole, description: String = ""
    ) throws -> ProductionAsset {
        guard excerpt.kind.roles.contains(role) else { throw StudioError.message("Choose a role for this source.") }
        if let existing = asset(from: excerpt, role: role) {
            if let restored = try restore(file, excerpt, in: existing) { return restored }
            throw StudioError.message("\(existing.name) in Cast & World already holds this part of the take.")
        }
        var asset = newAsset(name: name, role: role)
        asset.description = description
        var written: [URL] = []
        do {
            if excerpt.kind == .still {
                var picture = try copyPicture(
                    file, cut: nil, name: "\(name).png", assetID: asset.id, written: &written
                )
                picture.excerpt = excerpt
                asset.pictures = [picture]
            } else {
                asset.clip = try copyClip(
                    file, excerpt, sha256: RunArtifacts.sha256(of: file), assetID: asset.id, written: &written
                )
            }
            try storeAsset(asset)
            return asset
        } catch {
            for url in written {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    /// Nil when the asset still has its file. Its name, role, description and picture id stay as they are.
    private mutating func restore(
        _ file: URL, _ excerpt: TakeExcerpt, in asset: ProductionAsset
    ) throws -> ProductionAsset? {
        var asset = asset
        if let clip = asset.clip {
            guard (try? clip.buildInput(in: directory)) == nil else { return nil }
            var written: [URL] = []
            asset.clip = try copyClip(
                file, excerpt, sha256: RunArtifacts.sha256(of: file), assetID: asset.id, written: &written
            )
        } else if let picture = asset.pictures.first(where: { $0.excerpt == excerpt }) {
            guard (try? picture.source(in: directory, useCut: false)) == nil else { return nil }
            guard let target = ReferenceAssetCatalog.safeRelativeURL(picture.original, base: directory) else {
                throw StudioError.message("The picture folder must be inside this production.")
            }
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: file, to: target)
        }
        try storeAsset(asset)
        return asset
    }

    func copyClip(
        _ file: URL, _ excerpt: TakeExcerpt, sha256: String, assetID: UUID, written: inout [URL]
    ) throws -> ProductionClip {
        let path = "Cast & World/\(assetID.uuidString)/clips/\(UUID().uuidString).\(file.pathExtension)"
        guard let target = ReferenceAssetCatalog.safeRelativeURL(path, base: directory) else {
            throw StudioError.message("The clip folder must be inside this production.")
        }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        written.append(target)
        try FileManager.default.copyItem(at: file, to: target)
        guard try RunArtifacts.sha256(of: target) == sha256 else {
            throw StudioError.message("The clip changed while it was being saved. Try again.")
        }
        return ProductionClip(path: path, sha256: sha256, excerpt: excerpt)
    }
}

enum TakeExcerptWriter {
    /// The picture track alone, so a movement source cannot bring the soundtrack with it.
    static func movement(_ movie: URL, range: CMTimeRange, frames: Int, to file: URL) async throws {
        // A track stops loading once its asset is released, so hold the movie for the whole export.
        let asset = AVURLAsset(url: movie)
        defer { withExtendedLifetime(asset) {} }
        let composition = AVMutableComposition()
        guard let source = try await asset.loadTracks(withMediaType: .video).first,
              let track = composition.addMutableTrack(
                  withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
              ) else { throw StudioError.message("This take has no readable picture.") }
        try track.insertTimeRange(range, of: source, at: .zero)
        track.preferredTransform = try await source.load(.preferredTransform)
        guard let export = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetHighestQuality
        ) else { throw StudioError.message("The movement clip could not be prepared.") }
        // Without a video composition the original samples are copied, which hides the frames between the previous
        // keyframe and the chosen start inside the file. Re-encoding leaves only the chosen frames.
        let picture = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: composition)
        picture.sourceTrackIDForFrameTiming = track.trackID
        export.videoComposition = picture
        do {
            try await export.export(to: file, as: .mp4)
            try Task.checkCancellation()
            guard try await MediaEditor.videoTimeline(url: file).times.count == frames else {
                throw StudioError
                    .message("The movement clip did not keep the \(frames) chosen frames. Nothing was saved.")
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// The exact samples under the chosen frames, uncompressed.
    static func sound(_ movie: URL, track index: Int, range: CMTimeRange, to file: URL) async throws {
        // The read waits on CoreMedia, so it must not hold one of the few threads all other tasks share.
        try await withTaskExecutorPreference(SceneReadExecutor.shared) {
            try await readSound(movie, track: index, range: range, to: file)
        }
    }

    private static func readSound(
        _ movie: URL, track index: Int, range: CMTimeRange, to file: URL
    ) async throws {
        let asset = AVURLAsset(url: movie)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.indices.contains(index) else { throw StudioError.message("This take has no sound to save.") }
        guard let format = try await tracks[index].load(.formatDescriptions).first?.audioStreamBasicDescription,
              format.mSampleRate > 0, format.mChannelsPerFrame > 0,
              let pcm = AVAudioFormat(
                  commonFormat: .pcmFormatInt16, sampleRate: format.mSampleRate,
                  channels: format.mChannelsPerFrame, interleaved: true
              ) else { throw StudioError.message("This take’s sound could not be read.") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: tracks[index], outputSettings: pcm.settings)
        reader.timeRange = range
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? StudioError.message("This take’s sound could not be read.")
        }
        var samples = Data()
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try samples.append(buffer.dataBuffer?.dataBytes() ?? Data())
        }
        guard reader.status == .completed else {
            throw reader.error ?? StudioError.message("This take’s sound could not be read.")
        }
        let width = Int(pcm.streamDescription.pointee.mBytesPerFrame)
        let wanted = Int((range.duration.seconds * format.mSampleRate).rounded())
        let count = min(samples.count / width, wanted)
        // Generated sound can stop up to two frames before the picture does. More than that is a gap.
        guard count > 0, Double(wanted - count) <= format.mSampleRate * 2 / Double(FrameGrid.fps) else {
            throw StudioError.message("The sound ends before the chosen frames do. Choose an earlier range.")
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(count)),
              let target = buffer.int16ChannelData else {
            throw StudioError.message("The sound could not be prepared.")
        }
        buffer.frameLength = AVAudioFrameCount(count)
        samples.withUnsafeBytes { bytes in
            UnsafeMutableRawBufferPointer(start: target[0], count: count * width)
                .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[0 ..< count * width]))
        }
        let writer = try AVAudioFile(
            forWriting: file, settings: pcm.settings, commonFormat: .pcmFormatInt16, interleaved: true
        )
        try writer.write(from: buffer)
    }
}
