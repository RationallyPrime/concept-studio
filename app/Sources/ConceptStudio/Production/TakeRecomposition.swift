import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// An approved performance placed over another set on the Mac. The performance is never rendered again.
struct TakeRecomposition: Codable, Equatable {
    /// Which side of the approved mask stays from the take.
    enum Kept: String, Codable, CaseIterable {
        case rest, marked

        var title: String {
            self == .rest ? "Everything outside the mask" : "What the mask covers"
        }

        func coverage(_ mask: Data) -> Data {
            self == .marked ? mask : Data(mask.map { 255 - $0 })
        }
    }

    let kept: Kept
    let sourceDigest: String
    let maskDigest: String
    let setName: String
    let setDigest: String

    static let changedSet = "The set has changed since you previewed it. Choose it again to see what will be used."
    static let needsWholeMask = "Mark this take from its first frame to its last, "
        + "then use Track a mask to approve every frame."
}

extension ProductionProject {
    /// The approved mask, when it covers the whole of this exact movie.
    func wholeMask(for take: TakeRecord, sceneID: String) throws -> RepairMask {
        guard let output = take.completedMovie, let media = output.media, TakeRepair.onShotGrid(media) else {
            throw StudioError.message("Choose a delivered 24 fps take.")
        }
        guard let mask = try repairMask(for: take, sceneID: sceneID), mask.sourceDigest == output.digest,
              mask.approval?.frames == 0 ..< media.frameCount else {
            throw StudioError.message(TakeRecomposition.needsWholeMask)
        }
        return mask
    }

    /// A still holds for the whole take. A movie has to keep pace with it, so it is never stretched or repeated.
    func backdrop(_ set: URL, for media: TakeMedia) async throws -> PerformanceComposite.Backdrop {
        if let image = await Task.detached(operation: { PhotoThumbnails.decode(set, maxPixels: 8192) }).value {
            return .still(image)
        }
        guard let moving = try? await TakeMedia.measure(set) else {
            throw StudioError.message("Choose a picture or a movie for the new set.")
        }
        guard TakeRepair.onShotGrid(moving), moving.frameCount >= media.frameCount else {
            let seconds = moving.durationSeconds.formatted(.number.precision(.fractionLength(1)))
            throw StudioError.message(
                "The new set needs at least \(media.frameCount) frames at 24 fps. This movie has "
                    + "\(moving.frameCount) frames over \(seconds) s."
            )
        }
        let shape = Double(media.width) / Double(media.height), other = Double(moving.width) / Double(moving.height)
        guard abs(other / shape - 1) < 0.01 else {
            throw StudioError.message(
                "The new set is \(moving.width) × \(moving.height) and the take is \(media.width) × "
                    + "\(media.height). Choose a movie with the same shape."
            )
        }
        _ = try await PerformanceComposite.curve(of: set)
        return .movie(set)
    }

    /// One frame to check before making the take. It uses the same mixing as the movie.
    func recomposedFrame(
        _ frame: Int, of take: TakeRecord, sceneID: String, mask: RepairMask, kept: TakeRecomposition.Kept,
        over backdrop: PerformanceComposite.Backdrop
    ) async throws -> CGImage? {
        guard let output = take.completedMovie, let media = output.media,
              let pixels = try repairMaskPixels(mask, at: frame, for: take, sceneID: sceneID) else { return nil }
        let movie = try reviewMovieURL(output, sceneID: sceneID, shotID: take.shotID, takeID: take.id)
        let curve = try await PerformanceComposite.curve(of: movie)
        let picture = try await MediaEditor.frame(url: movie, at: media.time(ofSourceFrame: frame), pixels: 0).image
        let width = media.width, height = media.height
        let set: Data
        switch backdrop {
        case let .still(image):
            set = try PerformanceComposite.pixels(of: image, width: width, height: height, curve: curve)
        case let .movie(url):
            let time = try await TakeMedia.measure(url).time(ofSourceFrame: frame)
            let below = try await MediaEditor.frame(url: url, at: time, pixels: 0).image
            set = try await PerformanceComposite.rewritten(
                PerformanceComposite.pixels(ofFrame: below, width: width, height: height),
                from: PerformanceComposite.curve(of: url), to: curve
            )
        }
        return try await Task.detached {
            let mixed = try PerformanceComposite.blend(
                PerformanceComposite.pixels(ofFrame: picture, width: width, height: height), over: set,
                coverage: kept.coverage(pixels), curve: curve
            )
            return PerformanceComposite.image(mixed, width: width, height: height, curve: curve)
        }.value
    }

