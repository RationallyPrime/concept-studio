import Foundation

// The document, CONTRACTS section 5.2. Every public struct has a public memberwise initialiser in property
// order: optionals default to nil, arrays and dictionaries to empty, everything else is required.

public typealias SceneID = String
public typealias ShotID = String
public typealias EntityID = String
public typealias MarkID = String
public typealias TakeID = String

public struct ShotsDocument: Codable, Sendable, Equatable {
    public static let currentVersion = 2
    public var version: Int
    public var scenes: [PrevisScene]

    public init(version: Int, scenes: [PrevisScene] = []) {
        self.version = version
        self.scenes = scenes
    }
}

public struct PrevisScene: Codable, Sendable, Equatable, Identifiable {
    public var id: SceneID
    public var name: String
    public var revision: Int // bumped by the store on edits to blocking and export inputs
    public var lighting: LightingPreset
    public var entities: [PrevisEntity]
    public var blocking: [BlockingTake] // one take shared by the scene's shots, until a shot gets its own
    public var shots: [Shot]
    public var plates: [LocationPlate] // the location's plates; a shot names the one it is blocked over

    public init(
        id: SceneID,
        name: String,
        revision: Int,
        lighting: LightingPreset,
        entities: [PrevisEntity] = [],
        blocking: [BlockingTake] = [],
        shots: [Shot] = [],
        plates: [LocationPlate] = []
    ) {
        self.id = id
        self.name = name
        self.revision = revision
        self.lighting = lighting
        self.entities = entities
        self.blocking = blocking
        self.shots = shots
        self.plates = plates
    }

    /// One take, "Master", and one shot, "1A".
    public static func make(
        id: SceneID,
        name: String,
        takeID: TakeID,
        shotID: ShotID,
        cameraMarkID: MarkID
    ) -> PrevisScene {
        PrevisScene(
            id: id,
            name: name,
            revision: 0,
            lighting: .day,
            blocking: [BlockingTake(id: takeID, name: "Master")],
            shots: [Shot.make(id: shotID, name: "1A", takeID: takeID, cameraMarkID: cameraMarkID)]
        )
    }
}

public enum LightingPreset: String, Codable, Sendable, CaseIterable {
    case day, goldenHour, night, interiorWarm, interiorCool
}

public struct PrevisEntity: Codable, Sendable, Equatable, Identifiable {
    public var id: EntityID
    public var assetID: String // fixed once placed
    public var name: String
    public var label: EntityLabel?
    public var placement: Placement // pose before the first mark, and always if there are none
    public var attachment: EntityAttachment? // rides the parent until its own first mark
    public var formation: Formation?
    public var formationSlot: FormationSlot?
    public var setPiece: SetPiece? // a sized piece of the set; its asset is `set.<kind>`
    public var referenceAssetSlug: String? // built reference asset bound to this entity

    public init(
        id: EntityID,
        assetID: String,
        name: String,
        label: EntityLabel? = nil,
        placement: Placement,
        attachment: EntityAttachment? = nil,
        formation: Formation? = nil,
        formationSlot: FormationSlot? = nil,
        setPiece: SetPiece? = nil,
        referenceAssetSlug: String? = nil
    ) {
        self.id = id
        self.assetID = assetID
        self.name = name
        self.label = label
        self.placement = placement
        self.attachment = attachment
        self.formation = formation
        self.formationSlot = formationSlot
        self.setPiece = setPiece
        self.referenceAssetSlug = referenceAssetSlug
    }
}

public struct Placement: Codable, Sendable, Equatable {
    public var position: Vec3
    public var heading: Double
    public var scale: Double // uniform; also scales gait stride

    public init(position: Vec3, heading: Double, scale: Double) {
        self.position = position
        self.heading = heading
        self.scale = scale
    }
}

public struct EntityLabel: Codable, Sendable, Equatable {
    public var text: String
    public var color: RGB

    public init(text: String, color: RGB) {
        self.text = text
        self.color = color
    }
}

public enum AttachmentHand: String, Codable, Sendable, CaseIterable {
    case left, right
}

