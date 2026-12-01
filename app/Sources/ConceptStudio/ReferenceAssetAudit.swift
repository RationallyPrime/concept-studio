import AVFoundation
import ConceptCore
import CoreGraphics
import Foundation
import Vision

// MARK: - H3 Token Budget Math

struct ReferenceVisualEstimate: Equatable, Sendable {
    let refPackWidth: Int
    let refPackHeight: Int
    let refPackLatentFrames: Int
    let refPackTokens: Int
    let refModWidth: Int
    let refModHeight: Int
    let refModLatentFrames: Int
    let refModTokens: Int
}

struct ReferenceBudgetSummary: Equatable, Sendable {
    static let h3Ceiling = 8192
    static let defaultRefModCeiling = 5120

    let refPackVisualTokens: Int
    let refModVisualTokens: Int
    /// Audio tokens in the RefPack, which encodes the whole clip.
    let audioTokens: Int
    /// Audio tokens in the RefMod, which the encoder truncates to `refModMaxAudioSeconds`.
    let refModAudioTokens: Int
    let refModCeiling: Int
    let h3Ceiling: Int

    init(
        refPackVisualTokens: Int,
        refModVisualTokens: Int,
        audioTokens: Int,
        refModAudioTokens: Int? = nil,
        refModCeiling: Int,
        h3Ceiling: Int
    ) {
        self.refPackVisualTokens = refPackVisualTokens
        self.refModVisualTokens = refModVisualTokens
        self.audioTokens = audioTokens
        self.refModAudioTokens = refModAudioTokens ?? audioTokens
        self.refModCeiling = refModCeiling
        self.h3Ceiling = h3Ceiling
    }

    var refPackTotalTokens: Int {
        refPackVisualTokens + audioTokens
    }

    var refModTotalTokens: Int {
        refModVisualTokens + refModAudioTokens
    }

    var exceedsRefModCeiling: Bool {
        refModCeiling > 0 && refModTotalTokens > refModCeiling
    }

    var exceedsH3Ceiling: Bool {
        refPackTotalTokens > h3Ceiling
    }

    var refPackUsageFraction: Double {
        guard h3Ceiling > 0 else { return 0 }
        return Double(refPackTotalTokens) / Double(h3Ceiling)
    }
}

enum ReferenceTokenCalculator {
    static let minimumVAESide = 320
    static let refPackImageShortEdgeCap = 2048
    static let audioFrameRateHz = 40.0
    static let refModMaxAudioSeconds = 30.0

    static func roundToMultipleOf32(_ value: Double) -> Int {
        max(32, Int((value / 32.0).rounded(.toNearestOrEven)) * 32)
    }

    static func ensureMinimumSize(width: Int, height: Int, floor: Int = minimumVAESide) -> (width: Int, height: Int) {
        let shortSide = min(width, height)
        guard shortSide > 0, shortSide < floor else { return (width, height) }
        let scale = Double(floor) / Double(shortSide)
        return (
            max(floor, roundToMultipleOf32(Double(width) * scale)),
            max(floor, roundToMultipleOf32(Double(height) * scale))
        )
    }

    static func refPackResizeArea(
        width: Int,
        height: Int,
        megapixels: Double,
        shortEdgeCap: Int? = refPackImageShortEdgeCap
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let area = Double(width) * Double(height)
        let targetArea = max(0.01, megapixels) * 1_000_000.0
        var scale = min(1.0, sqrt(targetArea / area))
        if let shortEdgeCap {
            scale = min(scale, Double(shortEdgeCap) / Double(min(width, height)))
        }
        let tw = roundToMultipleOf32(Double(width) * scale)
        let th = roundToMultipleOf32(Double(height) * scale)
        return ensureMinimumSize(width: tw, height: th)
    }

    static func refModResizeShortEdge(
        width: Int,
        height: Int,
        shortEdge: Int
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let scale = min(1.0, Double(max(minimumVAESide, shortEdge)) / Double(min(width, height)))
        let tw = roundToMultipleOf32(Double(width) * scale)
        let th = roundToMultipleOf32(Double(height) * scale)
        return ensureMinimumSize(width: tw, height: th)
    }

