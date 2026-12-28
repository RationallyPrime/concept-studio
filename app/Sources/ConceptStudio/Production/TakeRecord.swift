import AVFoundation
import ConceptCore
import Foundation
import PrevisCore

struct TakeInput: Codable, Equatable {
    let role: String
    let slot: String
    var sourceID: String?
    var strength: Double?
    var socket: H3CockpitFieldAddress?
    let digest: String
    let retainedPath: String
    var stagedName: String?
    /// The frozen digest matched the agent’s checksum for the selected run and path.
    var checkpointVerified: Bool?
    var bundleLayout: SceneBundleLayout?
    var bundleBytes: Int?
    var publishedRepo: String?
    var hubSources: [HubArtifactOrigin]?
}

struct TakeMedia: Codable, Equatable {
    var startSeconds: Double
    let frameCount: Int
    let frameRateNumerator: Int
    let frameRateDenominator: Int
    let durationSeconds: Double
    let presentationTimes: [Double]
    let width: Int
    let height: Int
    let audioTracks: Int

    func covers(request: TakeRequest) -> Bool {
        guard let first = presentationTimes.first else { return false }
        return matchesClock(count: request.expectedFrameCount, fps: request.fps, startingAt: first)
    }

    func matchesClock(count: Int, fps: Int, startingAt first: Double = 0) -> Bool {
        guard count > 0, frameCount == count, presentationTimes.count == count, fps > 0 else { return false }
        let rate = Double(fps)
        let tolerance = 0.001 // Allow millisecond rounding from a coarse container timescale.
        return abs(durationSeconds - Double(frameCount) / rate) <= tolerance &&
            presentationTimes.enumerated().allSatisfy { index, pts in
                abs(pts - first - Double(index) / rate) <= tolerance
            }
    }

    static func measure(_ file: URL) async throws -> Self {
        let timeline = try await MediaEditor.videoTimeline(url: file)
        let info = try await MediaEditor.videoInfo(url: file)
        guard let first = timeline.times.first, timeline.end > first else {
            throw StudioError.message("The movie has no playable span.")
        }
        let duration = timeline.end - first
        return try await Self(
            startSeconds: 0, frameCount: timeline.times.count,
            frameRateNumerator: timeline.times.count * Int(duration.timescale),
            frameRateDenominator: Int(duration.value), durationSeconds: duration.seconds,
            presentationTimes: timeline.times.map(\.seconds), width: info.width, height: info.height,
            audioTracks: AVURLAsset(url: file).loadTracks(withMediaType: .audio).count
        )
    }
}

struct TakeOutput: Codable {
    enum Role: String, Codable { case playable, movie, partial, audio, picture, report, latent }
    let server: CockpitComfyMovie
    let role: Role
    let relativePath: String
    let format: String
    let byteCount: Int
    let digest: String
    let downloadedAt: Date
    let media: TakeMedia?
}

struct TakeExecution: Codable {
    var state = ComputeJob.State.waiting {
        didSet {
            if state != oldValue { failedAt = state == .failed ? Date() : nil }
        }
    }

    /// Collection can fail after the worker finished. Keep its timing separate.
    private(set) var failedAt: Date?
    let attemptID: UUID
    var server: URL?
    var renderEndpoint: RunPodServerless.Endpoint?
    var retainLatent: Bool?
    var preparingNativeInput: Bool?
    var pendingEncoding: NativeH3Cache.Pending?
    var conditioning: RenderHubFile?
    var encoderJob: String?
    var encoderEndpoint: RunPodServerless.Endpoint?
    var preparedAt: Date?
    var hubFiles: [String: RenderHubFile]?
    var podID: String?
    var hardware: String?
    var promptID: String?
    var queuedAt = Date()
    /// Mac wall clock at the point beyond which a paid submit cannot safely be repeated.
    var submittedAt: Date?
    var outputWasCached: Bool?
    var remoteStartedAt: Date?
    var remoteFinishedAt: Date?
    var observedCompletionAt: Date?
    var deliveredAt: Date?
    var workerTiming: ServerlessMovie.Timing?
    var imageDigest: String?
    var componentVersions: [String: String]?
    var modelRevisions: [String: String]?
    var nodeRevisions: [String: String]?
    var remoteOutputs: [CockpitComfyMovie]?
    var runNumber: Int?
    var resolvedClip: JSONObject?
    var warning: String?
    var failure: String?
    var report: String?
}