public struct EntityAttachment: Codable, Sendable, Equatable {
    public var parentID: EntityID
    public var offset: Vec3 // in the parent's frame
    public var rotation: Quat // relative to the parent: a full transform, not yaw only

    public var hand: AttachmentHand?

    public init(parentID: EntityID, offset: Vec3, rotation: Quat, hand: AttachmentHand? = nil) {
        self.parentID = parentID
        self.offset = offset
        self.rotation = rotation
        self.hand = hand
    }
}

public struct BlockingTake: Codable, Sendable, Equatable, Identifiable {
    public var id: TakeID
    public var name: String
    public var tracks: [Track]

    public init(id: TakeID, name: String, tracks: [Track] = []) {
        self.id = id
        self.name = name
        self.tracks = tracks
    }
}

public struct Track: Codable, Sendable, Equatable {
    public var entityID: EntityID
    public var marks: [ActorMark]

    public init(entityID: EntityID, marks: [ActorMark] = []) {
        self.entityID = entityID
        self.marks = marks
    }
}

public struct ActorMark: Codable, Sendable, Equatable, Identifiable {
    public var id: MarkID
    public var time: Double // seconds from the first frame
    public var hold: Double // seconds to stay before leaving for the next mark
    public var easeIn: Double, easeOut: Double
    public var position: Vec3
    public var via: [Vec3] // waypoints between the previous mark and this one
    public var gait: Gait
    public var arriveHeading: Double? // facing at this mark; nil = along travel
    public var joints: [Joint: Double] // pose overrides, radians; JSON object keyed by joint name
    public var boardID: EntityID? // from this mark on, ride that entity

    public init(
        id: MarkID,
        time: Double,
        hold: Double,
        easeIn: Double,
        easeOut: Double,
        position: Vec3,
        via: [Vec3] = [],
        gait: Gait,
        arriveHeading: Double? = nil,
        joints: [Joint: Double] = [:],
        boardID: EntityID? = nil
    ) {
        self.id = id
        self.time = time
        self.hold = hold
        self.easeIn = easeIn
        self.easeOut = easeOut
        self.position = position
        self.via = via
        self.gait = gait
        self.arriveHeading = arriveHeading
        self.joints = joints
        self.boardID = boardID
    }
}

public enum Gait: String, Codable, Sendable, CaseIterable {
    case stand, walk, jog, run, sit, lie, crouch, gesture, fall
}

public enum Joint: String, Codable, CodingKeyRepresentable, Sendable, CaseIterable {
    case shoulderLX, shoulderLZ, shoulderRX, shoulderRZ, elbowL, elbowR
    case hipLX, hipLZ, hipRX, hipRZ, kneeL, kneeR
    case torsoX, torsoY, torsoZ, headX, headY, headZ
}

public struct Shot: Codable, Sendable, Equatable, Identifiable {
    public var id: ShotID
    public var name: String
    public var frameCount: Int {
        didSet { authoredFrameCount = nil }
    }

    /// Keep the director's length across grid conversions until the next duration edit.
    var authoredFrameCount: Int?
    /// A missing model denotes an H3 shot. The production default only applies at creation.
    public var renderModel: ShotRenderModel?
    public var model: ShotRenderModel {
        renderModel ?? .h3
    }

    public mutating func setRenderModel(_ choice: ShotRenderModel) {
        guard choice != model else { return }
        let authored = authoredFrameCount ?? frameCount
        renderModel = choice == .h3 ? nil : choice
        // A guide needs a frame after it, and a trim must end before the take.
        // Either can also have been added while using the other model.
        let minimum = max((guideFrames.max() ?? 0) + 2, (editFrameCount ?? 0) + 1)
        let snapped = choice.snap(max(authored, minimum))
        resize(frames: snapped < minimum ? snapped + choice.step : snapped)
        authoredFrameCount = frameCount == authored ? nil : authored
    }

    public mutating func resize(frames: Int) {
        frameCount = model.snap(frames)
        let last = frameCount - 1
        guideFrames.removeAll { $0 <= 0 || $0 >= last }
        if let editFrameCount, editFrameCount >= frameCount { self.editFrameCount = nil }
    }