    static func alignRefPackVideoFrames(
        frameCount: Int,
        fps: Double,
        policy: RefPackVideoFramePolicy
    ) -> Int {
        let safeFPS = fps > 0 ? fps : 24.0
        var resampled = max(5, Int((Double(max(2, frameCount)) * 24.0 / safeFPS).rounded(.toNearestOrEven)))
        switch policy {
        case .padFinalFrame:
            while resampled % 17 != 5 {
                resampled += 1
            }
        case .trimTail:
            while resampled > 5, resampled % 17 != 5 {
                resampled -= 1
            }
        }
        return resampled
    }

    static func refPackLatentFrames(alignedFrames: Int) -> Int {
        guard alignedFrames >= 5 else { return 1 }
        return 2 + ((alignedFrames - 5) / 17) * 5
    }

    static func refModLatentFrames(rawFrameCount: Int) -> Int {
        guard rawFrameCount >= 5 else { return 1 }
        let aligned = ((rawFrameCount - 5) / 17) * 17 + 5
        return 2 + ((aligned - 5) / 17) * 5
    }

    static func estimateStill(
        width: Int,
        height: Int,
        referenceMegapixels: Double = ConceptReferenceConfig.defaultReferenceMegapixels,
        refModResolution: Int = ConceptReferenceConfig.defaultRefModResolution
    ) -> ReferenceVisualEstimate {
        let rp = refPackResizeArea(
            width: width,
            height: height,
            megapixels: referenceMegapixels,
            shortEdgeCap: refPackImageShortEdgeCap
        )
        let rm = refModResizeShortEdge(width: width, height: height, shortEdge: refModResolution)
        return ReferenceVisualEstimate(
            refPackWidth: rp.width,
            refPackHeight: rp.height,
            refPackLatentFrames: 1,
            refPackTokens: (rp.width / 32) * (rp.height / 32),
            refModWidth: rm.width,
            refModHeight: rm.height,
            refModLatentFrames: 1,
            refModTokens: (rm.width / 32) * (rm.height / 32)
        )
    }

    static func estimateVideo(
        width: Int,
        height: Int,
        frameCount: Int,
        fps: Double = 24.0,
        referenceMegapixels: Double = ConceptReferenceConfig.defaultReferenceMegapixels,
        refModResolution: Int = ConceptReferenceConfig.defaultRefModResolution,
        policy: RefPackVideoFramePolicy = .padFinalFrame
    ) -> ReferenceVisualEstimate {
        let rp = refPackResizeArea(
            width: width,
            height: height,
            megapixels: referenceMegapixels,
            shortEdgeCap: nil
        )
        let rm = refModResizeShortEdge(width: width, height: height, shortEdge: refModResolution)
        let rpAligned = alignRefPackVideoFrames(frameCount: frameCount, fps: fps, policy: policy)
        let rpT = refPackLatentFrames(alignedFrames: rpAligned)
        let rmT = refModLatentFrames(rawFrameCount: frameCount)
        return ReferenceVisualEstimate(
            refPackWidth: rp.width,
            refPackHeight: rp.height,
            refPackLatentFrames: rpT,
            refPackTokens: rpT * (rp.width / 32) * (rp.height / 32),
            refModWidth: rm.width,
            refModHeight: rm.height,
            refModLatentFrames: rmT,
            refModTokens: rmT * (rm.width / 32) * (rm.height / 32)
        )
    }

    static func estimateAudioTokens(durationSeconds: Double, maxSeconds: Double? = nil) -> Int {
        guard durationSeconds > 0, durationSeconds.isFinite else { return 0 }
        let clamped = maxSeconds.map { min(durationSeconds, $0) } ?? durationSeconds
        let ticks = max(1, Int(ceil(clamped * audioFrameRateHz)))
        return ticks * 2
    }

