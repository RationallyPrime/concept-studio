# Edit a Shots document from the command line

Build the debug executables with `swift build` in `app/`. Then, from the checkout root, run this example to create a project with a formation, a camera mark and a line of dialogue.

```sh
example=$(mktemp -d)
cat > "$example/commands.json" <<'JSON'
[
  {"addScene":{"id":"scene-1","name":"Courtyard","takeID":"take-1","shotID":"shot-4","cameraMarkID":"camera-first"}},
  {"setFrameCount":{"_0":"shot-4","_1":277}},
  {"addEntity":{"_0":"scene-1","_1":{
    "id":"squad-west","assetID":"person.man","name":"West squad",
    "placement":{"position":{"x":0,"y":0,"z":0},"heading":0,"scale":1},
    "formation":{"rows":3,"columns":7,"rowSpacing":0.8,"columnSpacing":0.8}
  }}},
  {"addActorMark":{"_0":"shot-4","_1":"squad-west","_2":{
    "id":"move-west","time":2,"position":{"x":0,"y":0,"z":-3},"gait":"walk"
  }}},
  {"setCameraRig":{"_0":"shot-4","sensor":"super35","rig":"sticks","intensity":0}},
  {"updateCameraMark":{"_0":"shot-4","_1":{
    "id":"camera-first","time":0,"position":{"x":0,"y":7,"z":12},"pan":0,"tilt":-0.5,"focalLength":35
  }}},
  {"setDialogue":{"_0":"shot-4","_1":[{"id":"line-1","startFrame":20,"text":"Hold there."}]}},
  {"setGuideFrames":{"_0":"shot-4","_1":[138]}}
]
JSON
app/.build/debug/ConceptStudio --shots-commands "$example/project" "$example/commands.json"
```

The executable prints the path to `.conceptstudio/shots.json`. Open the project folder in ConceptStudio and choose Shots to continue editing. To edit it again from the shell, close the project in the app and supply another command file with the same project path. Each batch runs as one editor operation. A rejected batch leaves the project untouched, including when the project folder does not yet exist.

To render the example on a Mac with Metal, use the existing exporter.

```sh
app/.build/debug/shots-export --document "$example/project/.conceptstudio/shots.json" --shot shot-4 --out "$example/packages"
```

Add `--blender` to write a folder for Blender instead of a shot package. Run its setup script in Blender's Text Editor, or from the shell with `blender --python <folder>/set-up-in-blender.py`.

## Accepted commands

Each element in the JSON array is a single object keyed by its `ShotsCommand` case. The keys below are the Swift Codable argument names. A trailing `?` marks an optional value. IDs are strings. Give new items unique IDs and create them before referring to them. Frame numbers start at zero at 24 fps. Actor and camera mark times are in seconds.

