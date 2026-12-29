# ConceptStudio engineering

Use this map to find the code and tests responsible for a behaviour. For instance,
if changing a take resets a trim, start with the editing path below.
See [release procedures](../app/docs/RUNNING.md) for packaging and recovery.
For agent onboarding and PR rules, start with
[AGENTS.md](../AGENTS.md).

## Package and module architecture

ConceptStudio is a Swift 6 app (`app/Package.swift`, `swift-tools-version: 6.1`, macOS 15+)
paired with Python GPU workers and pod services under `pod/`:

| Component | Path | Responsibility |
| --- | --- | --- |
| **ConceptStudio** | `app/Sources/ConceptStudio/` | Native SwiftUI filmmaking and adapter-training app, plus headless `production` and `caption` commands and the `mcp` connector (`ConceptStudioApp.swift`). |
| **ConceptCore** | `app/Sources/ConceptCore/` | Canonical Swift captioning pipeline (`Job`, `Skills`, `Prompt`, `Triggers`, model clients, `Runner`, `LocalFolderSource`, `SidecarSink`, `HubFolderSource`, private-default `HubFolderSink`) and the bundled `diffusion-training-captioner` skill. Depends only on `Yams`. |
| **ShotsMedia** | `app/Sources/ShotsMedia/` | Blockout 3D frame and control-video rendering, prompt compilation (`ShotPromptCompiler`, `H3PromptSkill`, `LTXPromptSkill`), local compositing (`PerformanceComposite`), and FCPXML/movie/subtitle export (`SceneExport`, `SceneSubtitles`, `SceneCrop`). |
| **PrevisCore** | `app/PrevisCore/` | Standalone Swift package owning Blockout geometry, camera maths, asset/motion catalogs and model frame grids (`FrameGrid`: H3 `17k + 5`, LTX-2.5 `8k + 1` up to 993 frames at 24 fps). |
| **shots-export** | `app/Sources/ShotsExportTool/` | Headless Blockout package exporter built on `ShotsMedia`. |
| **Build plugins** | `app/Plugins/` | `BundleBetaDocuments` copies root `TERMS.md`, `PRIVACY.md`, `LICENSE` and `THIRD-PARTY-LICENSES.md` into the app bundle; `BundleH3PromptSkill` bundles the authoritative `h3-prompt-writing` skill from `pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/skills/` into `ShotsMedia`. |
| **Sparkle trait** | `SparkleUpdates` | Opt-in SwiftPM trait linking Sparkle 2.10.1 strictly in Developer ID release builds (`build-app.sh release --with-sparkle`), preserving a Sparkle-free build path for Mac App Store compatibility ([ADR-0005](ADR-LOG.md#adr-0005--sandbox-compatibility-and-callback-lifetime)). |
| **Pod services & workers** | `pod/` | `podagent` (FastAPI control agent + `/watchdog`), `podctl` (CLI), `podtrace` (ComfyUI tracer), trainer launchers and ComfyUI/RefPack serverless workers (`pod/scripts/`), native H3 serverless runtime and owned ComfyUI nodes (`pod/render/`), and container definitions (`pod/images/`). |

## Change boundaries

- **Storage.** Start at `ProductionProject` and `SceneEdit`. A shot has one chosen take,
  placements have independent trims. Preserve versions, links, per-film recordings and
  submitted inputs when changing the [World format](../app/Sources/ConceptStudio/Production/ProductionWorld.swift).
- **Editing.** Use the same command path for the window, CLI and [MCP connector](../app/docs/RUNNING.md#connect-an-ai-app).
  Test stale revisions and reopening saved files. `ScreenplayQuery` owns coverage answers.
- **Language.** Captioning follows the [ConceptCore invariants](../app/docs/CORE-SPEC.md).
  Shot wording comes from [the H3 writer](../pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/skills/h3-prompt-writing/)
  or `LTXPromptSkill`. Check actual compiled prompts and worker byte budgets separately.
- **Compute.** Trace the reviewed request through [the route](../app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift),
  [worker](../app/docs/SERVERLESS-RENDER.md), receipt and collection. See [Full scene and repair](../app/docs/SOLAR-RENDERER.md)
  for specialised workers. Keep rental watchdogs independent from render jobs.
- **Model defaults.** Edit the [shared table](model-table.md). Test the Swift and Python consumers.

## Code and test map

App paths below start at `app/Sources/ConceptStudio/` and app tests at `app/Tests/ConceptStudioTests/` unless a root is shown.

**When a director chooses a take**, [TakeReviewChoice](../app/Sources/ConceptStudio/Production/TakeReviewChoice.swift)
maps every placement’s trims by presentation time. [TakeChoiceModifier](../app/Sources/ConceptStudio/Production/TakeChoiceModifier.swift)
asks before accepting moved trims. Start with [TakeReviewChoiceTests](../app/Tests/ConceptStudioTests/TakeReviewChoiceTests.swift).

**For a seed-only reroll**, follow `ServerlessRenderSheet` to `nativeReroll` in
[NativeH3Sequence.swift](../app/Sources/ConceptStudio/Production/NativeH3Sequence.swift) and
then `StudioSession+NativeH3`. Run `swift test --package-path app --filter restoredTakeRerollReusesPreparedInput`
to check [reuse after reopening](../app/Tests/ConceptStudioTests/NativeH3SequenceTests.swift).

| Subsystem | Key source files | Primary offline tests |
| --- | --- | --- |
| Productions, takes, trims & choices | `app/Sources/ConceptStudio/Production/{ProductionProject,TakeRecord,TakeReviewChoice,TakeSettings,TakeVerdict,FilmCut}.swift` | `TakeReviewChoiceTests.swift`, `TakeSettingsTests.swift`, `TakeVerdictTests.swift`, `CityLightsManualChecksTests.swift` |
| Worlds, appearances & voice casting | `app/Sources/ConceptStudio/Production/{ProductionWorld,WorldEntry,CastAppearances,VoiceCastingAsset,SceneCastSheet}.swift` | `ProductionWorldTests.swift`, `WorldEntryTests.swift`, `WorldHubTests.swift`, `VoiceCastingTests.swift`, `VoiceCastingReviewFixesTests.swift`, `VoiceCastingUITests.swift` |
| Screenplay and connector | `Screenplay/{ScreenplayQuery,ScreenplayRewrite,ScreenplayCoverage,ScreenplayVoice}.swift`, `Connector/StudioConnector.swift` | `ScreenplayLinkTests.swift`, `ScreenplayPlanningTests.swift`, `ScreenplayRewriteTests.swift`, `ScreenplayVoiceTests.swift`, `StudioConnectorTests.swift` |
| Full scene and repairs | `Production/SolarRenderer.swift`, `pod/scripts/solar_serverless.py` | `SolarRendererTests.swift`, `SolarBlockingTests.swift`, `ReFrameTests.swift`, `pod/scripts/tests/test_solar_serverless.py` |
| Native H3 fit, sequences & rerolls | `app/Sources/ConceptStudio/Production/{NativeH3Shot,NativeH3Sequence,ServerlessRenderSheet}.swift`, `Compute/{StudioSession+NativeH3,NativeH3Cache}.swift`, `GPU/ServerlessRenderRoute.swift`, `pod/render/h3_serverless.py` | `NativeH3ShotTests.swift`, `NativeH3SequenceTests.swift`, `RunPodServerlessTests.swift`, `pod/render/tests/test_h3_serverless.py` |
| Serverless recovery & quit lifecycle | `app/Sources/ConceptStudio/Compute/{ServerlessCollection,StudioSession+HubRender}.swift`, `AppLifetime.swift`, `ProjectFolderEvents.swift` | `ServerlessCollectionTests.swift`, `ServerlessBesideTrainingTests.swift`, `ExternalProjectOpenTests.swift` |
| Blind A/B, editorial review & repair | `app/Sources/ConceptStudio/Production/{BlindTakeReview,EditorialReviewView,TakeRepair,DirectorRepairChoice}.swift`, `ShotsMedia/PerformanceComposite.swift` | `BlindTakeReviewTests.swift`, `EditorialReviewTests.swift`, `RepairMaskTests.swift`, `TakeRecompositionTests.swift`, `DirectorNoteTests.swift` |
| Native CLI (`production` & `caption`) | `app/Sources/ConceptStudio/ConceptStudioApp.swift`, `Production/ProductionCommand.swift`, `Caption/{CaptionCommand,CaptionCommandParser}.swift` | `ProductionCommandTests.swift`, `CaptionCommandTests.swift`, `CityLightsManualChecksTests.swift` |
| Captioning core & skills | `app/Sources/ConceptCore/` (`Job`, `Skill`, `Prompt`, `Runner`, `ModelClient/*`, `Hub/*`) | `app/Tests/ConceptCoreTests/` |
| Blockout & media export | `app/PrevisCore/`, `app/Sources/ShotsMedia/` (`ShotFrameRenderer`, `ShotPromptCompiler`, `SceneExport`, `SceneSubtitles`, `SceneCrop`) | `app/PrevisCore/Tests/`, `app/Tests/ShotsMediaTests/` |
| Pod agent, CLI, trainers & workers | `pod/agent/`, `pod/podctl/`, `pod/trace/`, `pod/scripts/`, `pod/render/` | `pod/agent/tests/`, `pod/podctl/tests/`, `pod/scripts/tests/`, `pod/render/tests/` |

## Verification

Read [CI routing](../.github/scripts/changed-areas.sh) and the [actual jobs](../.github/workflows/ci.yml).
Run the affected tests with offline fixtures. [Release procedures](../app/docs/RUNNING.md#building-and-distribution)
cover the checks that require a Mac, a signed bundle or a live service.