    public var canvas: ShotCanvas
    public var blockingTakeID: TakeID
    public var camera: ShotCamera
    public var guideFrames: [Int] // extra middle guides: sorted, unique, within 1...frameCount-2
    public var notes: ShotNotes
    public var prompt: ShotPrompt?
    public var results: [ShotResult] // reserved for later destinations; empty in v1
    public var reference: ShotReference? // editor-only camera overlay
    public var plateID: PlateID? // the plate this shot is blocked over; nil = the grey stage
    public var keyCanvas: ShotCanvas? // the size of the key the image model makes; nil = the plate's, or the canvas
    public var asks: [FramingAsk] // how much of each character the shot is meant to show
    public var referenceAssetSlugs: [String] // shot-level reference assets (location, outfit, item, style, motion,
    // audio)
    public var editFrameCount: Int?
    public var dialogue: [DialogueLine]
    public var scratchAudio: ScratchRecording?
    public var editFrames: Int {
        editFrameCount ?? frameCount
    }

    var hasValidEditLength: Bool {
        editFrames > 0 && editFrames <= frameCount
    }

    public var duration: Double {
        Double(frameCount - 1) / Double(FrameGrid.fps)
    }

    public init(
        id: ShotID,
        name: String,
        frameCount: Int,
        canvas: ShotCanvas,
        blockingTakeID: TakeID,
        camera: ShotCamera,
        guideFrames: [Int] = [],
        notes: ShotNotes,
        prompt: ShotPrompt? = nil,
        results: [ShotResult] = [],
        reference: ShotReference? = nil,
        plateID: PlateID? = nil,
        keyCanvas: ShotCanvas? = nil,
        asks: [FramingAsk] = [],
        referenceAssetSlugs: [String] = [],
        editFrameCount: Int? = nil,
        dialogue: [DialogueLine] = [],
        scratchAudio: ScratchRecording? = nil
    ) {
        self.reference = reference
        self.plateID = plateID
        self.keyCanvas = keyCanvas
        self.asks = asks
        self.referenceAssetSlugs = referenceAssetSlugs
        self.editFrameCount = editFrameCount
        self.dialogue = dialogue
        self.scratchAudio = scratchAudio
        self.id = id
        self.name = name
        self.frameCount = frameCount
        self.canvas = canvas
        self.blockingTakeID = blockingTakeID
        self.camera = camera
        self.guideFrames = guideFrames
        self.notes = notes
        self.prompt = prompt
        self.results = results
    }

    /// 124 frames, 640 × 1152, super35, sticks at intensity 0, seed 1, and one camera mark at (0, 1.6, 6) with a
    /// 35 mm lens.
    public static func make(id: ShotID, name: String, takeID: TakeID, cameraMarkID: MarkID) -> Shot {
        let mark = CameraMark(
            id: cameraMarkID,
            time: 0,
            hold: 0,
            easeIn: 0,
            easeOut: 0,
            position: Vec3(0, 1.6, 6),
            pan: 0,
            tilt: 0,
            roll: 0,
            focalLength: 35
        )
        return Shot(
            id: id,
            name: name,
            frameCount: FrameGrid.defaultFrameCount,
            canvas: .portrait,
            blockingTakeID: takeID,
            camera: ShotCamera(
                sensor: .super35,
                rig: .sticks,
                rigIntensity: 0,
                seed: 1,
                marks: [mark]
            ),
            notes: ShotNotes(description: "", sound: "", music: "")
        )
    }
}

/// An editor-only image stored beside the Shots document.
public struct ShotReference: Codable, Sendable, Equatable {
    public var fileName: String
    public var opacity: Double

    public init(fileName: String, opacity: Double) {
        self.fileName = fileName
        self.opacity = opacity
    }

    public var isValid: Bool {
        let id = fileName.dropFirst("reference_".count)
        return fileName.hasPrefix("reference_") && id.count == 12
            && id.allSatisfy { $0.isASCII && $0.isHexDigit }
            && (0 ... 1).contains(opacity)
    }
}

