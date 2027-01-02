import Foundation
import ShotsMedia

typealias RefPackRole = ReferenceAssetRole
typealias RefPackMediaKind = ReferenceMediaKind

extension ReferenceAssetRole {
    static let conceptPickerCases: [RefPackRole] = [
        .character, .subject, .outfit, .location, .item, .motion, .style, .audio, .reference,
    ]

    var title: String {
        switch self {
        case .character: "Character (human)"
        case .subject: "Subject (creature / non-human)"
        case .outfit: "Outfit"
        case .location: "Location"
        case .item: "Item"
        case .motion: "Motion"
        case .video: "Video"
        case .style: "Style"
        case .audio: "Audio"
        case .reference: "Generic reference"
        }
    }

    var guidance: String {
        switch self {
        case .character:
            "For human characters, start with a clean backdrop. One good view was enough in the RefPack test. "
                + "More angles can cover views the first picture misses."
        case .subject:
            "Use separate clean views of the creature, dragon or other subject. Avoid multi-panel sheets."
        case .outfit:
            "Show the full outfit on a person, including trousers and shoes. Avoid mannequins and dress forms. "
                + "Check the first take for the stand-in's body showing through."
        case .location:
            "Use several separate views of the same place with nothing else in frame. Edit unwanted objects out "
                + "beforehand."
        case .item:
            "Show the item on its own against a clean backdrop."
        case .motion, .video:
            "Use a single continuous shot trimmed to the action and duration you want. Avoid internal cuts."
        case .style:
            "Use plates with a cohesive look and avoid dominant faces or text."
        case .audio:
            "Trim the clip so it starts straight on the voice."
        case .reference:
            "Use clean, separate pictures or clips with the intended reference easy to see."
        }
    }

    var conceptType: String {
        switch self {
        case .character, .subject: "identity"
        case .outfit: "clothing"
        case .location: "background"
        case .motion, .video: "pose_motion"
        case .style: "style"
        case .audio: "voice"
        case .item, .reference: "generic"
        }
    }

    var requiredMediaKind: RefPackMediaKind? {
        self == .reference ? nil : defaultMediaKind
    }
}

extension RefPackVideoFramePolicy {
    var title: String {
        switch self {
        case .padFinalFrame: "Pad final frame to 17k+5"
        case .trimTail: "Trim tail to 17k+5"
        }
    }
}

enum ReferenceAssetSlug {
    static let maxLength = 64

    static func sanitize(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = "", lastWasDash = false
        for scalar in lower.unicodeScalars {
            let allowed = isASCIIAlphanumeric(scalar) || scalar == "." || scalar == "_" || scalar == "-"
            if allowed {
                result.unicodeScalars.append(scalar)
                lastWasDash = scalar == "-"
            } else if !lastWasDash, !result.isEmpty {
                result.append("-")
                lastWasDash = true
            }
        }
        result = String(trimEdgePunctuation(result).prefix(maxLength))
        while result.hasSuffix(".references") {
            result = trimEdgePunctuation(String(result.dropLast(".references".count)))
        }
        return result.isEmpty ? "concept" : result
    }

    static func isValid(_ slug: String) -> Bool {
        guard !slug.isEmpty, slug.count <= maxLength, !slug.hasSuffix(".references") else { return false }
        let scalars = Array(slug.unicodeScalars)
        guard let first = scalars.first, isASCIIAlphanumeric(first) else { return false }
        return scalars.allSatisfy { isASCIIAlphanumeric($0) || $0 == "." || $0 == "_" || $0 == "-" }
    }

    private static func trimEdgePunctuation(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        (65 ... 90).contains(scalar.value)
            || (97 ... 122).contains(scalar.value)
            || (48 ... 57).contains(scalar.value)
    }
}

typealias ReferenceAssetPaths = ShotsMedia.ReferenceAssetPaths

extension ReferenceAssetPaths {
    static let supportedAudioExtensions: Set<String> = ["wav", "flac", "mp3", "m4a", "ogg"]

    static func buildFolder(slug: String, buildID: String, in project: URL) -> URL {
        rootFolder(in: project).appendingPathComponent(slug, isDirectory: true)
            .appendingPathComponent(buildID, isDirectory: true)
    }

    static func relativeBuildDirectory(slug: String, buildID: String) -> String {
        "\(ProjectAppState.folderName)/\(rootFolderName)/\(slug)/\(buildID)"
    }
}

struct ConceptReferenceConfig: Equatable, Sendable {
    static let defaultReferenceMegapixels = H3ReferenceBudget.shared.referenceMegapixels

    var role: RefPackRole
    var referenceDescription = ""
    var selectedMediaNames: [String] = []
    var voiceClipRelativePath: String?
    var referenceMegapixels = defaultReferenceMegapixels
    var videoFramePolicy: RefPackVideoFramePolicy = .padFinalFrame

    static func validateDescription(_ text: String) throws {
        // Python len counts Unicode code points, including combining marks.
        let limit = H3ReferenceBudget.shared.maxDescriptionCharacters
        guard !text.contains("\0"), text.unicodeScalars.count <= limit else {
            throw StudioError.message("Use a RefPack description of up to \(limit) characters without nulls.")
        }
    }
}

extension ConceptReferenceConfig: Codable {
    init(from decoder: any Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        role = try box.decodeIfPresent(RefPackRole.self, forKey: .role) ?? .subject
        referenceDescription = try box.decodeIfPresent(String.self, forKey: .referenceDescription) ?? ""
        selectedMediaNames = try box.decodeIfPresent([String].self, forKey: .selectedMediaNames) ?? []
        voiceClipRelativePath = try box.decodeIfPresent(String.self, forKey: .voiceClipRelativePath)
        referenceMegapixels = try box.decodeIfPresent(Double.self, forKey: .referenceMegapixels)
            ?? Self.defaultReferenceMegapixels
        videoFramePolicy = try box.decodeIfPresent(RefPackVideoFramePolicy.self, forKey: .videoFramePolicy)
            ?? .padFinalFrame
    }
}

struct BuiltReferenceAsset: Codable, Equatable, Identifiable, Sendable {
    var id: String {
        buildID
    }

    let buildID: String
    let slug: String
    let trigger: String
    let relativeDirectory: String
    let receipt: ReferenceAssetReceipt
    let createdAt: Date
}
