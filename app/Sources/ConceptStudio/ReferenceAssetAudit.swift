import AVFoundation
import ConceptCore
import CoreGraphics
import Foundation
import Vision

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

struct FaceInspection: Equatable, Sendable {
    let faceCount: Int
    let angle: FaceAngleBucket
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
        inspect(for: imageURL).angle
    }

    static func inspect(for imageURL: URL) -> FaceInspection {
        guard !Sources.isVideo(Sources.suffix(of: imageURL.lastPathComponent)),
              let cgImage = try? SFaceRecognizer.image(imageURL) else {
            return FaceInspection(faceCount: 0, angle: .unknown)
        }
        let rectangles = VNDetectFaceRectanglesRequest()
        rectangles.revision = VNDetectFaceRectanglesRequestRevision3
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([rectangles])) != nil,
              let observations = rectangles.results else {
            return FaceInspection(faceCount: 0, angle: .unknown)
        }
        guard observations.count == 1, let face = observations.first else {
            return FaceInspection(faceCount: observations.count, angle: .unknown)
        }
        let landmarks = VNDetectFaceLandmarksRequest()
        landmarks.revision = VNDetectFaceLandmarksRequestRevision3
        landmarks.inputFaceObservations = [face]
        _ = try? handler.perform([landmarks])
        let size = CGSize(width: cgImage.width, height: cgImage.height)
        if let marked = landmarks.results?.first?.landmarks,
           let points = extractFivePoints(marked, size: size) {
            let angle = classifyAngle(fivePoints: points, yawRadians: face.yaw?.doubleValue)
            return FaceInspection(faceCount: 1, angle: angle)
        }
        if let yaw = face.yaw?.doubleValue {
            return FaceInspection(faceCount: 1, angle: classifyAngle(fivePoints: [], yawRadians: yaw))
        }
        return FaceInspection(faceCount: 1, angle: .unknown)
    }

    /// Lightweight local Vision check for whether a still picture shows a person or face.
    /// Used strictly for non-blocking outfit (wearer) and location (empty-plate) advisories.
    static func detectHumanOrFace(in imageURL: URL) -> Bool {
        guard !Sources.isVideo(Sources.suffix(of: imageURL.lastPathComponent)),
              let cgImage = try? SFaceRecognizer.image(imageURL) else { return false }
        let faces = VNDetectFaceRectanglesRequest()
        faces.revision = VNDetectFaceRectanglesRequestRevision3
        let humans = VNDetectHumanRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([faces, humans])) != nil else { return false }
        let hasFace = !(faces.results?.isEmpty ?? true)
        let hasHuman = humans.results?.contains(where: { $0.confidence >= 0.5 }) ?? false
        return hasFace || hasHuman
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
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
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

