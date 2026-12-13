import PrevisCore

/// `manifest.json` of a shot package: every file named by the role it plays in an H3 shot.
public struct PackageManifest: Codable, Sendable, Equatable {
    public static let formatName = "conceptstudio.shot-package"
    /// 2 added the composition guides, the staging files, `keyCanvas` and `plate`.
    /// 3 added `referenceAssets` and reference files (`refpack`, `refmod`, `refmap`). Versions 1 and 2 are still valid.
    public static let currentFormatVersion = 3
    public static let supportedFormatVersions = 1 ... 3

    public var format: String
    public var formatVersion: Int
    public var createdBy: String
    public var shot: ShotRef
    public var renderModel: ShotRenderModel?
    public var frameRate: Int
    public var frameCount: Int
    public var canvas: ShotCanvas
    public var passes: [PassKind]
    public var files: [PackageFile]
    public var keyCanvas: ShotCanvas? // the size of the composition guides: the key the image model makes
    public var plate: PlateRef? // the plate the shot is blocked over
    public var referenceAssets: [ReferenceAssetRef]

    public init(
        format: String,
        formatVersion: Int,
        createdBy: String,
        shot: ShotRef,
        renderModel: ShotRenderModel? = nil,
        frameRate: Int,
        frameCount: Int,
        canvas: ShotCanvas,
        passes: [PassKind] = [],
        files: [PackageFile] = [],
        keyCanvas: ShotCanvas? = nil,
        plate: PlateRef? = nil,
        referenceAssets: [ReferenceAssetRef] = []
    ) {
        self.keyCanvas = keyCanvas
        self.plate = plate
        self.referenceAssets = referenceAssets
        self.format = format
        self.formatVersion = formatVersion
        self.createdBy = createdBy
        self.shot = shot
        self.renderModel = renderModel
        self.frameRate = frameRate
        self.frameCount = frameCount
        self.canvas = canvas
        self.passes = passes
        self.files = files
    }

    private enum CodingKeys: String, CodingKey {
        case format, formatVersion, createdBy, shot, renderModel, frameRate, frameCount, canvas, passes, files
        case keyCanvas, plate, referenceAssets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        formatVersion = try c.decode(Int.self, forKey: .formatVersion)
        createdBy = try c.decode(String.self, forKey: .createdBy)
        shot = try c.decode(ShotRef.self, forKey: .shot)
        renderModel = try c.decodeIfPresent(ShotRenderModel.self, forKey: .renderModel)
        frameRate = try c.decode(Int.self, forKey: .frameRate)
        frameCount = try c.decode(Int.self, forKey: .frameCount)
        canvas = try c.decode(ShotCanvas.self, forKey: .canvas)
        passes = try c.decodeIfPresent([PassKind].self, forKey: .passes) ?? []
        files = try c.decodeIfPresent([PackageFile].self, forKey: .files) ?? []
        keyCanvas = try c.decodeIfPresent(ShotCanvas.self, forKey: .keyCanvas)
        plate = try c.decodeIfPresent(PlateRef.self, forKey: .plate)
        referenceAssets = try c.decodeIfPresent([ReferenceAssetRef].self, forKey: .referenceAssets) ?? []
    }
}

/// One deduplicated built reference asset carried by a v3 shot package.
public struct ReferenceAssetRef: Codable, Sendable, Equatable {
    public var slug: String
    public var name: String
    public var role: ReferenceAssetRole
    public var roleID: Int?
    public var subjectID: Int?
    public var tags: [String]
    public var description: String
    public var entityIDs: [EntityID]
    public var refpackFile: String?
    public var refpackAudioFile: String?
    public var refmodFile: String?
    public var visualTokensRefPack: Int
    public var visualTokensRefMod: Int
    public var audioTokens: Int

