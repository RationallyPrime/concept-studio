import Foundation
import ShotsMedia

// MARK: - Wire Contract (podagent build-reference-asset)

struct ReferenceAssetManifestSource: Codable, Equatable, Sendable {
    let filename: String
    let kind: RefPackMediaKind
    var originalName: String?

    enum CodingKeys: String, CodingKey {
        case filename, kind
        case originalName = "original_name"
    }
}

struct ReferenceAssetManifest: Codable, Equatable, Sendable {
    var schemaVersion = 1
    let slug: String
    let name: String
    var trigger: String?
    var role: RefPackRole
    var conceptType: String
    var description = ""
    let referenceMegapixels: Double
    let videoFramePolicy: RefPackVideoFramePolicy
    var sources: [ReferenceAssetManifestSource]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case slug, name, trigger, role
        case conceptType = "concept_type"
        case description
        case referenceMegapixels = "reference_megapixels"
        case videoFramePolicy = "video_frame_policy"
        case sources
    }
}