// MARK: - StudioAssistant RefPack Text Helper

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
    func writeRefPackDescription(
        name: String,
        role: RefPackRole,
        userNotes: String = "",
        sampleURLs: [URL],
        audioURL: URL? = nil,
        traitsHint: [String] = []
    ) async throws -> String {
        let notes = userNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        var content: [UserContent] = []
        let hasVisual = try Self.attachReferenceMedia(sampleURLs: sampleURLs, audioURL: audioURL, into: &content)
        let preserveViews = [.character, .outfit, .location, .item].contains(role)
        if preserveViews, !hasVisual {
            throw StudioError.message("Add a readable picture or video so the captioner can inspect this reference.")
        }
        guard !content.isEmpty else {
            throw StudioError.message(
                "Add at least one picture, video, or audio clip so the captioner can inspect the RefPack media."
            )
        }
        if demo {
            if !notes.isEmpty { return notes }
            let traits = traitsHint.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !traits.isEmpty { return traits.joined(separator: "; ") + "." }
            return "\(role.displayName) reference showing \(name)."
        }
        let stage = StructuredStage<ReferenceDescriptionDraft>(
            name: "RefPack description",
            endpoint: endpoint,
            schemaName: "ReferenceDescriptionDraft",
            schema: ReferenceDescriptionDraft.schema
        )
        var headerLines = [
            "Reference name: \(name)",
            "RefPack role: \(role.rawValue) (\(role.displayName))",
        ]
        if !traitsHint.isEmpty {
            headerLines.append("Key traits: \(traitsHint.joined(separator: "; "))")
        }
        if !notes.isEmpty {
            headerLines.append("User notes to rewrite:\n\(notes)")
        } else {
            headerLines.append("User notes: none — write the RefPack description from scratch from the media.")
        }
        content.insert(.text(headerLines.joined(separator: "\n")), at: 0)
        let roleRule = Self.roleRule(for: role)
        let modeRule: String = if preserveViews {
            """
            Write preservation instructions \(notes.isEmpty ? "from scratch" : "from the user's notes"). \
            Let the pictures supply the details. Say what each view guides only when that view is visible. \
            Never assume a missing view or infer details from names, filenames or audio. Avoid a visual inventory.
            Keep every explicit factual detail and direction from the user's notes and key traits. \
            Express deliberate changes as directions. Do not present them as observations.
            """
        } else {
            (notes.isEmpty
                ? "Write the description from scratch directly from what is visible or audible in the attached media."
                : "Rewrite the user's notes into clean RefPack prose. Keep every explicit factual detail from the "
                + "user's notes that the media does not contradict (such as real-world scale, dimensions, materials, "
                + "or fixed traits), and ground visible or audible details in the attached media.")
                + " Describe only what is present in the media or stated in the user's notes. "
                + "Never contradict the media or invent unstated biography."
        }
        let instructions = """
        Write a concise 1–2 sentence MiniMax H3 RefPack description that will be reused automatically in shot \
        prompts whenever this RefPack is attached.
        \(modeRule)
        \(roleRule)
        Rules:
        - Do not include tags like <Subject 1> or <Picture 1>, role labels ("Outfit 1"), or file/slug names.
        - Output plain factual prose ready to drop into a Ref2VA subject_definitions block.
        """
        let reply = try await stage.run(instructions: instructions, messages: [.user(content)])
        return reply.output.description.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func attachReferenceMedia(
        sampleURLs: [URL],
        audioURL: URL?,
        into content: inout [UserContent]
    ) throws -> Bool {
        var imageCount = 0
        var videoCount = 0
        for url in sampleURLs {
            let suffix = Sources.suffix(of: url.lastPathComponent)
            if Sources.isVideo(suffix) {
                guard videoCount < 2 else { continue }
                let data = try Data(contentsOf: url)
                let part = try MediaInput.content(data: data, suffix: suffix)
                content.append(.text("Reference video \(url.lastPathComponent):"))
                content.append(part)
                videoCount += 1
            } else if Sources.isAudio(suffix) {
                let data = try Data(contentsOf: url)
                let part = try MediaInput.content(data: data, suffix: suffix)
                content.append(.text("Reference audio \(url.lastPathComponent):"))
                content.append(part)
            } else {
                guard imageCount < 4 else { continue }
                if let thumb = try? Self.thumbnail(url, maxPixels: 512) {
                    content.append(.text("Reference picture \(url.lastPathComponent):"))
                    content.append(thumb)
                    imageCount += 1
                }
            }
        }
        if let audioURL, !sampleURLs.contains(audioURL) {
            let suffix = Sources.suffix(of: audioURL.lastPathComponent)
            let data = try Data(contentsOf: audioURL)
            let part = try MediaInput.content(data: data, suffix: suffix.isEmpty ? ".wav" : suffix)
            content.append(.text("Reference audio \(audioURL.lastPathComponent):"))
            content.append(part)
        }
        return imageCount + videoCount > 0
    }

    private static func roleRule(for role: RefPackRole) -> String {
        switch role {
        case .character:
            "Preserve the person's appearance and natural proportions as shown. Use portraits for facial "
                + "identity and full-length views for physique when available. Do not infer or list physical traits "
                + "unless explicitly supplied. Ignore clothing and background unless requested."
        case .subject:
            "Describe only the creature or subject's invariant visual traits visible in the pictures "
                + "(silhouette, proportions, coloring, markings, texture, anatomy). Ignore backdrops and lighting."
        case .outfit:
            "Transfer only the clothing and accessories shown to the intended wearer. Keep the wearer's "
                + "own identity and body proportions. Use full views for the ensemble and detail views for cut, "
                + "construction, fabric and colours when available."
        case .location:
            "Preserve the referenced architecture, spatial relationships, furnishings and surface materials. "
                + "Use wide views for layout and close views for materials when available. Avoid naming a new "
                + "setting or adding people, lighting, weather or time of day unless requested."
        case .item:
            "Preserve the object's shape, construction, proportions and surface appearance. Use whole-object "
                + "views for shape and detail views for surface finish when available. Exclude hands and backdrops."
        case .style:
            "Describe only the visual aesthetic visible in the pictures (medium, palette, texture, grain, lens "
                + "look). Never describe specific characters or story."
        case .motion, .video:
            "Describe the physical action, movement cadence, and framing of the reference clip."
        case .audio:
            "Describe the vocal timbre, cadence, or sonic texture of the audio reference."
        case .reference:
            "Describe only the invariant visual subject clearly shown in the reference media."
        }
    }

    func draftReferenceDescription(
        concept: Concept,
        role: RefPackRole,
        sampleURLs: [URL],
        audioURL: URL? = nil,
        userNotes: String = ""
    ) async throws -> String {
        try await writeRefPackDescription(
            name: concept.trigger,
            role: role,
            userNotes: userNotes,
            sampleURLs: sampleURLs,
            audioURL: audioURL,
            traitsHint: concept.traitsToLearn
        )
    }
}
