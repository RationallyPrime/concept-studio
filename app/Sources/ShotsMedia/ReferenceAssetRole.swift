import Foundation

/// Roles supported by `ComfyUI-RefPacks` (`core.py:ROLES`).
public enum ReferenceAssetRole: String, Codable, Sendable, CaseIterable, Identifiable {
    case subject, character, item, video, motion, outfit, location, reference, audio, style

    public var id: String {
        rawValue
    }

    /// Roles sharing the unique `<Subject n>` namespace (`ComfyUI-RefPacks/core.py:SUBJECT_ROLES`).
    public var isSubjectRole: Bool {
        self == .subject || self == .character || self == .item
    }

    /// The asset is its clip, so a shot can edit it, continue from it or follow its movement. In the other roles a
    /// clip only shows the person or thing.
    package var usesClip: Bool {
        self == .video || self == .motion
    }

    public var defaultMediaKind: ReferenceMediaKind {
        switch self {
        case .video, .motion: .video
        case .audio: .audio
        default: .image
        }
    }

    public var displayName: String {
        rawValue.capitalized
    }

    /// Presentation ordering bucket matching `ComfyUI-MiniMax-H3-RefPacks/core.py:assemble`.
    package var presentationBucket: Int {
        switch self {
        case .subject, .character, .item: 0
        case .outfit: 1
        case .location: 2
        case .style, .reference: 3
        case .video, .motion: 4
        case .audio: 5
        }
    }

    package func aliasTag(roleID: Int) -> String? {
        switch self {
        case .subject, .character, .item, .outfit, .location, .style, .motion: "<\(displayName) \(roleID)>"
        case .video, .audio, .reference: nil
        }
    }
}

/// Media entry kind inside a RefPack container (`ComfyUI-RefPacks/core.py`).
public enum ReferenceMediaKind: String, Codable, Sendable, CaseIterable {
    case image, video, audio

    public var tagPrefix: String {
        switch self {
        case .image: "Picture"
        case .video: "Video"
        case .audio: "Audio"
        }
    }
}

/// RefPacks uses one consecutive Subject namespace for subjects, characters and items.
/// Native Picture, Video and Audio tags each count entries in input order.
package struct ReferenceGroupNumbering {
    package struct Group {
        package let roleID: Int
        package let subjectID: Int?
        package let tags: [String]
    }

    private var lastSubject = 0
    private var lastRole: [ReferenceAssetRole: Int] = [:]
    package private(set) var mediaCounts: [ReferenceMediaKind: Int] = [:]

    package init() {}

    package mutating func next(role: ReferenceAssetRole, entries: [ReferenceMediaKind]) -> Group {
        if role.isSubjectRole { lastSubject += 1 }
        lastRole[role, default: 0] += 1
        let tags = entries.map { kind in
            mediaCounts[kind, default: 0] += 1
            return "<\(kind.tagPrefix) \(mediaCounts[kind, default: 0])>"
        }
        return Group(
            roleID: role == .subject ? lastSubject : lastRole[role, default: 0],
            subjectID: role.isSubjectRole ? lastSubject : nil, tags: tags
        )
    }
}