    static func digest(_ file: URL) async throws -> String {
        try await Task.detached { try RunArtifacts.sha256(of: file) }.value
    }

    /// Makes a new take from the set with this digest, the one that was previewed. The take it came from, its mask and
    /// the edit stay as they are.
    @MainActor func recompose(
        takeID: UUID, sceneID: String, shotID: String, over set: URL, digest: String,
        kept: TakeRecomposition.Kept,
        progress: ((Int) -> Void)? = nil
    ) async throws -> TakeRecord {
        try requireWritableScene(sceneID)
        let parent = try take(sceneID: sceneID, shotID: shotID, id: takeID)
        let mask = try wholeMask(for: parent, sceneID: sceneID)
        guard let output = parent.completedMovie, let media = output.media, let approval = mask.approval else {
            throw StudioError.message(TakeRecomposition.needsWholeMask)
        }
        let access = set.startAccessingSecurityScopedResource()
        defer { if access { set.stopAccessingSecurityScopedResource() } }
        guard try await Self.digest(set) == digest else { throw StudioError.message(TakeRecomposition.changedSet) }
        // Work from the kept copies, so the files the receipt names are the ones in the picture.
        let setInput = try retainTakeInput(set, role: "set", slot: "New set", sourceID: nil, socket: nil)
        guard setInput.digest == digest else { throw StudioError.message(TakeRecomposition.changedSet) }
        let maskInput = try await retainMovingMask(approval, for: parent, sceneID: sceneID)
        let retained = directory.appendingPathComponent(setInput.retainedPath)
        let movie = try reviewMovieURL(output, sceneID: sceneID, shotID: shotID, takeID: takeID)
        let recomposition = TakeRecomposition(
            kept: kept, sourceDigest: output.digest, maskDigest: approval.digest,
            setName: set.deletingPathExtension().lastPathComponent, setDigest: setInput.digest
        )
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("new-set-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("movie.mov")
        try await PerformanceComposite.write(
            movie, over: backdrop(retained, for: media), width: media.width, height: media.height,
            frameCount: media.frameCount, to: file, progress: progress
        ) { frame in
            guard let pixels = try repairMaskPixels(mask, at: frame, for: parent, sceneID: sceneID) else {
                throw StudioError.message("The mask is incomplete at frame \(frame).")
            }
            return kept.coverage(pixels)
        }
        let made = try await TakeMedia.measure(file)
        guard TakeRepair.onShotGrid(made), made.frameCount == media.frameCount, made.width == media.width,
              made.height == media.height, made.audioTracks == media.audioTracks,
              try await Self.digest(movie) == output.digest, try await Self.digest(retained) == setInput.digest else {
            throw StudioError.message("The take or its new set changed while this was being made. Nothing was saved.")
        }
        var child = TakeRecord(
            takeID: UUID(), shotID: shotID, sceneRevision: parent.sceneRevision, request: parent.request,
            inputs: [
                TakeInput(
                    role: "source", slot: "Parent movie", sourceID: takeID.uuidString, digest: output.digest,
                    retainedPath: output.relativePath
                ),
                maskInput, setInput,
            ]
        )
        child.origin = "recompose"
        child.parentTakeID = takeID
        child.appearances = parent.appearances
        child.recomposition = recomposition
        child.cues = parent.cues
        child.cost.gpuCost = 0
        child.cost.basis = "Made on this Mac."
        child.execution.state = .done
        child.execution.deliveredAt = Date()
        let place = try takeFolder(sceneID: sceneID, shotID: shotID, id: child.id)
            .appendingPathComponent("outputs/movie.mov")
        let madeDigest = try await Self.digest(file)
        child.outputs = try [TakeOutput(
            server: .init(filename: "movie.mov", subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(place, within: directory), format: "mov",
            byteCount: file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0,
            digest: madeDigest, downloadedAt: Date(), media: made
        )]
        try Task.checkCancellation()
        try requireWritableScene(sceneID)
        _ = try publishNewTake(child, sceneID: sceneID, movie: file)
        return child
    }
}
