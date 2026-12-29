# ConceptStudio CLI

The Mac executable includes `production` for a saved film and `caption` for training data.
It shares the window’s edit and captioning code. Current source also supports screenplay
queries and a [local MCP connector](../app/docs/RUNNING.md#connect-an-ai-app).
Those two features arrived after [1.2](https://github.com/RationallyPrime/concept-studio/releases/tag/v1.2.0).

## Locate the executable

Choose **one** of the two setups below. Use the same Terminal window for the examples.

### Installed app

Open the exact production folder once with **File → Open project…** to grant Studio
access. Save and close it. Use absolute paths and export inside the project. The sandbox
can resolve a relative path under the app’s container.

```sh
studio="/Applications/ConceptStudio.app/Contents/MacOS/ConceptStudio"
"$studio" production --help
"$studio" caption --help
```

### Source checkout

From the [repository root](../README.md#build-from-source), build the command for development.
Use this setup to work with files in the repository, including the caption example below.

```sh
swift build --package-path app --product ConceptStudio
studio="$(swift build --package-path app --show-bin-path)/ConceptStudio"
"$studio" production --help
"$studio" caption --help
```

## `production` — inspect, edit and export a saved film

`ConceptStudio production` (`app/Sources/ConceptStudio/Production/ProductionCommand.swift`) uses
the same cut resolution, trim mapping, loudness measurement, subtitle generation and export logic
as Take review and Edit. **No `production` subcommand renders a take or spends money.**

Save your work before changing `scene.json`. Current source reloads an open cut after a saved edit. Close the project first on 1.2.

### Commands at a glance

| Subcommand | Purpose |
| --- | --- |
| `production inspect PROJECT [--scene ID]` | List scenes in story order or inspect one scene. The JSON includes revisions, shots, readable takes, verdicts, changes to appearances, timing, cost estimates and placements. |
| `production script PROJECT` | [Read a screenplay and follow its links](#look-up-the-screenplay-in-terminal) in builds after 1.2. |
| `production spend PROJECT` | Print the same Render costs report shown in **Compute → Production costs…** (`lines`, `estimatedCost`, `knownEstimate` and `perChosenTake` when all attempts have prices and a take is chosen). |
| `production choose PROJECT --scene ID --shot ID --take ID [--revision R] [--accept-moved-trims] [--dry-run]` | Select a delivered take for a shot. Updates **every placement** of that shot in the scene while mapping trims by time. Stops and lists moved trims unless `--accept-moved-trims` is supplied. Changing a take or trim leaves any existing placement finish out of date so export falls back to the source take. |
| `production trim PROJECT --scene ID --placement ID --in-frame N --out-frame-exclusive M [--revision R] [--dry-run]` | Set which source frames one placement plays. Frames are zero-based and `M` is exclusive (`12` to `47` inclusive in Edit is `--in-frame 12 --out-frame-exclusive 48`). |
| `production export PROJECT --out FOLDER [--scene ID] [--codec prores\|h264] [--subtitles] [--revision R]` | Write one movie (`prores` default, or `h264`) using saved trims, finishes and loudness targets. Add `--subtitles` to write an `.srt` file beside the movie (stops if nobody speaks in the cut). |

### Example workflow (City Lights practice project)

Work on a copy of the practice film from **Help → ConceptStudio Help → User manual**.
Set `P` to the unpacked folder containing `production.json`. Start with two read-only commands.

```sh
P="$HOME/Movies/City Lights"
"$studio" production inspect "$P"
"$studio" production spend "$P"
```

Find *Rooftop scene* in `scenes`. Use these values from its JSON, preserving capitalisation.
Replace the sample strings before running the next block.

```sh
SCENE_ID="Rooftop scene's id"
REVISION="Rooftop scene's revision"
SHOT_ID="id of Arrival in shots"
TAKE_ID="id of a different completed take in Arrival's takes"
PLACEMENT_ID="id in placements where shotID matches Arrival"
"$studio" production choose "$P" --scene "$SCENE_ID" --shot "$SHOT_ID" \
  --take "$TAKE_ID" --revision "$REVISION" --dry-run
```

Look for `saved: false` and read `movedTrims`. Each placement plays the chosen take.
If any trim would shift, inspect the proposed frames before adding `--accept-moved-trims` to
the save command. A placement’s `inFrame` and `outFrameExclusive` use the take’s own frame
rate. Its `timelineStartFrame` and `timelineEndFrameExclusive` use the cut’s 24 fps clock.

**Save the new choice** only when the preview matches your intention.

```sh
"$studio" production choose "$P" --scene "$SCENE_ID" --shot "$SHOT_ID" \
  --take "$TAKE_ID" --revision "$REVISION"
```

Copy `scene.revision` from that result into `NEW_REVISION`. A stale revision stops the
operation. Preview trimming just the selected placement to frames 12 through 47 inclusive.

```sh
NEW_REVISION="revision from the saved scene"
"$studio" production trim "$P" --scene "$SCENE_ID" --placement "$PLACEMENT_ID" \
  --in-frame 12 --out-frame-exclusive 48 --revision "$NEW_REVISION" --dry-run
```

**Save the trim and export** the scene to an existing folder. Run the export after the trim succeeds.

```sh
"$studio" production trim "$P" --scene "$SCENE_ID" --placement "$PLACEMENT_ID" \
  --in-frame 12 --out-frame-exclusive 48 --revision "$NEW_REVISION"
```

```sh
mkdir -p "$P/Exports"
"$studio" production export "$P" --scene "$SCENE_ID" --out "$P/Exports" --codec h264
```

**Whole-film export vs single scene:** omitting `--scene` exports every scene's cut in story order.
Unlike **Play film** in the window (which skips empty scenes and shows a notice), headless
`production export` refuses to write a partial film and stops naming any omitted scene—such as
*Night market* in the unpacked *City Lights* project. Keep `--scene` until every scene has a cut.
`--revision` requires `--scene`.

### Interpreting an inspection

A shot lists readable attempts once, including failed and unselected ones. Check
`unreadableTakes` and placement `issue` fields before exporting. `estimatedCost` is absent
when unknown. `serverlessDelayMS` measures queue delay and `serverlessExecutionMS`
measures execution. Earlier rentals may record `approvedHourlyRate`, `appliedJobCap`
and `authorizedCeiling`.

`production spend` counts each recorded job once, including repairs and finishes. Pending
jobs without receipts do not appear. Check Compute for the queue and your provider for
startup, idle time, storage and final charges.

### Look up the screenplay in Terminal

Use `P`, `SCENE_ID` and `SHOT_ID` from the same production. In the current practice project,
choose **Add screenplay…** on Production, select *City Lights.fountain* in the unpacked folder
and [link a passage](../app/docs/manual/Manual.md#follow-the-script-through-the-cut) before querying its shot.
For a checkout, the [sample script](../app/Tests/Fixtures/Screenplay/City%20Lights.fountain) is also available separately.

`production script` reads the [Fountain](https://fountain.io) file in the project's `Screenplay` folder with the links
confirmed in Studio. It changes neither and contacts nothing.

```bash
"$studio" production script "$P"
"$studio" production script "$P" --find "CLICK"
"$studio" production script "$P" --scene "$SCENE_ID" --shot "$SHOT_ID"
```

On its own it lists the scene headings, each with how many of its actions, sounds and spoken lines are in the cut,
planned or without a shot. `--find` returns every place the words appear, `--passage` one passage,
`--heading` everything under one heading, `--scene` the passages linked to a scene of the film, and `--all` the
whole script. `--nearby N` sets how many neighbouring passages to include. Each passage has its text, kind,
speaker, heading, line in the file and links. A link gives the shot, its chosen take and every placement with
source and timeline frames, as `inspect` does. `voice` names the character the
director chose for a speaker, their approved performance and whether it says this line. `coverage` is one of these,
and is absent when nothing is linked:

| `coverage` | Meaning |
| --- | --- |
| `in_cut` | A linked shot plays in the cut |
| `no_movie` | It has a placement without a take to play |
| `not_in_cut` | The shot is linked but has no placement |
| `scene_only` | Only a scene is linked, to the passage or its heading |
| `missing` | The linked scene or shot is gone or can't be read |

A passage ID contains the start of the file's `revision` and stops working when the file changes. When a passage has one unambiguous match after a rewrite, its link follows it. `linksKeptThroughRewrite` counts these matches.
The others are in `linksToReview` and point nowhere until the director settles them in Studio. Their `reason` is
`changed`, `unclear` or `gone`, and `candidates` lists the passages they could be now. Links are saved in
`screenplay.json` beside `production.json`, with the text of each script version they were confirmed in.

---

## `caption` — validate, inspect and run training captions

`ConceptStudio caption` (`app/Sources/ConceptStudio/Caption/CaptionCommand.swift`) runs directly
on `ConceptCore`, sharing the job schema, skill/profile loader, prompt builder, trigger validator,
`Runner`, sidecar sink and private-default `HubFolderSink`.

### Check a job without paying for inference

**Installed app.** Use the absolute path to a job the sandbox can read. A project
permission used by `production` does not imply that `caption` can open an arbitrary file.
If access is denied, use the checkout executable.

```sh
"$studio" caption validate "/absolute/path/to/your/job.yaml"
```

**Source checkout only.** From the repository root with the development executable selected,
try the included fixture.

```sh
"$studio" caption validate app/Examples/job.example.yaml
"$studio" caption show-prompt app/Examples/job.example.yaml solo.png
"$studio" caption show-prompt app/Examples/job.example.yaml solo.png --critic
```

The [example job](../app/Examples/job.example.yaml) has three samples (two mapped, one unmapped).
`validate` checks the job schema, selected skill/profile and endpoint syntax. `show-prompt` prints
the exact assembled writer or critic instructions for a mapped sample. Neither inspects image
pixels or contacts a model provider.

### Choose instructions

Choose the profile for the **model being trained**: `h3-image` for MiniMax-H3-Image, `h3-still`
for still images training the H3 video model, `h3-video` for H3 moving clips, `flux-image`,
`ltx-image`, `ltx-video`, `plain`, or `short-caption`. (T2VA, I2VA, FL2VA and L2VA describe
render-time conditioning modes, not bundled training caption profile names.) See the
[bundled profiles](../app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/references/profiles).

The job defines each trigger, concept category and per-sample locator (`null` holds a sample for
review). Keep controllable attributes (clothing, lighting, pose, setting) explicit so the trigger
stays separable from them.

Job-defined relative `skill` and `.md` `profile` paths resolve against the job file's directory;
CLI overrides `--skill DIR` and `--profile NAME_OR_PATH` resolve against the current working
directory. Pass the same overrides to `validate`, `show-prompt` and `run`.

### Shared adapter project folder

The CLI and ConceptStudio share one layout:

```text
my-project/
  job.yaml              concepts, per-sample mappings, skill/profile and endpoints
  images/
    0001.png
    0001.txt            caption
    0001.json           response record, including source: human for final edits
  skill/<name>/         optional project-owned custom skill
  references/           ConceptStudio only: reference images; never published
  results/<run-id>/     ConceptStudio only: downloaded training result
  .conceptstudio/       ConceptStudio only: local settings, caches and edit backups
```

### Check selection and run

From an adapter project folder, use the checkout executable to inspect the selection before spending on inference.

```sh
"$studio" caption run job.yaml --images images --out images --dry-run
```

Confirm `sourceCount`, `selectedCount`, `needsMapping` and `destination`. `--dry-run` may contact
Hugging Face to list a remote `--repo` source, but always stops before model inference. Use
`--only SAMPLE_ID` to narrow a run.

When ready to run inference, configure provider keys in the environment (or `VLLM_BASE_URL` /
`VLLM_API_KEY` for a local server) and remove `--dry-run`. Available options include
`--endpoint PROVIDER:MODEL`, `--critic-endpoint PROVIDER:MODEL`, `--concurrency N`, `--overwrite`
(existing human-final records remain protected), `--to-repo OWNER/NAME`, `--revision REV`,
`--caption-column COL`, `--message MSG` and `--no-push`. Inspect `_summary.json` alongside the
written `.txt` and `.json` sidecars.

### Hugging Face datasets

Set `HF_TOKEN` or sign in with `hf auth login`. Hub uploads and write-backs require **private**
datasets and verify visibility before committing.

| Purpose | Command after `"$studio" caption` |
| --- | --- |
| Download a dataset | `hf pull --repo OWNER/NAME --to DIR [--revision REV] [--caption-column COL] [--overwrite]` |
| Download a saved job | `hf fetch-job --repo OWNER/NAME --to JOB [--revision REV]` |
| Publish a job to a private dataset | `hf push-job JOB --repo OWNER/NAME [--revision REV] [--message MSG]` |
| Preview local caption write-back | `hf write-back --images DIR --repo OWNER/NAME --no-push` |
| Inspect a remote selection | `run JOB --repo OWNER/NAME --out DIR --dry-run` |

Remove `--no-push` only when you intend to commit to the Hub. Note that `caption run ... --no-push`
still executes paid caption inference—only `--dry-run` skips inference.

### Video evidence

Supply the exact approved training clip. A sampled image sheet shows composition and motion across
frames, not spoken audio or verified silence. Check provider video support (`google` inline at
24 fps, `openrouter` and `vllm` `video_url`, below the 20 MiB encoded request limit) and the
target model profile before captioning clips. See the
[training policy](../app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/SKILL.md)
and [source notes](../app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/references/sources.md).

---

## `shots-export` — headless Blockout package export

A separate Swift executable product, `shots-export` (`app/Sources/ShotsExportTool/`), exports
Blockout/Shots packages headlessly using `ShotsMedia`. See
[app/docs/shots/COMMAND-LINE.md](../app/docs/shots/COMMAND-LINE.md) for its flags and output
layout.