    public init(
        slug: String,
        name: String,
        role: ReferenceAssetRole,
        roleID: Int? = nil,
        subjectID: Int? = nil,
        tags: [String] = [],
        description: String = "",
        entityIDs: [EntityID] = [],
        refpackFile: String? = nil,
        refpackAudioFile: String? = nil,
        refmodFile: String? = nil,
        visualTokensRefPack: Int = 0,
        visualTokensRefMod: Int = 0,
        audioTokens: Int = 0
    ) {
        self.slug = slug
        self.name = name
        self.role = role
        self.roleID = roleID
        self.subjectID = subjectID
        self.tags = tags
        self.description = description
        self.entityIDs = entityIDs
        self.refpackFile = refpackFile
        self.refpackAudioFile = refpackAudioFile
        self.refmodFile = refmodFile
        self.visualTokensRefPack = visualTokensRefPack
        self.visualTokensRefMod = visualTokensRefMod
        self.audioTokens = audioTokens
    }

    private enum CodingKeys: String, CodingKey {
        case slug, name, role, roleID, subjectID, tags, description, entityIDs
        case refpackFile, refpackAudioFile, refmodFile
        case visualTokensRefPack, visualTokensRefMod, audioTokens
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        slug = try c.decode(String.self, forKey: .slug)
        name = try c.decode(String.self, forKey: .name)
        role = try c.decode(ReferenceAssetRole.self, forKey: .role)
        roleID = try c.decodeIfPresent(Int.self, forKey: .roleID)
        subjectID = try c.decodeIfPresent(Int.self, forKey: .subjectID)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        entityIDs = try c.decodeIfPresent([EntityID].self, forKey: .entityIDs) ?? []
        refpackFile = try c.decodeIfPresent(String.self, forKey: .refpackFile)
        refpackAudioFile = try c.decodeIfPresent(String.self, forKey: .refpackAudioFile)
        refmodFile = try c.decodeIfPresent(String.self, forKey: .refmodFile)
        visualTokensRefPack = try c.decodeIfPresent(Int.self, forKey: .visualTokensRefPack) ?? 0
        visualTokensRefMod = try c.decodeIfPresent(Int.self, forKey: .visualTokensRefMod) ?? 0
        audioTokens = try c.decodeIfPresent(Int.self, forKey: .audioTokens) ?? 0
    }
}

public struct PlateRef: Codable, Sendable, Equatable {
    public var id: PlateID, name: String, file: String
    public var size: PixelSize

    public init(id: PlateID, name: String, file: String, size: PixelSize) {
        self.id = id
        self.name = name
        self.file = file
        self.size = size
    }
}

public struct ShotRef: Codable, Sendable, Equatable {
    public var id: ShotID, name: String, sceneID: SceneID
    public var sceneRevision: Int

    public init(id: ShotID, name: String, sceneID: SceneID, sceneRevision: Int) {
        self.id = id
        self.name = name
        self.sceneID = sceneID
        self.sceneRevision = sceneRevision
    }
}

public struct PackageFile: Codable, Sendable, Equatable {
    public enum Role: String, Codable, Sendable {
        case guide, control, matte, reference, prompt, description, staging
        case promptSections = "prompt-sections"
        case scratchAudio = "scratch-audio"
        case stagingData = "staging-data"
        case refpack, refmod, refmap
        /// Read only: what a plate package of the first plate build (format version 1) lists. Never written.
        case composition, legend, plate
    }

    public enum Position: String, Codable, Sendable { case first, middle, last }
    public enum Variant: String, Codable, Sendable {
        case clean, pose, layout, depth // depth reserved
        case composition // the plate with stand-ins, at the key's size, for the image model
        case compositionLabelled = "composition-labelled" // the same with name tags, for people

        /// Composition guides are the key's size; every other still is the canvas's.
        public var isKeySized: Bool {
            self == .composition || self == .compositionLabelled
        }
    }

    public var role: Role
    public var path: String // relative, "/" separators
    public var position: Position?
    public var variant: Variant?
    public var frame: Int?
    public var frameCount: Int?
    public var entityID: EntityID?
    public var entityName: String?
    /// Read only: a still's own size, as a plate package of the first plate build states it. Never written.
    public var pixelSize: PixelSize?

    public init(
        role: Role,
        path: String,
        position: Position? = nil,
        variant: Variant? = nil,
        frame: Int? = nil,
        frameCount: Int? = nil,
        entityID: EntityID? = nil,
        entityName: String? = nil
    ) {
        self.role = role
        self.path = path
        self.position = position
        self.variant = variant
        self.frame = frame
        self.frameCount = frameCount
        self.entityID = entityID
        self.entityName = entityName
    }
}