extension TakeExecution {
    var submittedBeatPrompts: [String] {
        let beats = resolvedClip?["take"]?.objectValue?["beats"]?.arrayValue ?? []
        return beats.compactMap { $0.objectValue?["prompt"]?.stringValue }
    }

    var submittedPrompt: String? {
        if let prompt = resolvedClip?["prompt"]?.stringValue, !prompt.isEmpty { return prompt }
        let beats = submittedBeatPrompts
        return beats.isEmpty ? nil : beats.joined(separator: "\n\n")
    }

    var wasStopped: Bool {
        state == .failed && failure.flatMap(StopReason.init(rawValue:)) != nil
    }

    enum StopReason: String {
        case removed = "Removed from queue."
        case interrupted = "ComfyUI interrupted the take."
        case stopped = "Stopped."
        case cancelled = "Cancelled by user"
        case cancelledJob = "Serverless job CANCELLED."
    }

    mutating func readHistory(_ history: JSONObject, outputNode: String) {
        for row in history["status"]?.objectValue?["messages"]?.arrayValue ?? [] {
            guard let entry = row.arrayValue, let name = entry.first?.stringValue,
                  let event = entry.last?.objectValue else { continue }
            if name == "execution_cached", let nodes = event["nodes"]?.arrayValue {
                outputWasCached = nodes.contains(.string(outputNode))
            }
            guard let millis = event["timestamp"]?.doubleValue, millis > 0 else { continue }
            let time = Date(timeIntervalSince1970: millis / 1000)
            switch name {
            case "execution_start": remoteStartedAt = time
            case "execution_success", "execution_error", "execution_interrupted": remoteFinishedAt = time
            default: break
            }
        }
    }
}

struct TakeCost: Codable {
    var currency = "USD"
    var operationQuote: ProductionOperationQuote?
    var serverlessQuote: ServerlessPost.Price?
    var encoderCost: Double?
    var serverlessDelayMS: Int?
    var serverlessExecutionMS: Int?
    var approvedHourlyRate: Double?
    var appliedJobCap: Double?
    var authorizedCeiling: Double?
    var quotedJobUSD: ClosedRange<Double>?
    var quoteBasis: String?
    var gpuCost: Double?
    var basis = "Duration not measured."
}

struct TakeRecord: Codable, Identifiable {
    var version = 1
    let takeID: UUID
    let shotID: String
    let sceneRevision: Int
    var runName: String?
    var runNumber: Int?
    var finish: SceneFinish?
    var ingredients: LTXIngredientsRecipe?
    var pixelPromotion: LTXPixelPromotion?
    var origin = "render"
    var parentTakeID: UUID?
    var refinementSourceCanvas: ShotCanvas?
    var refineWithoutSpeed: Bool?
    var repair: TakeRepair?
    var reveal: RevealChoice?
    var recomposition: TakeRecomposition?
    /// The blocking's timed moments when this take was frozen.
    var cues: [TakeCue]?
    let jobID: UUID
    var request: TakeRequest
    var inputs: [TakeInput]
    var execution: TakeExecution
    var cost = TakeCost()
    /// What the director had set when this take was frozen. Absent on older takes.
    var setup: TakeSetup?
    /// Each appearance the take was made with. A repair or upscale has its parent’s. Absent on older takes, and never
    /// guessed.
    var appearances: [TakeAppearance]?
    var outputs: [TakeOutput] = []
    var id: UUID {
        takeID
    }

    /// The prompt H3 encoded, from the execution receipt; until that arrives, the beats the take sent.
    var submittedPrompt: String? {
        if let resolved = execution.submittedPrompt { return resolved }
        guard execution.submittedAt != nil, !request.beats.isEmpty else { return nil }
        return request.beats.map(\.text).joined(separator: "\n\n")
    }

