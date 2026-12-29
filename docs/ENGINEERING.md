# ConceptStudio engineering

Architecture, module boundaries, prompt contracts, compute routing and verification practices for
contributors. For accounts, GPU costs, recovery and release packaging, see
[Running ConceptStudio](../app/docs/RUNNING.md). For agent onboarding and PR rules, start with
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

## Production, World and adapter data model

Both the macOS window and the native CLI operate directly on plain, user-selected folders with no
proprietary database:

- **Production folder (`ProductionProject.swift`):**
  - `production.json` holds project identity, film-level **Shape** and **Style** defaults, story
    order (`storyboard`), Cast & World entries (`WorldEntry`: Characters, Locations, Artifacts,
    each with one or more `appearances`), film-local materials (styles, motion clips, sounds) and a
    content-addressed `WorldPin`.
  - `.conceptstudio/reference-assets/` holds built H3 RefPacks and receipts; `Cast & World/` holds
    source/approved cutout pictures; `Shots/Plates/` holds plates; `inputs/` retains exact render
    inputs by digest.
  - `Screenplay/` contains the imported Fountain file. `screenplay.json` records links and the text they refer to. See [rewrite handling](CLI.md#look-up-the-screenplay-in-terminal).
  - `scenes/<scene-id>/` holds `shots.json` (`PrevisCore` `ShotsDocument`), `scene.json`
    (`SceneEdit`: placements, independent trims, finish overrides, crops and `chosenTakeByShot`—one
    chosen take per shot so every placement of that shot switches together while trims map by
    presentation timestamp), optional `style.json`, reopenable editorial review state
    (`review.json`), and `shots/<shot-id>/` (`plan.json`, private `blind-reviews.json`, and
    `takes/<take-id>/` with `take.json`, `submitted.json` and `outputs/`).
- **Worlds (`ProductionWorld.swift`):** every film belongs to a World and pins one content-addressed
  version (`WorldVersion.contentID`). Saving, publishing to a private Hugging Face dataset,
  fetching and updating a film are explicit steps. A World carries Characters, Locations,
  Artifacts, their appearances, reference pictures, RefPacks, imported adapters, chosen voice
  identities (`VoiceChoice`) and optionally the film's default style. Voice auditions, approved
  recordings (`VoiceAuditionRecord`), scripts, scenes, takes and edits stay film-local.
- **Adapter folder (`CORE-SPEC.md`, `StudioProject.swift`):** holds `job.yaml`, `images/` (media
  plus `<stem>.txt` captions and `<stem>.json` response records), optional copied custom
  `skill/<name>/`, `references/`, `results/<run-id>/` and `.conceptstudio/`.
- **Single model table:** `app/Sources/ConceptStudio/Resources/Training/model-table.json` defines
  all **26 training models and 27 model/trainer pairings** (seven `verified` recipes) across AI
  Toolkit, LTX and musubi-tuner. Both the app and the pod container images read this file; see
  [model-table.md](model-table.md).

## Prompt writing and skill boundaries

Shot prompts and training captions are distinct systems with separate skills and validation rules:

- **Shot prompt writing:**
  - `pod/render/custom_nodes/ComfyUI-MMH3-ClipLoops/skills/h3-prompt-writing/` is the single
    authoritative H3 shot-writing guide. `ShotsMedia/H3PromptSkill.swift` loads `SKILL.md` and
    `references/base-en.txt`, adds `references/ref-en.txt` when references are attached, and adds
    section 6a of `references/pipe-timeline-en.txt` for long takes.
  - `ShotsMedia/LTXPromptSkill.swift` loads `ltx-shot-prompt` and validates continuous audiovisual
    prose without H3 field labels, `[Shot N]` markers, `<d>` tags or reference aliases.
  - Check the writing guide, `ShotPromptCompiler` and `NativeH3Shot` separately. A writing
    recommendation, a character limit and the native worker’s UTF-8 byte budget measure
    different things. The worker check includes shared fields and reference descriptions.
  - **Formats:** base H3 uses three sections (`integrated_multimodal_description`,
    `overall_soundscape`, `non_diegetic_music`); structured Ref2VA uses six (`subject_definitions`,
    `summary`, `retention_analysis`, `detailed_description`, `overall_soundscape`,
    `non_diegetic_music`). Long H3 takes (> 15 s) always invoke the configured Prompt model to
    write one beat per window (`ShotPlanFreeze.swift`, `TakeRequest.swift`). Writing all six
    sections by hand can satisfy a short source-clip edit. It does not bypass window planning.
- **Training captions:** `ConceptCore` bundles `diffusion-training-captioner` with eight profiles
  (`h3-image`, `h3-still`, `h3-video`, `flux-image`, `ltx-image`, `ltx-video`, `plain`,
  `short-caption`). The sole mechanical gate is exact trigger matching; an optional critic returns
  `approved` plus `notes`.

## Compute and worker topology

ConceptStudio separates **local Mac operations**, **direct AI API calls**, **RunPod Serverless
rendering** and **dedicated hourly RunPod pods** ([ADR-0009](ADR-LOG.md#adr-0009--pods-for-adapter-training-serverless-for-everything-else)):

- **Local work.** The Mac stores project files, rehearses blocking, plays comparisons, mixes
  audio and exports the cut. [ScreenplayQuery](../app/Sources/ConceptStudio/Screenplay/ScreenplayQuery.swift)
  serves the window, `production script` and `read_screenplay`. The [MCP connector](../app/docs/RUNNING.md#connect-an-ai-app)
  gives an AI app scoped access to saved films. It has no render operation.
- **Provider calls.** The selected services handle captioning, prompt writing, auditions
  and AI picture requests. Distinguish those charges from RunPod. Credentials live in
  Keychain. The worker’s read token is a separate RunPod secret.
- **Serverless.** [Render routes](../app/Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift)
  own worker pins. [Queue contracts](../app/docs/SERVERLESS-RENDER.md) cover H3 and LTX,
  H3 Image, Cockpit, repairs, fitting and finishing. The [specialised queues](../app/docs/SOLAR-RENDERER.md)
  use SolarRenderer for Full scene, ReFrame for masked repairs and MuseTalk for a recorded line. The local RefPack
  cache reuses matching encodes. Only missing encodes need a build job.
- **Native H3.** `NativeH3Shot` checks each limit independently, including picture count,
  reference tokens, vision rows, frame grid, speed and prompt size. A prepared RefPack
  saves VAE work but still consumes conditioning capacity. The [sequence route](../app/docs/SERVERLESS-RENDER.md#native-sequences-and-rerolls)
  can overlap preparation and rendering. The private conditioning cache additionally
  allows eligible seed-only rerolls to skip preparation.
- **Dedicated rentals.** The Mac talks to `podagent` over authenticated HTTP for training,
  regularisation, restoration and optional hosted captioning. On Secure Cloud the pod
  enforces spending and idle limits independently of the Mac. Check [operating instructions](../app/docs/RUNNING.md)
  before stopping a rental with unsaved results.

```mermaid
flowchart LR
    subgraph Mac["Your Mac"]
        App["ConceptStudio<br/>SwiftUI app &amp; native CLI"]
        Folders[("Production &amp; adapter folders<br/>scenes, takes, World pin, job.yaml")]
    end
    APIs["AI APIs (optional)<br/>ChatGPT · OpenRouter · OpenAI · Gemini · Anthropic · vLLM"]
    HF[("Hugging Face Hub<br/>models, RefPacks, H3 cache, Worlds, datasets, LoRAs")]
    subgraph Serverless["RunPod Serverless (default for renders)"]
        H3Native["Native H3 · 5090 / 4090 split<br/>h3_serverless.py"]
        Solar["Full scene and repairs · solar_serverless.py"]
        ComfyQ["H3 PRO &amp; LTX-2.5 queues · RefPack VAE<br/>render / ltx / refpack_serverless.py"]
    end
    subgraph Pod["Dedicated RunPod Pod (training &amp; data preparation)"]
        Agent["podagent (:8800)<br/>auth HTTP &amp; /watchdog"]
        Trainer["AI Toolkit · LTX · musubi · vLLM · ComfyUI"]
        Agent --> Trainer
    end
    Connector["Local AI app via MCP"] -->|saved film| App
    App --- Folders
    App -->|prompts, captions, stills, voices| APIs
    App -->|publish / pin / fetch| HF
    App -->|render, reroll, sequence, repair, finish| Serverless
    Serverless -->|read-only HF secret| HF
    App -->|rent, budget, train, monitor| Agent
    Trainer -->|datasets &amp; adapters| HF
```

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

## Development and verification

- **CI routing and gates:** [.github/scripts/changed-areas.sh](../.github/scripts/changed-areas.sh)
  routes pull requests to the jobs they can affect, while pushes to `main` run everything:
  - `swift (app/)` builds tests once (`swift build --build-tests -Xswiftc -gnone`), runs UI/H.264,
    media and app Swift test suites under `.github/scripts/swift-test-watchdog.sh`, and runs Python
    script tests (`scripts/tests/test_*.py`, including manual validation, release signing fixtures
    and dSYM stack symbolication).
  - `swift style and PrevisCore` runs `swiftlint lint --strict --quiet`, `swiftformat --lint`, and
    the standalone `PrevisCore` build and test suite.
  - `pod` matrix tests and lints `agent`, `podctl`, `trace` and `scripts` with `pytest`, `ruff
    check`, `ruff format --check` and `ty check`.
  - `.github/workflows/render.yml` exercises CPU render nodes, standalone H3 graphs and native H3
    handler checks; `.github/workflows/native-h3-image.yml` builds and checks the lean native H3
    worker targets.
- **Pinned tool versions:** `uv`, `ruff`, `ty`, `swiftlint`, `swiftformat` and `bun` are pinned in
  [mise.toml](../mise.toml) (`mise install`); Xcode and `mise` versions are pinned in
  [.github/workflows/ci.yml](../.github/workflows/ci.yml).
- **Offline tests by construction:** Swift tests inject `HTTPTransport` / `FakeModelClient` /
  scripted pod fixtures; pod agent tests inject fake GPU inventories and local subprocesses;
  `podctl` tests use an HTTP mock transport. No unit test requires a live GPU, Docker or external
  network.
- **Manual and screen verification:** `python3 scripts/manual.py` validates every bold UI control
  label in `Manual.md` against Swift string literals, checks the declared figures and validates
  single-owner resolution of every manual glossary headword against the in-app catalog.
  Opt-in offscreen SwiftUI preview renders (`scripts/render-app-preview.sh` and
  `scripts/capture-manual.sh`) check light/dark framing and produce release manual figures.
- **Decisions and evidence:** [ADR-LOG.md](ADR-LOG.md) preserves accepted owner decisions verbatim;
  [APP-STATUS.md](../app/docs/APP-STATUS.md), [SERVERLESS-RENDER.md](../app/docs/SERVERLESS-RENDER.md),
  [POD-STATUS.md](../pod/docs/POD-STATUS.md) and [ROADMAP.md](../ROADMAP.md) separate source
  checks, live GPU/app screenings and public releases.