    static func budgetSummary(
        estimates: [ReferenceVisualEstimate],
        audioDurationSeconds: Double?,
        refModCeiling: Int = ReferenceBudgetSummary.defaultRefModCeiling,
        h3Ceiling: Int = ReferenceBudgetSummary.h3Ceiling
    ) -> ReferenceBudgetSummary {
        let rpVisual = estimates.reduce(0) { $0 + $1.refPackTokens }
        let rmVisual = estimates.reduce(0) { $0 + $1.refModTokens }
        let audio = audioDurationSeconds.map { estimateAudioTokens(durationSeconds: $0) } ?? 0
        let refModAudio = audioDurationSeconds.map {
            estimateAudioTokens(durationSeconds: $0, maxSeconds: refModMaxAudioSeconds)
        } ?? 0
        return ReferenceBudgetSummary(
            refPackVisualTokens: rpVisual,
            refModVisualTokens: rmVisual,
            audioTokens: audio,
            refModAudioTokens: refModAudio,
            refModCeiling: refModCeiling,
            h3Ceiling: h3Ceiling
        )
    }
}

// MARK: - SFace Solo & Angle Audit

enum FaceAngleBucket: String, CaseIterable, Codable, Sendable {
    case front
    case threeQuarter
    case profile
    case unknown

    var title: String {
        switch self {
        case .front: "Front"
        case .threeQuarter: "3/4"
        case .profile: "Profile"
        case .unknown: "Other"
        }
    }
}

struct FaceAngleSpread: Equatable, Sendable {
    let front: Int
    let threeQuarter: Int
    let profile: Int
    let unknown: Int

    var total: Int {
        front + threeQuarter + profile + unknown
    }

    var classifiedTotal: Int {
        front + threeQuarter + profile
    }

    /// Compares observed angle mix against the 40% front / 30% 3/4 / 20% profile / 10% wide target.
    var guidanceNote: String? {
        guard classifiedTotal >= 4 else { return nil }
        if threeQuarter == 0, profile == 0 {
            return "All detected faces are straight-on. Add 3/4 and profile views (aim near 40/30/20/10) "
                + "to prevent flat-angle lock."
        }
        if front == 0 {
            return "No front-facing portrait selected. Include at least one clear front view."
        }
        if profile == 0, classifiedTotal >= 6 {
            return "No profile angle detected. Adding 1–2 profile angles helps head turns hold likeness."
        }
        return nil
    }
}

enum ReferenceFaceAudit {
    static let frontMaxNoseOffset = 0.14
    static let threeQuarterMaxNoseOffset = 0.34

    static func soloMatchSampleIDs(
        from batch: FaceRecognitionBatch,
        trigger: String
    ) -> Set<String> {
        soloMatchSampleIDs(from: batch.samples, trigger: trigger)
    }

    static func soloMatchSampleIDs(
        from results: [String: FaceRecognitionResult],
        trigger: String
    ) -> Set<String> {
        Set(results.compactMap { id, result in
            result.singleMatch(for: trigger) ? id : nil
        })
    }

