import AVFoundation
import ConceptCore
import Foundation
import PrevisCore

/// Shot-time marks are half-open. The remote repair nodes consume 24 fps, zero-origin sources.
struct TakeRepair: Codable {
    enum Operation: String, CaseIterable, Codable {
        case span = "Repair span"
        case region = "Repair region"
        case dialogue = "Repair dialogue line"
    }

    var title: String {
        operation.rawValue
    }

    let operation: Operation
    let frames: Range<Int>
    let sourceDigest: String
    let sourceMedia: TakeMedia
    let change: String
    let region: RepairRegion?

    init(operation: Operation, frames: Range<Int>, output: TakeOutput, change: String, region: RepairRegion?) throws {
        guard let media = output.media, Self.onShotGrid(media), !frames.isEmpty, frames.lowerBound >= 0,
              frames.upperBound <= media.frameCount else {
            throw StudioError.message("Mark a nonempty interval within a 24 fps take starting at shot frame zero.")
        }
        guard !change.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioError.message("Enter the corrected prompt or dialogue line.")
        }
        if operation != .dialogue {
            guard media.width.isMultiple(of: 32), media.height.isMultiple(of: 32) else {
                throw StudioError.message("H3 requires picture dimensions divisible by 32.")
            }
        } else if media.audioTracks != 1 {
            throw StudioError.message("Choose a take with one audio track to replace a dialogue line.")
        }
        guard (operation == .region) == (region != nil),
              region?.fits(width: media.width, height: media.height) ?? true else {
            throw StudioError.message("Draw a region within this picture before queueing.")
        }
        self.operation = operation
        self.frames = frames
        sourceDigest = output.digest
        sourceMedia = media
        self.change = change
        self.region = region
    }

    /// Compare uncached repairs on this source, operation, span length and quoted lease.
    static func estimate(
        attempts: [TakeRecord], parent: TakeRecord, operation: Operation,
        frames: Range<Int>, quote: ProductionOperationQuote
    ) -> ShotRenderEstimate? {
        guard let source = parent.playableOutput else { return nil }
        let intervals = attempts.compactMap { attempt -> Double? in
            guard attempt.execution.state == .done, attempt.execution.outputWasCached == false,
                  let repair = attempt.repair, repair.operation == operation,
                  repair.frames.count == frames.count, repair.sourceDigest == source.digest,
                  attempt.execution.podID == quote.podID,
                  let lease = attempt.cost.operationQuote, lease.lease == quote.lease,
                  lease.combinedStart == quote.combinedStart,
                  let start = attempt.execution.remoteStartedAt, let end = attempt.execution.remoteFinishedAt,
                  end > start else { return nil }
            return end.timeIntervalSince(start)
        }
        return ShotRenderEstimate.measured(intervals: intervals, count: 1, rate: quote.hourlyRate)
    }

    func accepts(_ media: TakeMedia) -> Bool {
        Self.onShotGrid(media) && media.frameCount == sourceMedia.frameCount && media.width == sourceMedia.width
            && media.height == sourceMedia.height && media.audioTracks == sourceMedia.audioTracks
    }

    private static func onShotGrid(_ media: TakeMedia) -> Bool {
        media.startSeconds == 0 && media.width > 0 && media.height > 0 &&
            media.matchesClock(count: media.frameCount, fps: FrameGrid.fps)
    }
}

extension ProductionProject {
    func freezeRepair(
        parentID: UUID, sceneID: String, shotID: String, operation: TakeRepair.Operation,
        frames: Range<Int>, change: String, region: RepairRegion? = nil, recording: URL? = nil
    ) async throws -> TakeRecord {
        let parent = try take(sceneID: sceneID, shotID: shotID, id: parentID)
        guard let output = parent.completedMovie else {
            throw StudioError.message("Choose a delivered take to repair.")
        }
        let repair = try TakeRepair(
            operation: operation,
            frames: frames,
            output: output,
            change: change,
            region: region
        )
        let movie = try reviewMovieURL(output, sceneID: sceneID, shotID: shotID, takeID: parentID)
        guard try RunArtifacts.sha256(of: movie) == output.digest else {
            throw StudioError.message("Restore the original parent movie before repairing it.")
        }
        let tracks = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first, try await track.load(.preferredTransform).isIdentity else {
            throw StudioError.message("Repair needs one video track with upright source pixels.")
        }
        let graph = try repair.graph(seed: parent.request.seed)
        let sourceNode = operation == .dialogue ? H3CockpitGraph.Stage.generateOnly.outputNodeID : "10"
        var inputs = [TakeInput(
            role: "source", slot: "Parent movie", sourceID: parentID.uuidString,
            socket: .init(node: sourceNode, input: "source"), digest: output.digest, retainedPath: output.relativePath
        )]
        if let region {
            try inputs.append(region.retainMask(in: self))
        }
        if operation == .dialogue {
            guard let recording else { throw StudioError.message("Choose a WAV recording for the marked interval.") }
            let access = recording.startAccessingSecurityScopedResource()
            defer { if access { recording.stopAccessingSecurityScopedResource() } }
            try await repair.checkSourceAudio(movie)
            let audio = try retainTakeInput(
                recording, role: "dialogue", slot: "Replacement recording", sourceID: nil,
                socket: .init(node: sourceNode, input: "audio")
            )
            try repair.checkRecording(directory.appendingPathComponent(audio.retainedPath))
            inputs.append(audio)
        }
        let request = TakeRequest(
            recipeID: parent.request.recipeID, seed: parent.request.seed,
            expectedFrameCount: repair.sourceMedia.frameCount, graph: graph, branches: [], reviewedPrompt: change
        )
        var child = TakeRecord(
            takeID: UUID(), shotID: shotID, sceneRevision: parent.sceneRevision, request: request, inputs: inputs
        )
        child.origin = "repair"
        child.parentTakeID = parentID
        child.repair = repair
        return child
    }

