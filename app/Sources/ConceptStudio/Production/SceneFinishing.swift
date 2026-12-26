import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// A finish is pinned to its original take. A placement also freezes its frame range in the cut.
struct SceneFinish: Codable, Equatable {
    static let missingUpscale = "Smooth motion needs the completed, doubled-size clip."

    enum Settings: String, Codable, CaseIterable {
        case upscale, interpolate

        var title: String {
            switch self {
            case .upscale: "Upscale 2× · RTX VSR"
            case .interpolate: "Interpolate to 48 fps · RIFE"
            }
        }

        var outputRate: Int {
            self == .interpolate ? FrameGrid.fps * 2 : FrameGrid.fps
        }

        var scale: Int {
            self == .upscale ? 2 : 1
        }
    }

    let placementID: UUID?
    /// For a two-operation take finish, interpolation consumes this upscale job’s delivered movie.
    let upstreamFinishID: UUID?
    let sourceTakeID: UUID
    let sourceDigest: String
    let trim: Range<Int>
    let settings: Settings
    let targetRate: Int
    let targetWidth: Int
    let targetHeight: Int
    let audioTracks: Int

    var title: String {
        settings.title
    }

    var requiredNodes: Set<String> {
        switch settings {
        case .upscale: ["RTXVideoSuperResolution"]
        case .interpolate: ["FrameInterpolate", "FrameInterpolationModelLoader"]
        }
    }

    init(
        placementID: UUID?,
        sourceTakeID: UUID,
        sourceDigest: String,
        trim: Range<Int>,
        settings: Settings,
        media: TakeMedia,
        after upscale: TakeRecord? = nil
    ) {
        upstreamFinishID = upscale?.id
        self.placementID = placementID
        self.sourceTakeID = sourceTakeID
        self.sourceDigest = sourceDigest
        self.trim = trim
        self.settings = settings
        targetRate = settings.outputRate
        targetWidth = (upscale?.finish?.targetWidth ?? media.width) * settings.scale
        targetHeight = (upscale?.finish?.targetHeight ?? media.height) * settings.scale
        audioTracks = media.audioTracks
    }

    var frameCount: Int {
        trim.count * (targetRate / FrameGrid.fps)
    }

    func accepts(_ media: TakeMedia) -> Bool {
        media.width == targetWidth && media.height == targetHeight && media.audioTracks == audioTracks &&
            media.matchesClock(count: frameCount, fps: targetRate)
    }

    static func estimate(
        attempts: [TakeRecord],
        quote: ProductionOperationQuote,
        settings: Settings,
        sourceSize: CGSize,
        frames: Int
    ) -> ShotRenderEstimate? {
        let intervals = attempts.compactMap { attempt -> Double? in
            guard attempt.execution.state == .done, attempt.execution.outputWasCached == false,
                  let finish = attempt.finish, finish.settings == settings,
                  finish.targetRate == settings.outputRate, finish.trim.count == frames,
                  finish.targetWidth == Int(sourceSize.width) * settings.scale,
                  finish.targetHeight == Int(sourceSize.height) * settings.scale,
                  attempt.execution.podID == quote.podID, attempt.cost.operationQuote?.lease == quote.lease,
                  attempt.cost.operationQuote?.combinedStart == quote.combinedStart,
                  let start = attempt.execution.remoteStartedAt, let end = attempt.execution.remoteFinishedAt,
                  end > start else { return nil }
            return end.timeIntervalSince(start)
        }
        return ShotRenderEstimate.measured(intervals: intervals, rate: quote.hourlyRate)
    }

    func request(source: String) -> TakeRequest {
        var inputs: JSONObject = ["source": .string(source)]
        let node: String
        switch settings {
        case .upscale:
            node = "StudioUpscalePlacement"
            inputs["scale"] = .int(settings.scale)
        case .interpolate:
            node = "StudioInterpolatePlacement"
            inputs["model_name"] = .string("rife_v4.26_heavy.safetensors")
            inputs["multiplier"] = .int(targetRate / FrameGrid.fps)
        }
        let output = H3CockpitGraph.Stage.generateOnly.outputNodeID
        var request = TakeRequest(
            recipeID: .clip,
            seed: 0,
            expectedFrameCount: frameCount,
            graph: [output: .object(["class_type": .string(node), "inputs": .object(inputs)])],
            branches: []
        )
        request.fps = targetRate
        request.requestedSeconds = Double(trim.count) / Double(FrameGrid.fps)
        return request
    }
}

