# ConceptStudio CLI

The Mac executable includes `production` for a saved film and `caption` for training data.
It shares the window’s edit and captioning code. Current source also supports screenplay
queries and a [local MCP connector](../app/docs/manual/Manual.md#edit-with-an-ai-app).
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

Use `"$studio" production --help` for the flags supported by your build. The following
exercise uses a disposable copy and lets you compare a preview with the saved result.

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

The query returns the linked shots, chosen takes, placements and the approved performance
for a line. If the script changes, query it again for current passage IDs. Check
`linksToReview` for passages that need a decision in Studio.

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

Use the profile for the model you are training. The [bundled profiles](../app/Sources/ConceptCore/Resources/Skills/diffusion-training-captioner/references/profiles)
define the expected output. See [ConceptCore invariants](../app/docs/CORE-SPEC.md) for
portable paths, video evidence and human edits.

### Check selection and run

From an adapter project folder, use the checkout executable to inspect the selection before spending on inference.

```sh
"$studio" caption run job.yaml --images images --out images --dry-run
```

Confirm `sourceCount`, `selectedCount`, `needsMapping` and `destination`. `--dry-run` may contact
Hugging Face to list a remote `--repo` source, but always stops before model inference. Use
`--only SAMPLE_ID` to narrow a run.

Use `"$studio" caption --help` for supported options. A remote dry run can read a dataset.
`--no-push` alone still allows paid captioning. For a local preview of which edits would be
published, set `HF_TOKEN` or sign in with `hf auth login` and use your private dataset.

```sh
"$studio" caption hf write-back --images images --repo OWNER/NAME --no-push
```

## `shots-export` — headless Blockout package export

A separate Swift executable product, `shots-export` (`app/Sources/ShotsExportTool/`), exports
Blockout/Shots packages headlessly using `ShotsMedia`. See
[app/docs/shots/COMMAND-LINE.md](../app/docs/shots/COMMAND-LINE.md) for its flags and output
layout.