    var playableOutput: TakeOutput? {
        outputs.first { $0.role == .playable && $0.media != nil }
    }

    /// A playable file can arrive before the remaining files in the take have finished collecting.
    var completedMovie: TakeOutput? {
        execution.state == .done ? playableOutput : nil
    }

    init(takeID: UUID, shotID: String, sceneRevision: Int, request: TakeRequest, inputs: [TakeInput]) {
        self.takeID = takeID
        jobID = takeID
        self.shotID = shotID
        self.sceneRevision = sceneRevision
        self.request = request
        self.inputs = inputs
        execution = TakeExecution(attemptID: takeID)
    }
}

extension ProductionProject {
    func takeFolder(sceneID: String, shotID: String, id: UUID) throws -> URL {
        let path = "scenes/\(sceneID)/shots/\(shotID)/takes/\(id.uuidString)"
        guard let folder = ReferenceAssetPaths.confinedURL(relativePath: path, in: directory, requireExisting: false),
              scenes.contains(where: { $0.id == sceneID && $0.shots.contains(where: { $0.id == shotID }) })
              || ownsReceipt(folder.appendingPathComponent("take.json"), inBroken: sceneID)
        else { throw StudioError.message("Restore the scene and shot that own this take.") }
        return folder
    }

    func finishFolder(sceneID: String, id: UUID) throws -> URL {
        let path = "scenes/\(sceneID)/finishes/\(id.uuidString)"
        guard let folder = ReferenceAssetPaths.confinedURL(relativePath: path, in: directory, requireExisting: false),
              scenes.contains(where: { $0.id == sceneID })
              || ownsReceipt(folder.appendingPathComponent("finish.json"), inBroken: sceneID)
        else { throw StudioError.message("Restore the scene that owns this finish.") }
        return folder
    }

    /// A paid result must still reach its own folder when the scene's planning files cannot be read.
    /// Only a take saved before the damage qualifies; a broken scene never gains a new one.
    private func ownsReceipt(_ receipt: URL, inBroken sceneID: String) -> Bool {
        brokenScenes.contains { $0.id == sceneID } && FileManager.default.fileExists(atPath: receipt.path)
    }

    /// Where a collected take went. A broken scene cannot show it, so name the folder instead.
    func savedTakeNotice(_ take: TakeRecord, sceneID: String, otherwise notice: String) -> String {
        guard brokenScenes.contains(where: { $0.id == sceneID }),
              let folder = try? attemptFolder(take, sceneID: sceneID),
              let path = try? ComputeJobRequest.relative(folder, within: directory) else { return notice }
        return "Take saved in \(path)/outputs. Its scene cannot be opened, so the take is not listed there yet."
    }

    func attempt(_ saved: TakeRecord, sceneID: String) throws -> TakeRecord {
        try saved.finish == nil ? take(sceneID: sceneID, shotID: saved.shotID, id: saved.id)
            : finish(sceneID: sceneID, id: saved.id)
    }

    func attemptFolder(_ take: TakeRecord, sceneID: String) throws -> URL {
        try take.finish == nil ? takeFolder(sceneID: sceneID, shotID: take.shotID, id: take.id)
            : finishFolder(sceneID: sceneID, id: take.id)
    }

    func saveTake(_ take: TakeRecord, sceneID: String) throws {
        let folder = try attemptFolder(take, sceneID: sceneID)
        try write(take, in: folder)
    }

    /// The receipt and any movie made here arrive together, so a half-made take is never listed.
    func publishNewTake(_ take: TakeRecord, sceneID: String, movie: URL? = nil) throws -> URL {
        let folder = try attemptFolder(take, sceneID: sceneID)
        let stage = folder.deletingLastPathComponent().appendingPathComponent(".new-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try write(take, in: stage)
        if let movie {
            let outputs = stage.appendingPathComponent("outputs")
            try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: movie, to: outputs.appendingPathComponent(movie.lastPathComponent))
        }
        try FileManager.default.moveItem(at: stage, to: folder)
        return folder
    }

    private func write(_ take: TakeRecord, in url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try AtomicFile.write(
            encoder.encode(take),
            to: url.appendingPathComponent(take.finish == nil ? "take.json" : "finish.json")
        )
    }