extension ProductionProject {
    /// Take a frame-exact extract before retaining or uploading anything. The pod gets no neighboring placement.
    func freezeFinish(scene: PrevisScene, edit: SceneEdit, placementID: UUID) async throws -> TakeRecord {
        guard try self.edit(for: scene.id) == edit,
              let placement = edit.placements.first(where: { $0.placementID == placementID }),
              let settings = placement.finish(using: edit.sceneFinish),
              let takeID = edit.chosenTakeByShot[placement.shotID].flatMap(UUID.init(uuidString:)) else {
            throw StudioError.message("Review the current cut and choose a finishing operation for this placement.")
        }
        let take = try take(sceneID: scene.id, shotID: placement.shotID, id: takeID)
        guard let output = take.playableOutput, let media = output.media else {
            throw StudioError.message("Choose a delivered take before finishing this placement.")
        }
        var single = edit
        single.placements = [placement]
        let cut = try await resolveCut(
            scene: scene, edit: single, finishRecords: [], takeFinishes: []
        )
        guard let frozen = cut.placements.first, let file = frozen.url,
              try RunArtifacts.sha256(of: file) == output.digest else {
            throw StudioError.message("Restore the chosen take's original movie before finishing.")
        }
        guard media.presentationTimes.count == media.frameCount, media.width > 0, media.height > 0,
              settings != .upscale || (media.width.isMultiple(of: 4) && media.height.isMultiple(of: 4)) else {
            throw StudioError.message("Restore the take timing. RTX VSR requires dimensions divisible by four.")
        }
        let trim = frozen.inFrame ..< frozen.outFrameExclusive
        let finish = SceneFinish(
            placementID: placementID,
            sourceTakeID: takeID,
            sourceDigest: output.digest,
            trim: trim,
            settings: settings,
            media: media
        )
        let input = try await retainedFinishInput(
            file, range: frozen.range, frames: trim, media: media, owner: placementID, slot: "Trimmed placement"
        )
        guard try RunArtifacts.sha256(of: file) == output.digest, try self.edit(for: scene.id) == edit else {
            throw StudioError.message("The cut or its source changed during preparation. Review it again.")
        }
        var record = TakeRecord(
            takeID: UUID(),
            shotID: take.shotID,
            sceneRevision: scene.revision,
            request: finish.request(source: (input.retainedPath as NSString).lastPathComponent),
            inputs: [input]
        )
        record.origin = settings.rawValue
        record.finish = finish
        return record
    }

    func retainedFinishInput(
        _ file: URL, range: CMTimeRange, frames: Range<Int>, media: TakeMedia, owner: UUID, slot: String
    ) async throws -> TakeInput {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let source = try await finishInput(file, range: range, frames: frames, media: media, in: scratch)
        return try retainFinishMovie(source, owner: owner, slot: slot)
    }

    func retainFinishMovie(_ source: URL, owner: UUID, slot: String) throws -> TakeInput {
        try retainTakeInput(
            source, role: "placement", slot: slot, sourceID: owner.uuidString,
            socket: .init(node: H3CockpitGraph.Stage.generateOnly.outputNodeID, input: "source")
        )
    }

    private func finishInput(
        _ file: URL, range: CMTimeRange, frames: Range<Int>, media: TakeMedia, in folder: URL
    ) async throws -> URL {
        let asset = AVURLAsset(url: file)
        let video = try await asset.loadTracks(withMediaType: .video)
        guard video.count == 1, let track = video.first, try await track.load(.preferredTransform) == .identity else {
            throw StudioError.message("Finishing needs a single video track with upright stored pixels.")
        }
        let count = frames.count
        let staged: URL
        if count == media.frameCount, range.start == .zero,
           try await asset.load(.duration) == range.duration {
            staged = file
        } else {
            // Independently decodable frames can be cut without generation loss. Inter-frame codecs
            // need a fresh encode so pictures outside the trim never enter an interpolation job.
            let audio = try await asset.loadTracks(withMediaType: .audio)
            let preset = try await canCopySamples(track, range: range, count: count, audio: audio)
                ? AVAssetExportPresetPassthrough : AVAssetExportPresetAppleProRes422LPCM
            guard let export = AVAssetExportSession(asset: asset, presetName: preset)
            else { throw StudioError.message("The Mac could not extract this placement.") }
            export.timeRange = range
            staged = folder.appendingPathComponent("placement.mov")
            try await export.export(to: staged, as: .mov)
            // A time-range edit can hide pre-roll packets from playback. Count the physical video
            // samples in the standalone movie before allowing that file into a paid workflow.
            let written = try await AVURLAsset(url: staged).loadTracks(withMediaType: .video)
            guard let cursor = written.first?.makeSampleCursorAtFirstSampleInDecodeOrder(),
                  cursor.stepInDecodeOrder(byCount: Int64(count)) == Int64(count - 1) else {
                throw StudioError.message("The extracted movie contains video outside the approved trim.")
            }
        }
        let extract = try await TakeMedia.measure(staged)
        guard extract.matchesClock(count: count, fps: FrameGrid.fps),
              extract.width == media.width, extract.height == media.height, extract.audioTracks == media.audioTracks,
              media.presentationTimes[frames].enumerated()
                  .allSatisfy({ i, time in
                      abs(time - range.start.seconds - Double(i) / Double(FrameGrid.fps)) <= 0.001 })
        else {
            throw StudioError
                .message(
                    "Finishing requires an exact 24 fps placement with its original picture size and audio tracks."
                )
        }
        if staged != file {
            let from = try await asset.loadTracks(withMediaType: .audio)
            let to = try await AVURLAsset(url: staged).loadTracks(withMediaType: .audio)
            for (original, extracted) in zip(from, to) {
                let interval = try await original.load(.timeRange).intersection(range)
                let actual = try await extracted.load(.timeRange)
                guard interval.isValid, !interval.isEmpty,
                      abs(actual.start.seconds - (interval.start - range.start).seconds) <= 0.001,
                      abs(actual.duration.seconds - interval.duration.seconds) <= 0.001 else {
                    throw StudioError.message("The Mac could not preserve the placement's audio timing.")
                }
            }
        }
        return staged
    }

    private func canCopySamples(
        _ track: AVAssetTrack,
        range: CMTimeRange,
        count: Int,
        audio: [AVAssetTrack]
    ) async throws -> Bool {
        for track in audio {
            let formats = try await track.load(.formatDescriptions)
            guard !formats.isEmpty,
                  formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kAudioFormatLinearPCM })
            else { return false }
        }
        guard let cursor = track.makeSampleCursor(presentationTimeStamp: range.start),
              cursor.presentationTimeStamp == range.start else { return false }
        for i in 0 ..< count {
            guard cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue else { return false }
            if i + 1 < count, cursor.stepInDecodeOrder(byCount: 1) != 1 { return false }
        }
        return true
    }
}
