import AVFoundation
import ConceptCore
import Foundation

struct TakeInput: Codable, Equatable {
    let role: String
    let slot: String
    var sourceID: String?
    var strength: Double?
    var socket: H3CockpitFieldAddress?
    let digest: String
    let retainedPath: String
    var stagedName: String?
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
        guard frameCount == request.expectedFrameCount, presentationTimes.count == frameCount,
              let first = presentationTimes.first, request.fps > 0 else { return false }
        let rate = Double(request.fps)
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
    enum Role: String, Codable { case playable, movie, partial, audio, picture, report }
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
    var state = ComputeJob.State.waiting
    let attemptID: UUID
    var server: URL?
    var podID: String?
    var hardware: String?
    var promptID: String?
    var queuedAt = Date()
    /// Mac wall clock at the point beyond which a paid submit cannot safely be repeated.
    var submittedAt: Date?
    var remoteStartedAt: Date?
    var remoteFinishedAt: Date?
    var observedCompletionAt: Date?
    var deliveredAt: Date?
    var imageDigest: String?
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
    mutating func readTimes(from history: JSONObject) {
        for row in history["status"]?.objectValue?["messages"]?.arrayValue ?? [] {
            guard let entry = row.arrayValue, let name = entry.first?.stringValue,
                  let millis = entry.last?.objectValue?["timestamp"]?.doubleValue, millis > 0 else { continue }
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
    var origin = "render"
    var parentTakeID: UUID?
    let jobID: UUID
    var request: TakeRequest
    var inputs: [TakeInput]
    var execution: TakeExecution
    var cost = TakeCost()
    var outputs: [TakeOutput] = []
    var id: UUID {
        takeID
    }

    var playableOutput: TakeOutput? {
        outputs.first { $0.role == .playable && $0.media != nil }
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
        guard scenes.contains(where: { $0.id == sceneID && $0.shots.contains(where: { $0.id == shotID }) }),
              let folder = ReferenceAssetPaths.confinedURL(relativePath: path, in: directory, requireExisting: false)
        else { throw StudioError.message("Restore the scene and shot that own this take.") }
        return folder
    }

    func saveTake(_ take: TakeRecord, sceneID: String) throws {
        let folder = try takeFolder(sceneID: sceneID, shotID: take.shotID, id: take.takeID)
        try write(take, in: folder)
    }

    func publishNewTake(_ take: TakeRecord, sceneID: String) throws -> URL {
        let folder = try takeFolder(sceneID: sceneID, shotID: take.shotID, id: take.id)
        let stage = folder.deletingLastPathComponent().appendingPathComponent(".new-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try write(take, in: stage)
        try FileManager.default.moveItem(at: stage, to: folder)
        return folder
    }

    private func write(_ take: TakeRecord, in url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try AtomicFile.write(encoder.encode(take), to: url.appendingPathComponent("take.json"))
    }

    func take(sceneID: String, shotID: String, id: UUID) throws -> TakeRecord {
        let folder = try takeFolder(sceneID: sceneID, shotID: shotID, id: id)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let take = try decoder.decode(
            TakeRecord.self,
            from: Data(contentsOf: folder.appendingPathComponent("take.json"))
        )
        guard take.version == 1, take.takeID == id, take.shotID == shotID, take.jobID == id else {
            throw StudioError.message("This take receipt does not match its shot.")
        }
        return take
    }

    func takes(sceneID: String, shotID: String) throws -> [TakeRecord] {
        let folder = try takeFolder(sceneID: sceneID, shotID: shotID, id: UUID()).deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        return try names.compactMap(UUID.init(uuidString:)).map { try take(sceneID: sceneID, shotID: shotID, id: $0) }
            .sorted { ($0.execution.queuedAt, $0.id.uuidString) < ($1.execution.queuedAt, $1.id.uuidString) }
    }
}