    func take(sceneID: String, shotID: String, id: UUID) throws -> TakeRecord {
        let folder = try takeFolder(sceneID: sceneID, shotID: shotID, id: id)
        return try readAttempt(folder: folder, id: id, shotID: shotID, finish: false)
    }

    func finish(sceneID: String, id: UUID) throws -> TakeRecord {
        try readAttempt(folder: finishFolder(sceneID: sceneID, id: id), id: id, shotID: nil, finish: true)
    }

    func finishes(sceneID: String) throws -> [TakeRecord] {
        try finishRecords(sceneID: sceneID).filter { $0.finish?.placementID != nil }
    }

    func takeFinishes(sceneID: String, shotID: String) throws -> [TakeRecord] {
        try takeFinishes(sceneID: sceneID).filter { $0.shotID == shotID }
    }

    /// Finishes of whole takes, for every shot in the scene.
    func takeFinishes(sceneID: String) throws -> [TakeRecord] {
        var attempts = try finishRecords(sceneID: sceneID).filter { $0.finish?.placementID == nil }
        let failed = Set(attempts.filter { $0.execution.state == .failed }.map(\.id))
        for index in attempts.indices where attempts[index].execution.state == .waiting {
            if let upstream = attempts[index].finish?.upstreamFinishID, failed.contains(upstream) {
                attempts[index].execution.state = .failed
                attempts[index].execution.failure = SceneFinish.missingUpscale
            }
        }
        return attempts
    }

    func finishRecords(sceneID: String) throws -> [TakeRecord] {
        let folder = try finishFolder(sceneID: sceneID, id: UUID()).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        return try names.compactMap(UUID.init(uuidString:)).map { try finish(sceneID: sceneID, id: $0) }
            .sorted { ($0.execution.queuedAt, $0.id.uuidString) < ($1.execution.queuedAt, $1.id.uuidString) }
    }

    private func readAttempt(folder: URL, id: UUID, shotID: String?, finish: Bool) throws -> TakeRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let take = try decoder.decode(
            TakeRecord.self,
            from: Data(contentsOf: folder.appendingPathComponent(finish ? "finish.json" : "take.json"))
        )
        guard take.version == 1, take.takeID == id, shotID == nil || take.shotID == shotID, take.jobID == id,
              (take.finish != nil) == finish else {
            throw StudioError.message("This take receipt does not match its shot.")
        }
        return take
    }

    func takeIDs(sceneID: String, shotID: String) throws -> [UUID] {
        let folder = try takeFolder(sceneID: sceneID, shotID: shotID, id: UUID()).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        return names.compactMap(UUID.init(uuidString:))
    }

    /// Every take, or a throw if any take.json cannot be read. Anything that guards a submission or recovery
    /// uses this: the unreadable take may still be running and billing.
    func takes(sceneID: String, shotID: String) throws -> [TakeRecord] {
        try takeIDs(sceneID: sceneID, shotID: shotID).map { try take(sceneID: sceneID, shotID: shotID, id: $0) }
            .sorted(by: Self.queueOrder)
    }

    /// For display only: the readable takes and how many were skipped. The unreadable files are left untouched.
    func readableTakes(sceneID: String, shotID: String) throws -> (takes: [TakeRecord], unreadable: Int) {
        var found: [TakeRecord] = []
        var unreadable = 0
        for id in try takeIDs(sceneID: sceneID, shotID: shotID) {
            do { try found.append(take(sceneID: sceneID, shotID: shotID, id: id)) } catch { unreadable += 1 }
        }
        return (found.sorted(by: Self.queueOrder), unreadable)
    }

    /// One sentence for the existing notice surfaces.
    static func unreadableTakesNotice(_ count: Int) -> String {
        count == 1
            ? "1 take could not be read and is not shown."
            : "\(count) takes could not be read and are not shown."
    }

    private static func queueOrder(_ lhs: TakeRecord, _ rhs: TakeRecord) -> Bool {
        (lhs.execution.queuedAt, lhs.id.uuidString) < (rhs.execution.queuedAt, rhs.id.uuidString)
    }
}
