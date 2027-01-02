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
        case reframe = "ReFrame"
        case performance = "Perform recorded line"

        var requiresFixedBox: Bool {
            self == .reframe || self == .performance
        }

        var needsBox: Bool {
            self == .region || requiresFixedBox
        }

        var needsRecording: Bool {
            self == .dialogue || self == .performance
        }
    }

    var title: String {
        movingMask == nil ? operation.rawValue : "Repair moving region"
    }

    let operation: Operation
    let frames: Range<Int>
    let sourceDigest: String
    let sourceMedia: TakeMedia
    let change: String
    let region: RepairRegion?
    let movingMask: RepairMask.Approval?
    /// The pause the same director’s note asked for. It waits until this repair is delivered and chosen.
    var next: String?
    /// What else that note asked for, in its own words. It is asked about again on the repaired take.
    var later: String?
    var recordingDuration: TimeInterval?

    init(
        operation: Operation,
        frames: Range<Int>,
        output: TakeOutput,
        change: String,
        region: RepairRegion?,
        movingMask: RepairMask.Approval? = nil
    ) throws {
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
        if operation == .performance, let region,
           min(region.width, region.height) < 32 || region.y < region.height / 2 {
            throw StudioError.message("Draw at least 32 × 32 pixels around the mouth and chin, leaving the eyes above.")
        }
        if operation.requiresFixedBox {
            guard frames.count <= 158, media.frameCount <= 3601, media.width * media.height <= 1344 * 768,
                  media.audioTracks <= 1, movingMask == nil, change.utf8.count <= 12000 else {
                throw StudioError
                    .message("Mark up to 158 frames and draw one box on a take up to 1 MP.")
            }
        }
        guard movingMask == nil || (region == nil && movingMask?.frames == frames) else {
            throw StudioError.message("Use just the approved mask over its exact shot frames.")
        }
        guard operation.needsBox == (region != nil || movingMask != nil),
              region?.fits(width: media.width, height: media.height) ?? true else {
            throw StudioError.message("Draw a region within this picture before queueing.")
        }
        self.operation = operation
        self.frames = frames
        sourceDigest = output.digest
        sourceMedia = media
        self.change = change
        self.region = region
        self.movingMask = movingMask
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
        return ShotRenderEstimate.measured(intervals: intervals, rate: quote.hourlyRate)
    }

    func accepts(_ media: TakeMedia) -> Bool {
        Self.onShotGrid(media) && media.frameCount == sourceMedia.frameCount && media.width == sourceMedia.width
            && media.height == sourceMedia.height && media
            .audioTracks == (operation == .performance ? 1 : sourceMedia.audioTracks)
    }

    static func onShotGrid(_ media: TakeMedia) -> Bool {
        media.startSeconds == 0 && media.width > 0 && media.height > 0 &&
            media.matchesClock(count: media.frameCount, fps: FrameGrid.fps)
    }
}

extension ProductionProject {
    func freezeRepair(
        parentID: UUID, sceneID: String, shotID: String, operation: TakeRepair.Operation,
        frames: Range<Int>, change: String, region: RepairRegion? = nil, recording: URL? = nil,
        next: String? = nil, approvedVoiceDigest: String? = nil,
        movingMask: RepairMask.Approval? = nil, retainedMask: TakeInput? = nil
    ) async throws -> TakeRecord {
        let parent = try take(sceneID: sceneID, shotID: shotID, id: parentID)
        if let issue = TakeRepair.modelIssue(operation, parent.request.renderModel) {
            throw StudioError.message(issue)
        }
        guard let output = parent.completedMovie else {
            throw StudioError.message("Choose a delivered take to repair.")
        }
        var repair = try TakeRepair(
            operation: operation,
            frames: frames,
            output: output,
            change: change,
            region: region, movingMask: movingMask
        )
        repair.next = next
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
        if let region, !operation.requiresFixedBox {
            try inputs.append(region.retainMask(in: self))
        } else if let movingMask {
            if var frozen = retainedMask {
                guard frozen.sourceID == movingMask.digest,
                      let file = ReferenceAssetPaths.confinedURL(relativePath: frozen.retainedPath, in: directory),
                      try RunArtifacts.sha256(of: file) == frozen.digest else {
                    throw StudioError.message("Restore the approved moving mask before retrying.")
                }
                frozen.stagedName = nil
                inputs.append(frozen)
            } else {
                try await inputs.append(retainMovingMask(movingMask, for: parent, sceneID: sceneID))
            }
        }
        if operation.needsRecording {
            guard let recording else { throw StudioError.message("Choose a WAV recording for the marked interval.") }
            let access = recording.startAccessingSecurityScopedResource()
            defer { if access { recording.stopAccessingSecurityScopedResource() } }
            if operation == .dialogue || repair.sourceMedia.audioTracks > 0 { try await repair.checkSourceAudio(movie) }
            func retain(_ file: URL) throws -> TakeInput {
                try retainTakeInput(
                    file, role: "dialogue", slot: "Replacement recording", sourceID: nil,
                    socket: .init(node: sourceNode, input: "audio")
                )
            }
            var audio = try retain(recording)
            guard approvedVoiceDigest == nil || audio.digest == approvedVoiceDigest else {
                throw StudioError.message("The approved voice recording changed. Select it again.")
            }
            let original = directory.appendingPathComponent(audio.retainedPath)
            repair.recordingDuration = try repair.checkRecording(original)
            if operation == .dialogue, let padded = try repair.padded(original) {
                defer { try? FileManager.default.removeItem(at: padded.deletingLastPathComponent()) }
                audio = try retain(padded)
            }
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
        child.appearances = parent.appearances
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
        var child = try await freezeRepair(
            parentID: parent, sceneID: sceneID, shotID: failed.shotID, operation: repair.operation,
            frames: repair.frames, change: repair.change, region: repair.region, recording: recording,
            next: repair.next,
            movingMask: repair.movingMask, retainedMask: saved.inputs.first { $0.role == "mask" }
        )
        guard child.repair?.sourceDigest == repair.sourceDigest else {
            throw StudioError.message("The parent has changed since this repair was requested.")
        }
        // The retained recording can already end in silence. Keep how long the voice itself lasts.
        child.repair?.recordingDuration = repair.recordingDuration
        child.repair?.later = repair.later
        return child
    }
}

extension TakeRepair {
    /// Returns how long the recording lasts. It can be shorter than the marks, never longer.
    fileprivate func checkRecording(_ url: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        let format = file.fileFormat
        guard url.pathExtension.lowercased() == "wav",
              format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM,
              (1 ... 2).contains(format.channelCount), file.length > 0 else {
            throw StudioError.message("Choose a mono or stereo PCM WAV recording.")
        }
        let excess = Double(file.length) - markedSamples(at: format.sampleRate)
        guard excess <= 1 else {
            let fps = Double(FrameGrid.fps)
            let seconds = (excess / format.sampleRate).formatted(.number.precision(.fractionLength(2)))
            let more = Int((excess / format.sampleRate * fps).rounded(.up))
            throw StudioError.message(
                "This recording is \(seconds) s longer than the marked frames. "
                    + "Mark \(more) more \(more == 1 ? "frame" : "frames") or choose a shorter recording."
            )
        }
        return Double(file.length) / format.sampleRate
    }

