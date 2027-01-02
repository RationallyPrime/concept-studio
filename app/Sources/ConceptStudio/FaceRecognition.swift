import Foundation
import Vision

enum FaceMatchBand: String, Codable, Sendable {
    case match, needsReview, noMatch

    var title: String {
        switch self {
        case .match: "Match"
        case .needsReview: "Needs review"
        case .noMatch: "No match"
        }
    }
}

/// The measured starting points live together so a new calibration changes one policy.
struct FaceRecognitionPolicy: Sendable {
    var matchThreshold: Float = 0.39
    var reviewThreshold: Float = 0.33
    var maximumRollDegrees: Double = 35
    var minimumEyeSpacingRatio: Double = 0.2
    var minimumReferencePixels: Double = 100
    var minimumReferenceQuality: Float = 0.3

    func band(similarity: Float, reviewReason: String? = nil) -> FaceMatchBand {
        guard reviewReason == nil, similarity.isFinite else { return .needsReview }
        if similarity > matchThreshold { return .match }
        return similarity > reviewThreshold ? .needsReview : .noMatch
    }
}

struct FaceIdentityScore: Equatable, Sendable {
    var trigger: String
    var similarity: Float
    var band: FaceMatchBand
}

struct RecognizedFace: Equatable, Sendable {
    /// Vision coordinates: normalized, origin at the bottom left.
    var box: CGRect
    var scores: [FaceIdentityScore]
    var reviewReason: String?

    var match: FaceIdentityScore? {
        let matches = scores.filter { $0.band == .match }
        return reviewReason == nil && matches.count == 1 ? matches.first : nil
    }
}

struct FaceRecognitionResult: Equatable, Sendable {
    var faces: [RecognizedFace] = []
    var reviewReason: String?

    func singleMatch(for trigger: String) -> Bool {
        reviewReason == nil && faces.count == 1 && faces.first?.match?.trigger == trigger
    }

    /// Every sampled frame must support the same identity bands. A strong frame never hides a disagreement.
    static func clip(_ frames: [FaceRecognitionResult]) -> FaceRecognitionResult {
        guard !frames.isEmpty, frames.allSatisfy({
            $0.reviewReason == nil && $0.faces.count == 1 && $0.faces[0].reviewReason == nil
        }) else {
            return FaceRecognitionResult(reviewReason: "A sampled frame does not show one clear face.")
        }
        let faces = frames.map { $0.faces[0] }
        let scores = faces.map { $0.scores.sorted { $0.trigger < $1.trigger } }
        guard let first = scores.first, !first.isEmpty, scores.allSatisfy({ sample in
            sample.count == first.count && zip(sample, first).allSatisfy {
                $0.similarity.isFinite && $0.trigger == $1.trigger && $0.band == $1.band
            }
        }) else {
            return FaceRecognitionResult(reviewReason: "Sampled frames disagree about who is present.")
        }
        var combined = first
        for index in combined.indices {
            let values = scores.map { $0[index].similarity }
            // Show the weakest match or strongest negative/review score actually observed, never an average.
            combined[index].similarity = combined[index].band == .match ? values.min()! : values.max()!
        }
        combined.sort { $0.similarity > $1.similarity }
        return FaceRecognitionResult(faces: [RecognizedFace(box: faces[0].box, scores: combined)])
    }

    var summary: String {
        if let reviewReason { return "Needs review · \(reviewReason)" }
        return faces.enumerated().map { index, face in
            if let reason = face.reviewReason { return "Face \(index + 1): Needs review · \(reason)" }
            let scores = face.scores.map {
                "\($0.trigger): \($0.band.title) (\(String(format: "%.3f", $0.similarity)))"
            }.joined(separator: ", ")
            return "Face \(index + 1): \(scores)"
        }.joined(separator: "\n")
    }
}

struct FaceRecognitionBatch: Sendable {
    var samples: [String: FaceRecognitionResult]
    var referenceWarnings: [String: [String]]
}

/// An orientation-preserving least-squares similarity transform, equivalent to the
/// five-point Umeyama alignment used in the measured SFace experiment.
struct FaceAlignment: Sendable {
    static let template = [
        CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366), CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041),
    ]

    var a: Double
    var b: Double
    var x: Double
    var y: Double

    init(points: [CGPoint], target: [CGPoint] = Self.template) throws {
        guard points.count == 5, target.count == 5,
              (points + target).allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            throw StudioError.message("The face landmarks cannot be aligned. Review this photo manually.")
        }
        let sourceMean = Self.mean(points), targetMean = Self.mean(target)
        var denominator = 0.0, real = 0.0, imaginary = 0.0
        for (source, destination) in zip(points, target) {
            let sx = source.x - sourceMean.x, sy = source.y - sourceMean.y
            let dx = destination.x - targetMean.x, dy = destination.y - targetMean.y
            denominator += sx * sx + sy * sy
            real += sx * dx + sy * dy
            imaginary += sx * dy - sy * dx
        }
        guard denominator > 0.0001 else {
            throw StudioError.message("The face landmarks overlap. Review this photo manually.")
        }
        a = real / denominator
        b = imaginary / denominator
        x = targetMean.x - a * sourceMean.x + b * sourceMean.y
        y = targetMean.y - b * sourceMean.x - a * sourceMean.y
        guard a * a + b * b > 0.000001 else {
            throw StudioError.message("The face landmarks have collapsed. Review this photo manually.")
        }
    }

    /// Both eyes, the nose and the corners of the mouth, left to right as the face is turned, from the top left
    /// of the picture. Nil when a part was not found.
    static func fivePoints(_ landmarks: VNFaceLandmarks2D?, size: CGSize) -> [CGPoint]? {
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            region?.pointsInImage(imageSize: size).map { CGPoint(x: $0.x, y: size.height - $0.y) } ?? []
        }
        let left = points(landmarks?.leftEye), right = points(landmarks?.rightEye)
        let nose = points(landmarks?.nose), lips = points(landmarks?.outerLips)
        guard !left.isEmpty, !right.isEmpty, !nose.isEmpty, lips.count >= 2 else { return nil }
        var first = FaceAlignment.mean(left), second = FaceAlignment.mean(right)
        let mouth = FaceAlignment.mean(lips), eye = FaceAlignment.mean([first, second])
        let dx = mouth.x - eye.x, dy = mouth.y - eye.y, length = hypot(dx, dy)
        guard length > 0.001 else { return nil }
        func projection(_ point: CGPoint) -> Double {
            (point.x * dy - point.y * dx) / length
        }
        if projection(first) > projection(second) { swap(&first, &second) }
        guard let mouthLeft = lips.min(by: { projection($0) < projection($1) }),
              let mouthRight = lips.max(by: { projection($0) < projection($1) }) else { return nil }
        return [first, second, FaceAlignment.mean(nose), mouthLeft, mouthRight]
    }

    func sourcePoint(x destinationX: Double, y destinationY: Double) -> CGPoint {
        let dx = destinationX - x, dy = destinationY - y, determinant = a * a + b * b
        return CGPoint(x: (a * dx + b * dy) / determinant, y: (-b * dx + a * dy) / determinant)
    }

    static func mean(_ points: [CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        return CGPoint(
            x: points.reduce(0) { $0 + $1.x } / Double(points.count),
            y: points.reduce(0) { $0 + $1.y } / Double(points.count)
        )
    }
}
