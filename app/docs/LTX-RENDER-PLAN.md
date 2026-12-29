# LTX-2.5 render plan (BETA-PLAN B5)

> **Historical plan.** The rental instructions describe 13 December. See [current Serverless routes and evidence](SERVERLESS-RENDER.md#screening-the-render-queues) for LTX clips, drafts, Ingredients and Pixel 2×.

## Implementation status, 13 December 2026

The owner chose a model per shot and a production default for new shots. Missing selections
mean H3. Existing shots keep their own selection when the production default changes.

Use **Setup → Render model → LTX-2.5**, then enter a passage of action and sound. Leave the
frame wells empty, supply a first frame, or supply both. Cast supports **Text only** and
retrieved LTX-2.5 training checkpoints. Keep the character trigger in the Shot text. Render
on a managed pod with **Include LTX-2.5 Clip weights** selected. The RunPod template's Hub
read secret must have access to the [gated model](https://huggingface.co/Lightricks/LTX-2.5).
The guard covers startup and the extra 39.71 GB download. A missing model or node fails
preflight before the app uploads the keys or adapter. The H3 serverless worker cannot run it.

The native workflows use 24 fps, 9 to 993 frames on the 8k + 1 grid, an INT8 distilled
transformer, INT8 projected Gemma 4, and BF16 video and audio VAEs. Text and first-frame
clips sample at half size then use the 2× latent upscaler. Paired keys use one full-size
pass with both guides removed before decoding. The five file paths, exact revisions and
SHA-256 digests live in the `ltx` group in [the manifest](../../pod/images/render/weights.txt).
For a standalone render image select `RENDER_WEIGHT_GROUPS=ltx` for these weights alone.

Six app graphs passed prompt validation on pinned CPU ComfyUI `4fcb662` with model menus
and synthetic inputs. The app also accepted that node inventory. These tests establish graph
compatibility only. The [later GPU comparison and mixed export](APP-STATUS.md#training-and-filmmaking-on-main)
checked a real adapter with two keys. Likeness and the standard rental path remain open.
The original proposal below records the design rationale. The owner decision above supersedes the open selection question.

## Summary

Pick LTX-2.5 on a shot and render it there. Takes come back with sound, made from the shot's
prompt alone, from a first frame, or from a first and a last frame, with a character adapter
the app trained on LTX-2.5. Review, Choose, Edit, finishing and export work as they do for an
H3 take, and one scene can hold shots from both models.

The first version renders Clips only. Long takes, picture references and repairs stay H3-only,
and the shot page says so where the control would be.

The owner chose LTX-2.5 on 2026-12-09 as the second render model ADR-0007 asks for
(`docs/ADR-LOG.md`). The candidates and the licence text behind the choice are in the owner's
private notes. **Proposal** applies to everything below: scope, names, order and wording. The
points that are the owner's to decide are listed at the end, each with a recommendation.

Source references are relative to `app/Sources/ConceptStudio/` unless they begin with `app/`,
`pod/` or `docs/`, and describe `main` at `1372dbe`.

## What is there today

| Area | State |
| --- | --- |
| Training | The app trains LTX-2.5 adapters on the Lightricks trainer image, on stills and clips, with the dev transformer and audio left out of preprocessing (`--skip-audio`). `Resources/Training/model-table.json` row `ltx-2.5`, `pod/images/Dockerfile.ltx`, `pod/agent/src/podagent/ltx_rules.py`. |
| Previews | Comparison clips after training come from the trainer's own one-stage command, not from ComfyUI. `pod/scripts/generate_results.py`. |
| Render image | ComfyUI at `4fcb662`. That commit has the LTX node files (`comfy_extras/nodes_lt.py`, `nodes_lt_audio.py`, `nodes_lt_keyframes.py`, `nodes_lt_upsampler.py`) and `comfy/ldm/lightricks`. No LTX weights are listed and no LTX graph exists. `pod/images/render/packs.txt`, `pod/images/render/weights.txt`. |
| Weight download | The render image fetches weight groups by name at start, checks each file's SHA-256, and sends `HF_TOKEN` when it is set. `pod/images/render/start-comfy.sh`. |
| Production render | Every production take is an H3 request. One checked-in graph, addressed by node number. Frame counts on H3's grid (17k+5 at 24 fps) in the Shots document itself. Prompts in H3's sectioned form. Adapter routes list only `minimax-h3` runs. Picture, RefMod and RefPack routes are H3 reference mechanisms. `Production/TakeRequest.swift`, `Production/ShotPlanRoutes.swift`, `Resources/Cockpit/fixed-graph.json`, `app/PrevisCore/Sources/PrevisCore/Values.swift:327`. |
| Long take and repair | Both run on H3Forge nodes written for H3: context windows for the Long take, masked interval renoise for repairs. `pod/render/custom_nodes/ComfyUI-H3Forge`, `Production/TakeRepair.swift`. |
| Already model-neutral | Take records and receipts, the Compute job list and spending guard, Take review, Edit, export, and finishing (SeedVR2 upscale and RIFE interpolation act on a rendered clip). The check of a frozen graph against the pod's installed nodes reads any graph. `Production/ProductionGraphCapabilities.swift`. |

ComfyUI's own documentation describes four LTX-2.5 workflows as natively supported: text to
video, image to video, first and last frame, and a three-stage quality recipe it calls DFR.
All four generate synchronized audio. The first three use a distilled int8 transformer, an
int8 Gemma 4 text encoder and the bf16 video and audio VAEs, all from the gated
`Lightricks/LTX-2.5` repository. The page states no VRAM figure, no minimum ComfyUI version
and no maximum clip length, and says nothing about loading a user's adapter.

## What is not known yet

Each of these changes what gets built, and none can be settled without a GPU.

1. **Whether the pinned ComfyUI runs those workflows.** The node files are present at the
   pin; the documentation says to update to the latest build if nodes are missing. If the pin
   has to move, the H3 Clip and Long take graphs must be shown unchanged on the new pin,
   because ClipLoops imports ComfyUI internals.
2. **Whether an adapter from the app's trainer loads in ComfyUI as it is,** or needs its keys
   converted first.
3. **Whether an adapter trained on the dev transformer holds its likeness on the distilled
   one** the ComfyUI workflows use. If it does not, production renders need the dev
   transformer (42 GB, more steps).
4. **What an adapter trained without audio does to the generated sound.**
5. **Memory, time and length.** Peak VRAM and seconds per take at the sizes the app would
   offer, and how long a clip stays coherent. The trainer's table stops at 257 frames.
6. **Frame rate.** The documented default is 24 fps, which matches H3 and lets one scene
   hold both. Confirm that 24 fps is a first-class setting and not just one example.

## First version

**In.**

- The **Clip** recipe on LTX-2.5, at 24 fps, with frame counts on LTX's grid (8n+1). The
  render limit follows the audio node’s 1,000-frame input range. The trainer’s 257-frame
  preview limit applies only to training. Measure usable length on each GPU.
- Keys: none, a first frame, or a first and a last frame, from the same shot keys H3 uses.
- Sound generated with the picture.
- **Adapter** routes for adapters trained on LTX-2.5, and **Text only** routes.
- Take review, Choose, Edit, upscale, interpolation and export, and H3 and LTX shots in one
  scene.

**Out, and shown as unavailable with the reason.**

- **Long take.** The window engine is H3-specific. An LTX shot is limited to the Clip length.
- **Reference routes** (pictures, RefMod, RefPack). They are H3's reference mechanism. LTX's
  equivalent is a separate reference adapter (`LTX-2.5-22b-IC-LoRA-Ingredients`), which
  would be its own slice with its own test.
- **Repairs** (span, region, dialogue line). They run on H3 nodes.
- **DFR,** the three-stage quality recipe. It is the natural second step once the plain Clip
  is accepted.
- Camera ControlNet and the H3 turbo choices, which have no LTX counterpart here.

## Slices

### L1 — Pod proof (S, GPU, with the owner)

**Result.** The six unknowns above have measured answers, and the owner has seen the takes.

Rent one GPU with the current render image. Fetch the LTX-2.5 files ComfyUI's workflows name
and an adapter the app has trained on LTX-2.5. Run ComfyUI's own text, image and
first-and-last-frame workflows unchanged: without the adapter, then with it on the distilled
transformer, then with it on the dev transformer. Three seeds each where likeness is being
compared. Record peak VRAM, time, the longest length that holds, the frame rate, and whether
the pin and the adapter file worked as they are. Put the takes in front of the owner; his eye
decides whether the likeness holds on distilled, not a score.

No app or image code is written for L1. It can be the first item of the joint GPU acceptance
session or a short rental of its own. Either way the GPU, rate and cap are stated and agreed
before anything is rented.

### L2 — LTX on the render image (M)

**Result.** A render pod that has been asked for LTX holds verified LTX weights and can run
the app's LTX graph.

- Add an `ltx` weight group to `pod/images/render/weights.txt` with the files L1 settled on,
  each pinned to a revision and a SHA-256 like the H3 rows. The repository is gated, so the
  download uses the user's own Hugging Face token; the rental must pass it, as the training
  rental does. An H3-only rental downloads none of it.
- Check in one LTX Clip graph in ComfyUI's API form, derived from ComfyUI's own templates at
  a recorded commit, with the keys optional and an adapter slot.
- Extend the graph contract test: every node in the LTX graph is provided by the pinned
  ComfyUI or a pinned pack, and every input the app drives exists on that node.
- If L1 showed the ComfyUI pin must move, move it here and show one H3 Clip and one H3 Long
  take unchanged at the same seed, as P4.5 did.
- Converting adapter keys, if L1 showed it is needed, happens once when the adapter is staged
  on the pod, and the take records both digests.

The combined production image (PRODUCTION-PLAN P6) is built on the AI Toolkit trainer; LTX
training lives on its own image. Training an LTX adapter and then rendering with it therefore
uses the existing explicit image swap. Putting both on one image is not in this plan.

### L3 — LTX-2.5 on the shot page (L)

**Result.** The owner's summary above, in the app.

- **The shot plan names its render model.** A production has a default and a shot can
  differ. Plans saved before this read as H3 and render exactly as they did.
- **Length and frames follow the model.** The plan strip and the blocking editor snap to the
  chosen model's grid and show the effective frame count and duration. Changing a shot's
  model re-snaps its length and lists what does not carry over (a Long take, a reference
  route, an adapter trained on the other model) as issues to fix, not silent changes.
- **The inspector offers only what the model supports:** recipes, key modes, route methods
  and settings. An unavailable control stays visible, disabled, with its reason.
- **The prompt takes LTX's form:** one passage of prose with the sound described in it, and
  none of H3's section headings or picture labels. It is written from the same shot facts.
- **The request is built from the LTX graph** and goes through the existing freeze, submit,
  receipt and collection path. The take records the model, its weight revisions and the graph
  it was sent. Review, Choose, Edit and finishing need no knowledge of which model made a clip.
- **Blocked states name the remedy:** an adapter that was trained on H3 ("Train it on
  LTX-2.5 or use Text only"), a Hugging Face account that has not accepted the LTX licence,
  no token in Settings.
- **The quote says "duration not measured"** until L1 and L5 have produced timings for this
  model, as the H3 quote does for an unmeasured combination.

**Behaviour tests.** Capture the POST for an LTX take with the Comfy stub and compare it to
`submitted.json`. Open a plan saved before this change and confirm it renders the same H3
request bytes as before. Switch a shot from H3 to LTX and back: frames snap both ways and the
issues list appears and clears. A reference route or a Long take on an LTX shot blocks before
dispatch. An LTX take offers finishing and refuses repair. A scene with one H3 and one LTX
placement exports with both at their own lengths.

### L4 — Licence notices (S, with BETA-PLAN B3)

The words need the owner's approval with the rest of B3.

- An **LTX-2.5 notice** in the terms and where LTX is first chosen. Plainly: the weights are
  downloaded with your own Hugging Face account after you accept Lightricks' licence there;
  a business that earns $10 million or more a year, counted together with its affiliates,
  needs a paid licence; whatever you earn, a product or service that competes with Lightricks'
  own, or is made to replace it, needs a separate commercial licence; an adapter you train on
  LTX stays under that licence when you share it; do not use it to impersonate a person
  without consent; say that a result is machine-made where that matters; do not remove
  provenance marks. Link the licence text. The wording in `TERMS.md` section 3 is the approved
  one; the notice follows it.
- The same adapter sentence where the app publishes an LTX adapter to the Hub.
- Done 2026-12-09: the model table names the earlier LTX-2 Community License (`LICENSE-2`)
  for LTX-2.3 and the LTX-2.x one for LTX-2.5, as Lightricks' README assigns them.
- Read 2026-12-09: Gemma 4 is released under Apache 2.0, which asks nothing of someone who
  only runs it. LTX-2.5 ships its own fine-tuned Gemma 4 encoder inside the gated repository,
  and neither Lightricks' README nor its model page says which licence covers that file. Open
  point for the notice: treat it as covered by the LTX-2.x licence it is distributed under.

### L5 — Acceptance (GPU, with the owner)

On one priced GPU: render an LTX Clip from a first and a last frame with an LTX adapter, two
takes, and hear its sound. Review, Choose, upscale it, place it in a scene beside an H3 shot
and export. Read the take's inspector for its model, revisions and seed. Then render one H3
Clip to confirm nothing changed. Record VRAM, time and spend, and put the timings into the
quote.

## Order

L1 first: its answers decide L2's weight list and whether the ComfyUI pin moves. L2 and L3
follow, with L4 alongside B3. L5 closes it. None of this blocks the first beta build, which
can go to testers who may use H3.

## Owner decisions

Answered 2026-12-09, in the owner's words where quoted.

1. **First-version scope: as written** ("1)a"). The In and Out lists above stand. A Clip with
   keys, sound and an adapter is a complete render, and each Out item needs its own GPU test.
2. **Where the model is chosen: open.** Per shot, with a default on the production
   (recommended), or once per production. Per shot lets one scene use LTX for a single shot
   and keeps every H3-only feature on the H3 shots; it also means a character needs an adapter
   for each model they appear in. Per production is simpler to explain and rules mixing out.
   The owner asked what a per-shot choice does to the H3-only features; L3 answers it (they
   stay visible and disabled on an LTX shot, with the reason) and the choice is still his.
3. **Which transformer: distilled for shots, dev for training** ("It defaults to distilled for
   shots and dev for training for LTX, that's the intended configuration"). The app offers
   Lightricks' own files only; custom checkpoints come later ("We can add custom checkpoints
   later"). L1 still measures whether an adapter trained on dev holds its likeness on
   distilled. If it does not, that goes back to the owner as a finding; it does not change
   this default by itself.
4. **When L1 is rented: inside the joint GPU acceptance session** ("3)a"), one rental and one
   sitting.

## Not in this plan

- Long takes, picture and reference-adapter routes, repairs and DFR on LTX.
- LTX-2.3 as a render model.
- LTX training on the combined production image, or moving LTX training to another trainer.
- Any change to how H3 renders.