    private func markedSamples(at rate: Double) -> Double {
        Double(frames.count) * rate / Double(FrameGrid.fps)
    }

    /// The worker replaces exactly the marked interval, so a shorter line gets silence after it.
    /// Returns nil when the recording already fills the marks. The caller removes the copy’s folder.
    fileprivate func padded(_ url: URL) throws -> URL? {
        let source = try AVAudioFile(forReading: url)
        let format = source.processingFormat
        let target = markedSamples(at: format.sampleRate)
        guard target - Double(source.length) > 1 else { return nil }
        let count = AVAudioFrameCount(target.rounded())
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw StudioError.message("Studio could not read this recording.")
        }
        try source.read(into: buffer)
        let spoken = Int(buffer.frameLength)
        buffer.frameLength = count
        for channel in 0 ..< Int(format.channelCount) {
            buffer.floatChannelData?[channel].advanced(by: spoken).update(repeating: 0, count: Int(count) - spoken)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try AVAudioFile(forWriting: copy, settings: source.fileFormat.settings).write(from: buffer)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return copy
    }

    fileprivate func checkSourceAudio(_ url: URL) async throws {
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        guard tracks.count == 1, let track = tracks.first, let format = try await track.load(.formatDescriptions).first,
              let info = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              (1 ... 2).contains(info.mChannelsPerFrame),
              let range = try? await track.load(.timeRange), range.start == .zero,
              operation == .performance || range.end.seconds + 1 / info.mSampleRate >=
              Double(frames.upperBound) / Double(FrameGrid.fps) else {
            throw StudioError.message("The source needs a mono or stereo track aligned with the marked picture.")
        }
    }

    func graph(seed: Int) throws -> JSONObject {
        func node(_ type: String, _ inputs: JSONObject) -> JSONValue {
            .object(["class_type": .string(type), "inputs": .object(inputs)])
        }
        if operation.requiresFixedBox, let region {
            var inputs: JSONObject = [
                "source": .string(""), "first_frame": .int(frames.lowerBound), "end_frame": .int(frames.upperBound),
                "seed": .int(seed), "change": .string(change), "feather": .int(region.feather),
                "box": .array([region.x, region.y, region.width, region.height].map(JSONValue.int)),
            ]
            if operation == .performance { inputs["audio"] = .string("") }
            return ["10": node("StudioReFrame", inputs)]
        }
        let output = H3CockpitGraph.Stage.generateOnly.outputNodeID
        if operation == .dialogue {
            return JSONObject([(output, node("StudioRepairDialogue", [
                "source": .string(""), "audio": .string(""),
                "first_frame": .int(frames.lowerBound), "end_frame": .int(frames.upperBound),
            ]))])
        }
        let model = try H3CockpitGraph.bundled()
        let repair = model.repairTemplate
        guard let graph = repair["graph"]?.objectValue, let spanDenoise = repair["span_denoise"] else {
            throw StudioError.message("Restore the bundled H3 repair graph.")
        }
        var draft = H3CockpitGraph.Draft(graph)
        // The three repair loaders name their settings on the same models station as generation.
        for id in ["1", "2", "3"] {
            guard let fields = graph[id]?.objectValue?["inputs"]?.objectValue else {
                throw StudioError.message("Restore the bundled H3 repair loaders.")
            }
            for (field, key) in fields.pairs {
                guard let name = key.stringValue,
                      let setting = model.value(at: .init(node: "41", input: name)) else {
                    throw StudioError.message("Restore the bundled H3 model settings.")
                }
                draft.set(id, field, setting)
            }
        }
        if operation == .span {
            draft.nodes["11"] = nil
            draft.set("20", "mask", nil)
            draft.set("30", "denoise", spanDenoise)
        }
        if let movingMask { draft.set("20", "mask_sha256", .string(movingMask.digest)) }
        draft.set("20", "frame_start", .int(frames.lowerBound))
        draft.set("20", "frame_end", .int(frames.upperBound - 1))
        draft.set("21", "prompt", .string(change))
        draft.set("30", "seed", .int(seed))
        return draft.nodes
    }
}