| Command | JSON keys and value types |
| --- | --- |
| `addScene` | `id: SceneID`, `name: String`, `takeID: TakeID`, `shotID: ShotID`, `cameraMarkID: MarkID` |
| `renameScene` | `_0: SceneID`, `name: String` |
| `deleteScene` | `_0: SceneID` |
| `setLighting` | `_0: SceneID`, `_1: LightingPreset` |
| `addShot` | `_0: SceneID`, `id: ShotID`, `name: String`, `cameraMarkID: MarkID` |
| `duplicateShot` | `_0: ShotID`, `newID: ShotID` |
| `renameShot` | `_0: ShotID`, `name: String` |
| `moveShot` | `_0: ShotID`, `by: Int` |
| `deleteShot` | `_0: ShotID` |
| `setFrameCount` | `_0: ShotID`, `_1: Int` |
| `setEditFrameCount` | `_0: ShotID`, `_1: Int?` |
| `setCanvas` | `_0: ShotID`, `_1: ShotCanvas` |
| `setGuideFrames` | `_0: ShotID`, `_1: [Int]` |
| `setNotes` | `_0: ShotID`, `_1: ShotNotes` |
| `setReference` | `_0: ShotID`, `_1: ShotReference?` |
| `setDialogue` | `_0: ShotID`, `_1: [DialogueLine]` |
| `setScratchAudio` | `_0: ShotID`, `_1: ScratchRecording?` |
| `setPrompt` | `_0: ShotID`, `_1: ShotPrompt?` |
| `setShotReferenceAssets` | `_0: ShotID`, `_1: [String]` |
| `importScenes` | `_0: [PrevisScene]` |
| `addEntity` | `_0: SceneID`, `_1: PrevisEntity` |
| `setPlacement` | `_0: EntityID`, `_1: Placement` |
| `setFormation` | `_0: EntityID`, `_1: Formation` |
| `renameEntity` | `_0: EntityID`, `name: String` |
| `setLabel` | `_0: EntityID`, `_1: EntityLabel?` |
| `setEntityReferenceAsset` | `_0: EntityID`, `_1: String?` |
| `deleteEntities` | `_0: [EntityID]` |
| `setAttachmentHand` | `_0: EntityID`, `_1: AttachmentHand`, `shot: ShotID` |
| `attach` | `child: EntityID`, `parent: EntityID?`, `shot: ShotID`, `atFrame: Int` |
| `addActorMark` | `_0: ShotID`, `_1: EntityID`, `_2: ActorMark` |
| `updateActorMark` | `_0: ShotID`, `_1: EntityID`, `_2: ActorMark` |
| `stageFight` | `_0: ShotID`, `_1: FightBlocking`, `actors: [EntityID]`, `first: Int`, `last: Int` |
| `applyMotion` | `_0: ShotID`, `_1: EntityID`, `motionID: String`, `atFrame: Int` |
| `overlayMotion` | `_0: ShotID`, `_1: EntityID`, `motionID: String` |
| `applyActionPath` | `_0: ShotID`, `_1: EntityID`, `pathID: String`, `atFrame: Int`, `duration: Double`, `speed: Double?` |
| `setCameraRig` | `_0: ShotID`, `sensor: Sensor`, `rig: Rig`, `intensity: Double` |
| `setTracking` | `_0: ShotID`, `_1: [EntityID]` |
| `setMount` | `_0: ShotID`, `_1: EntityID?` |
| `addCameraMark` | `_0: ShotID`, `_1: CameraMark` |
| `updateCameraMark` | `_0: ShotID`, `_1: CameraMark` |
| `applyCameraMove` | `_0: ShotID`, `moveID: String`, `subjects: [EntityID]` |
| `applyFraming` | `_0: ShotID`, `_1: Framing.Kind`, `subjects: [EntityID]`, `atFrame: Int` |
| `deleteMarks` | `_0: ShotID`, `_1: [MarkID]` |
| `addPlate` | `_0: SceneID`, `_1: LocationPlate` |
| `updatePlate` | `_0: SceneID`, `_1: LocationPlate` |
| `deletePlate` | `_0: SceneID`, `_1: PlateID` |
| `setShotPlate` | `_0: ShotID`, `_1: PlateID?` |
| `setKeyCanvas` | `_0: ShotID`, `_1: ShotCanvas?` |
| `setAsks` | `_0: ShotID`, `_1: [FramingAsk]` |
| `setSetPiece` | `_0: EntityID`, `_1: SetPiece` |
| `replaceScene` | `_0: PrevisScene` |
| `giveOwnBlocking` | `_0: ShotID`, `takeID: TakeID` |

Omit a dialogue line’s `speakerID` for an off-screen speaker, or use an entity ID from the scene. `setScratchAudio` and recorded dialogue refer to audio already in `.conceptstudio/shots-audio/` by file name. The command file edits recording metadata. Use the editor to import audio. `setReference` likewise names a camera reference image already in `.conceptstudio/shots-references/`, with an opacity from 0 to 1; use the editor to import the image.

For help, run `ConceptStudio --shots-commands --help`. The command exits with 0 on success, 1 on a file or edit error, and 2 for invalid arguments.