    func retryRepair(_ failed: TakeRecord, sceneID: String) async throws -> TakeRecord {
        let saved = try take(sceneID: sceneID, shotID: failed.shotID, id: failed.id)
        guard saved.execution.state == .failed, let parent = saved.parentTakeID, let repair = saved.repair else {
            throw StudioError.message("Only a failed repair can be retried.")
        }
        var recording: URL?
        if let audio = saved.inputs.first(where: { $0.role == "dialogue" }) {
            guard let file = ReferenceAssetPaths.confinedURL(relativePath: audio.retainedPath, in: directory),
                  try RunArtifacts.sha256(of: file) == audio.digest else {
                throw StudioError.message("Restore the original replacement recording before retrying.")
            }
            recording = file
        }
        let child = try await freezeRepair(
            parentID: parent, sceneID: sceneID, shotID: failed.shotID, operation: repair.operation,
            frames: repair.frames, change: repair.change, region: repair.region, recording: recording
        )
        guard child.repair?.sourceDigest == repair.sourceDigest else {
            throw StudioError.message("The parent has changed since this repair was requested.")
        }
        return child
    }
}

extension TakeRepair {
    fileprivate func checkRecording(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.fileFormat
        guard url.pathExtension.lowercased() == "wav",
              format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              (1 ... 2).contains(format.channelCount),
              abs(Double(file.length) - Double(frames.count) * format.sampleRate / Double(FrameGrid.fps)) <= 1 else {
            throw StudioError.message("Choose a mono or stereo PCM WAV that exactly fills the marked interval.")
        }
    }

    fileprivate func checkSourceAudio(_ url: URL) async throws {
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first, let format = try await track.load(.formatDescriptions).first,
              let info = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              (1 ... 2).contains(info.mChannelsPerFrame), try await track.load(.timeRange).start == .zero,
              try await track.load(.timeRange).end.seconds + 1 / info.mSampleRate >=
              Double(frames.upperBound) / Double(FrameGrid.fps) else {
            throw StudioError.message("The source needs a mono or stereo track aligned with the marked picture.")
        }
    }

    func graph(seed: Int) throws -> JSONObject {
        func node(_ type: String, _ inputs: JSONObject) -> JSONValue {
            .object(["class_type": .string(type), "inputs": .object(inputs)])
        }
        let output = H3CockpitGraph.Stage.generateOnly.outputNodeID
        if operation == .dialogue {
            return JSONObject([(output, node("StudioRepairDialogue", [
                "source": .string(""), "audio": .string(""),
                "first_frame": .int(frames.lowerBound), "end_frame": .int(frames.upperBound),
            ]))])
        }
        let model = try H3CockpitGraph.bundled()
        func setting(_ name: String) throws -> JSONValue {
            guard let value = model.value(at: .init(node: "41", input: name), overrides: [:]) else {
                throw StudioError.message("Restore the bundled H3 model settings.")
            }
            return value
        }
        func link(_ id: String, _ slot: Int = 0) -> JSONValue {
            .array([.string(id), .int(slot)])
        }
        var window: JSONObject = [
            "images": link("10"), "vae": link("3"), "frame_start": .int(frames.lowerBound),
            "frame_end": .int(frames.upperBound - 1), "denoise": .double(1), "ramp_frames": .int(0),
            "context_frames": .int(17), "crop_to_window": .bool(true), "mask_grow": .int(0), "mask_feather": .int(0),
        ]
        if operation == .region { window["mask"] = link("11") }
        var graph: JSONObject = try [
            "1": node("UNETLoader", ["unet_name": setting("unet_name"), "weight_dtype": setting("weight_dtype")]),
            "2": node("CLIPLoader", [
                "clip_name": setting("clip_name"), "type": setting("clip_type"), "device": setting("clip_device"),
            ]),
            "3": node("VAELoader", ["vae_name": setting("video_vae")]),
            "5": node(
                "MiniMaxH3SigmaShift",
                ["model": link("1"), "shift_video": .double(12), "shift_audio": .double(3)]
            ),
            "10": node("StudioLoadTake", ["source": .string("")]),
            "20": node("H3ForgeRenoiseWindow", window),
            "21": node("MiniMaxH3ImageToVideo", [
                "clip": link("2"), "vae": link("3"), "prompt": .string(change),
                "width": link("20", 2), "height": link("20", 3), "length": link("20", 4),
            ]),
            "23": node("ConditioningZeroOut", ["conditioning": link("21")]),
            "30": node("KSampler", [
                "model": link("5"), "seed": .int(seed), "steps": .int(30), "cfg": .double(1),
                "sampler_name": .string("res_multistep"), "scheduler": .string("simple"),
                "positive": link("21"), "negative": link("23"), "latent_image": link("20"),
                "denoise": .double(operation == .span ? 0.85 : 0.6),
            ]),
            "31": node("LTXVSeparateAVLatent", ["av_latent": link("30")]),
            "32": node("VAEDecode", ["vae": link("3"), "samples": link("31")]),
            "33": node("H3ForgeRenoiseStitch", ["plan": link("20", 1), "renoised_images": link("32")]),
        ]
        if operation == .region {
            graph["11"] = node("LoadImageMask", ["image": .string(""), "channel": .string("red")])
        }
        graph[output] = node("StudioSaveRepair", ["source": link("10", 1), "images": link("33")])
        return graph
    }
}