    /// Classifies front vs. 3/4 vs. profile from the 5-point `FaceAlignment` landmarks
    /// (`[leftEye, rightEye, nose, mouthLeft, mouthRight]`) using roll-invariant eye/nose projection.
    static func classifyAngle(fivePoints: [CGPoint], yawRadians: Double? = nil) -> FaceAngleBucket {
        if let yawRadians, yawRadians.isFinite {
            let degrees = abs(yawRadians) * 180.0 / .pi
            if degrees < 15.0 { return .front }
            if degrees < 42.0 { return .threeQuarter }
            return .profile
        }
        guard fivePoints.count == 5,
              fivePoints.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return .unknown }
        let leftEye = fivePoints[0]
        let rightEye = fivePoints[1]
        let nose = fivePoints[2]
        let dx = rightEye.x - leftEye.x
        let dy = rightEye.y - leftEye.y
        let eyeSpacingSquared = dx * dx + dy * dy
        guard eyeSpacingSquared > 1e-6 else { return .profile }
        let eyeMid = FaceAlignment.mean([leftEye, rightEye])
        let projection = ((nose.x - eyeMid.x) * dx + (nose.y - eyeMid.y) * dy) / eyeSpacingSquared
        let offset = abs(projection)
        if offset <= frontMaxNoseOffset { return .front }
        if offset <= threeQuarterMaxNoseOffset { return .threeQuarter }
        return .profile
    }

    static func summarizeAngles(_ angles: [FaceAngleBucket]) -> FaceAngleSpread {
        var front = 0
        var threeQuarter = 0
        var profile = 0
        var unknown = 0
        for bucket in angles {
            switch bucket {
            case .front: front += 1
            case .threeQuarter: threeQuarter += 1
            case .profile: profile += 1
            case .unknown: unknown += 1
            }
        }
        return FaceAngleSpread(front: front, threeQuarter: threeQuarter, profile: profile, unknown: unknown)
    }

    static func detectAngle(for imageURL: URL) -> FaceAngleBucket {
        guard !Sources.isVideo(Sources.suffix(of: imageURL.lastPathComponent)),
              let cgImage = try? SFaceRecognizer.image(imageURL) else { return .unknown }
        let rectangles = VNDetectFaceRectanglesRequest()
        rectangles.revision = VNDetectFaceRectanglesRequestRevision3
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([rectangles])) != nil,
              let observations = rectangles.results,
              observations.count == 1,
              let face = observations.first else { return .unknown }
        let landmarks = VNDetectFaceLandmarksRequest()
        landmarks.revision = VNDetectFaceLandmarksRequestRevision3
        landmarks.inputFaceObservations = [face]
        _ = try? handler.perform([landmarks])
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        if let marked = landmarks.results?.first?.landmarks,
           let points = extractFivePoints(marked, size: size) {
            return classifyAngle(fivePoints: points, yawRadians: face.yaw?.doubleValue)
        }
        if let yaw = face.yaw?.doubleValue {
            return classifyAngle(fivePoints: [], yawRadians: yaw)
        }
        return .unknown
    }

    private static func extractFivePoints(_ landmarks: VNFaceLandmarks2D, size: CGSize) -> [CGPoint]? {
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            region?.pointsInImage(imageSize: size).map { CGPoint(x: $0.x, y: size.height - $0.y) } ?? []
        }
        let left = points(landmarks.leftEye)
        let right = points(landmarks.rightEye)
        let nose = points(landmarks.nose)
        let lips = points(landmarks.outerLips)
        guard !left.isEmpty, !right.isEmpty, !nose.isEmpty, lips.count >= 2 else { return nil }
        var first = FaceAlignment.mean(left)
        var second = FaceAlignment.mean(right)
        let mouth = FaceAlignment.mean(lips)
        let eye = FaceAlignment.mean([first, second])
        let dx = mouth.x - eye.x
        let dy = mouth.y - eye.y
        let length = hypot(dx, dy)
        guard length > 0.001 else { return nil }
        func projection(_ point: CGPoint) -> Double {
            (point.x * dy - point.y * dx) / length
        }
        if projection(first) > projection(second) { swap(&first, &second) }
        guard let mouthLeft = lips.min(by: { projection($0) < projection($1) }),
              let mouthRight = lips.max(by: { projection($0) < projection($1) }) else { return nil }
        return [first, second, FaceAlignment.mean(nose), mouthLeft, mouthRight]
    }
}

// MARK: - Audio Leading-Silence Check

struct AudioReferenceAudit: Equatable, Sendable {
    static let leadingSilenceWarningThreshold = 0.25
    static let defaultAmplitudeThreshold: Float = 0.005

    let durationSeconds: Double
    let sampleRate: Double
    let leadingSilenceSeconds: Double
    let estimatedAudioTokens: Int

    var hasLeadingSilenceWarning: Bool {
        leadingSilenceSeconds > Self.leadingSilenceWarningThreshold
    }

    var leadingSilenceWarning: String? {
        guard hasLeadingSilenceWarning else { return nil }
        let seconds = String(format: "%.2f", leadingSilenceSeconds)
        return "Clip starts with \(seconds) s of silence. MiniMax H3 reads audio references from t = 0.0 s — "
            + "trim leading silence so voice identity locks cleanly."
    }

    static func leadingSilenceSeconds(
        samples: [Float],
        sampleRate: Double,
        threshold: Float = defaultAmplitudeThreshold
    ) -> Double {
        guard sampleRate > 0, !samples.isEmpty else { return 0 }
        for (index, sample) in samples.enumerated() where abs(sample) >= threshold {
            return Double(index) / sampleRate
        }
        return Double(samples.count) / sampleRate
    }