public struct ShotCamera: Codable, Sendable, Equatable {
    public var sensor: Sensor
    public var rig: Rig
    public var rigIntensity: Double // 0...1
    public var seed: Double // rig-noise seed; Double for Blockout parity
    public var mountID: EntityID? // car mount: marks are relative to this entity
    public var trackIDs: [EntityID] // aim lock: none, one entity, or the midpoint of several
    public var marks: [CameraMark]

    public init(
        sensor: Sensor,
        rig: Rig,
        rigIntensity: Double,
        seed: Double,
        mountID: EntityID? = nil,
        trackIDs: [EntityID] = [],
        marks: [CameraMark] = []
    ) {
        self.sensor = sensor
        self.rig = rig
        self.rigIntensity = rigIntensity
        self.seed = seed
        self.mountID = mountID
        self.trackIDs = trackIDs
        self.marks = marks
    }
}

public enum Sensor: String, Codable, Sendable, CaseIterable {
    case super16, super35, fullFrame, imax65

    /// Gate width and height in millimetres.
    var gate: (width: Double, height: Double) {
        switch self {
        case .super16: (12.52, 7.41)
        case .super35: (24.89, 18.66)
        case .fullFrame: (36, 24)
        case .imax65: (52.63, 23.01)
        }
    }
}

public enum Rig: String, Codable, Sendable, CaseIterable {
    case sticks, dolly, steadicam, handheld, crane, drone, carMount
}

public struct CameraMark: Codable, Sendable, Equatable, Identifiable {
    public var id: MarkID
    public var time: Double, hold: Double, easeIn: Double, easeOut: Double
    public var position: Vec3
    public var via: [Vec3]
    public var pan: Double, tilt: Double, roll: Double
    public var focalLength: Double // millimetres
    public var focusDistance: Double? // metres; nil = deep focus

    public init(
        id: MarkID,
        time: Double,
        hold: Double,
        easeIn: Double,
        easeOut: Double,
        position: Vec3,
        via: [Vec3] = [],
        pan: Double,
        tilt: Double,
        roll: Double,
        focalLength: Double,
        focusDistance: Double? = nil
    ) {
        self.id = id
        self.time = time
        self.hold = hold
        self.easeIn = easeIn
        self.easeOut = easeOut
        self.position = position
        self.via = via
        self.pan = pan
        self.tilt = tilt
        self.roll = roll
        self.focalLength = focalLength
        self.focusDistance = focusDistance
    }
}

public struct ShotNotes: Codable, Sendable, Equatable { // v1 choice; may change after Phase 0
    public var description: String // setting and action in the user's words
    public var characters: [CharacterNote]
    public var sound: String
    public var music: String

    public init(description: String, characters: [CharacterNote] = [], sound: String, music: String) {
        self.description = description
        self.characters = characters
        self.sound = sound
        self.music = music
    }
}

public struct CharacterNote: Codable, Sendable, Equatable {
    public var entityID: EntityID
    public var appearance: String

    public init(entityID: EntityID, appearance: String) {
        self.entityID = entityID
        self.appearance = appearance
    }
}

public struct ShotPrompt: Codable, Sendable, Equatable {
    public var sections: [PromptSection] // in prompt order
    public var text: String // the full prompt, exactly as pasted into the graph
    public var sceneRevision: Int // revision it was written from; behind the scene = stale
    public var writtenBy: String // "template" or the model name asked for
    public var servedModel: String? // the exact model that answered, when the provider says

    public init(
        sections: [PromptSection] = [], text: String, sceneRevision: Int, writtenBy: String,
        servedModel: String? = nil
    ) {
        self.sections = sections
        self.text = text
        self.sceneRevision = sceneRevision
        self.writtenBy = writtenBy
        self.servedModel = servedModel
    }
}

public struct PromptSection: Codable, Sendable, Equatable {
    public var key: String
    public var text: String

    public init(key: String, text: String) {
        self.key = key
        self.text = text
    }
}

public struct ShotResult: Codable, Sendable, Equatable, Identifiable {
    public var id: String, kind: String, path: String
    public var sceneRevision: Int

    public init(id: String, kind: String, path: String, sceneRevision: Int) {
        self.id = id
        self.kind = kind
        self.path = path
        self.sceneRevision = sceneRevision
    }
}