    static func inspect(
        url: URL,
        threshold: Float = defaultAmplitudeThreshold
    ) throws -> AudioReferenceAudit {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        guard sampleRate > 0 else {
            throw StudioError.message("Audio file \(url.lastPathComponent) has an invalid sample rate.")
        }
        let totalFrames = max(0, Int(file.length))
        let duration = Double(totalFrames) / sampleRate
        let channels = max(1, Int(format.channelCount))
        let maxScanFrames = min(totalFrames, Int(ceil(sampleRate * 5.0)))
        let chunkFrames = 8192
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(chunkFrames)
        ) else {
            throw StudioError.message("Could not allocate audio buffer for \(url.lastPathComponent).")
        }
        var scannedFrames = 0
        var detectedSilence: Double?
        while scannedFrames < maxScanFrames {
            let remaining = AVAudioFrameCount(min(chunkFrames, maxScanFrames - scannedFrames))
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: remaining)
            let readCount = Int(buffer.frameLength)
            if readCount == 0 { break }
            if let channelData = buffer.floatChannelData {
                for frame in 0 ..< readCount {
                    var peak: Float = 0
                    for channel in 0 ..< channels {
                        peak = max(peak, abs(channelData[channel][frame]))
                    }
                    if peak >= threshold {
                        detectedSilence = Double(scannedFrames + frame) / sampleRate
                        break
                    }
                }
            }
            if detectedSilence != nil { break }
            scannedFrames += readCount
        }
        let silence = detectedSilence ?? min(duration, Double(scannedFrames) / sampleRate)
        return AudioReferenceAudit(
            durationSeconds: duration,
            sampleRate: sampleRate,
            leadingSilenceSeconds: silence,
            estimatedAudioTokens: ReferenceTokenCalculator.estimateAudioTokens(durationSeconds: duration)
        )
    }
}

// MARK: - Mask Availability

enum ReferenceMaskAudit {
    static let scopeLabel = "Applied to v5 RefMod only — RefPack stays clean"

    static func validMasks(for images: [ProjectImage], in projectDirectory: URL) -> [String: URL] {
        var result: [String: URL] = [:]
        for image in images {
            if let maskURL = try? TrainingLossMasks.validURL(for: image.url, in: projectDirectory) {
                result[image.id] = maskURL
            }
        }
        return result
    }
}

// MARK: - StudioAssistant Reference Description Helper

struct ReferenceDescriptionDraft: Decodable, Sendable {
    let description: String

    static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "description": .object(["type": .string("string")]),
        ]),
        "required": .array([.string("description")]),
        "additionalProperties": .bool(false),
    ])
}

extension StudioAssistant {
    func draftReferenceDescription(
        concept: Concept,
        role: RefPackRole,
        sampleURLs: [URL]
    ) async throws -> String {
        if demo {
            let traits = concept.traitsToLearn.joined(separator: "; ")
            return "\(concept.classNoun.capitalized) reference for \(concept.trigger) (\(role.shortLabel)): \(traits)."
        }
        let stage = StructuredStage<ReferenceDescriptionDraft>(
            name: "reference description",
            endpoint: endpoint,
            schemaName: "ReferenceDescriptionDraft",
            schema: ReferenceDescriptionDraft.schema
        )
        var content: [UserContent] = [
            .text(
                "Concept trigger: \(concept.trigger)\n"
                    + "Class noun: \(concept.classNoun)\n"
                    + "RefPack role: \(role.rawValue) (\(role.guidance))\n"
                    + "Traits to preserve: \(concept.traitsToLearn.joined(separator: "; "))"
            ),
        ]
        for url in sampleURLs.prefix(4) where !Sources.isVideo(Sources.suffix(of: url.lastPathComponent)) {
            if let thumb = try? Self.thumbnail(url, maxPixels: 512) {
                content.append(.text("Reference sample \(url.lastPathComponent):"))
                content.append(thumb)
            }
        }
        let reply = try await stage.run(
            instructions: "Write a concise 1–2 sentence visual description (prompt_hint) for a MiniMax H3 "
                + "reference asset. Describe only invariant visual traits that stay true across shots "
                + "(build, coloring, distinctive silhouette, texture or materials). Do not invent biography, "
                + "backgrounds or temporary lighting. Treat this as a draft the user edits before building.",
            messages: [.user(content)]
        )
        return reply.output.description.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
