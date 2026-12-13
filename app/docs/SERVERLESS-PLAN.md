# Serverless RefPack builds: plan

Status: drafted 2026-12-11; RefPack serverless builds, Mac-side media preparation and Hub RefPack
publishing have shipped on `main` (see Measured and Steps below). One-take serverless H3 rendering
is documented in [SERVERLESS-RENDER.md](SERVERLESS-RENDER.md). Decisions marked **Owner** are Hákon's.

## Goal

Building a RefPack becomes a button press: the app sends the prepared media to a serverless
endpoint on the user's own Runpod account and gets the `.references.safetensors` back. No pod
rental, no boot, no guard, and nothing billed while idle.

Renders and training stay on pods. A render needs 40 GB checkpoints on a 96 GB card for long
sessions, and training runs for hours; cold-loading either per request costs more than it saves.

## What a RefPack build needs

`pod/scripts/build_reference_asset.py` (plus `reference_containers.py`, `reference_media.py`,
`reference_manifest.py`, `h3_recipe.py`) builds a pack from staged media. It loads only:

- the H3 video VAE, `vae/minimax_h3_video_vae_fp16.safetensors` (5.2 GB), and for audio the
  audio VAE, `vae/minimax_h3_audio_vae_fp32.safetensors` (0.6 GB), both from
  `Comfy-Org/MiniMax-H3`;
- torch, safetensors, Pillow, torchaudio and ai-toolkit's `minimax_h3` VAE modules.

No DiT, no text encoder, no ComfyUI. A 24–32 GB card is enough; the first step measures the
smallest card that encodes the largest pack the app allows.

## What Flash is, and what the app should use

Flash (`runpod-flash`, MIT) is Runpod's Python SDK and CLI for serverless. `flash dev` runs
decorated Python functions on remote workers with hot reload and live logs; `flash deploy`
packs the code and its pip dependencies into a tarball (1.5 GB cap, torch excluded), uploads it
through GraphQL mutations (`prepareFlashArtifactUpload`, `finalizeFlashArtifactUpload`), and
creates endpoints that run Runpod's `runpod/flash` base image, which installs the dependencies
and loads the tarball. It also has a client mode (`image=`) for a pre-built worker image, which
amounts to creating a template and an endpoint.

Three ways the app could create the user's endpoint:

| Option | How | Verdict |
|---|---|---|
| A. Re-implement `flash deploy` in Swift | Ship our built tarball; call Flash's GraphQL upload and endpoint mutations with the user's key | No: those mutations are the CLI's internals, undocumented and versioned with it |
| B. Our own worker image + REST | Build a serverless worker image in CI, push it to GHCR; the app creates a template and an endpoint through the documented REST API (`rest.runpod.io/v1`) with the user's key | **Recommended** |
| C. Runpod Hub listing | Publish the worker on the Hub; the app deploys from the listing | Later: needs `.runpod/hub.json` and `tests.json`, and Runpod's review |

Flash is still the right development tool for us: `flash dev` iterates the handler on a real
remote GPU without image builds. It does not ship in the app; a factory-settings Mac has no
Python, and the app is sandboxed Swift.

The endpoint is created by fixed app code, not by the language model. It is a fixed sequence of
calls against the user's billing account, where nothing should vary between users.

## Design

### Worker image

- `pod/images/Dockerfile.serverless-refpack`, bake target `refpack-serverless`: the H3 trainer
  image plus the Runpod SDK, with `pod/scripts/refpack_serverless.py` as its entrypoint. The
  handler wraps `build_reference_asset.py` unchanged. A slim CUDA + torch base was the plan, but
  ai-toolkit's `diffusion_models` package imports every model on import, so the VAE modules need
  the trainer's whole dependency set. A slimmer image is a later cold-start optimisation.
- Weights (decided 2026-12-11): the two VAE files sit alone in the public repo
  [RationallyPrime/MiniMax-H3-VAE](https://huggingface.co/RationallyPrime/MiniMax-H3-VAE),
  byte-identical to `Comfy-Org/MiniMax-H3` at `e5eb578`, with the licence and `NOTICE` the H3
  licence asks a redistributor to ship. The endpoint attaches that repo as a Runpod cached model
  (`/runpod-volume/huggingface-cache`), so download time is not billed. The worker reads the cache
  offline and falls back to `h3_recipe`'s pinned download if the cache is missing. Owner decision:
  the licence's territorial clause is ignored until MiniMax asks; then we comply.
- A warm worker keeps each VAE loaded across jobs.
- Built and pushed like the other images; the app pins the tag it was released with.

### Endpoint on the user's account

Created on the first RefPack build with no pod running, after one confirmation sheet (once per
Runpod account):

1. `POST /v2/templates`: serverless template, our image, the VAE repo in its env.
2. GraphQL `saveEndpoint`: that template (linked, not copied); workers min 0, max 1; idle
   timeout 5 s; execution timeout 10 min (the hung-job guard); FlashBoot; CUDA 13 minimum; the
   VAE repo in `modelReferences`. REST v2 has no `modelReferences`, which is why this one call is
   GraphQL. GPU pools 24–48 GB until step 1's measurement picks them.
3. The endpoint and template IDs are stored per Runpod key. A new image tag `PATCH`es the
   template. An endpoint deleted in the console is replaced, and its template removed.
   `removeRefPackEndpoint()` deletes both; where it sits in the UI is open.

`RunPodServerless.releasedWorkerImage` pins the measured image; a development build can name
another with `CONCEPT_STUDIO_REFPACK_WORKER_IMAGE`.

### Job transport

Serverless requests are capped at about 10 MB. The app can prepare media at the build's target
size first (the image-area setting from the RefPack redesign, #182, default 0.7 MP), so a typical
pack is small:

- Inline: if the prepared inputs fit, send them base64 in `input` and get the pack back the
  same way. The worker's own resize then becomes identity; a parity test pins that the Mac's
  resize produces the same bytes the worker would.
- Large packs (long videos): the app uploads the inputs to a private HF dataset on the user's
  account (as it already does for training datasets), and the job carries the repo, revision
  and paths. Users without a
  Hub account get "this pack is too large to build without a Hugging Face account" until the
  queued no-Hub upload feature exists.

Jobs go through `/run` + status polling, never `/runsync` (60 s cap; cold starts exceed it).

### App changes

- `ComputeService`: a serverless route for `build-reference-asset`; the pod route stays for
  users who already have a pod running.
- RefPack build UI: the button shows "Building on Runpod serverless" with queue, cold start and
  run phases from the job status; cancel calls `/cancel`.
- DevTrace and tester telemetry: endpoint creation, job phases, cold-start time, cost estimate.

## Measured (2026-12-11)

Image `refpack-serverless-20261211-8b2f592`, synthetic media, one endpoint per pool. Times are
Runpod's (`delayTime` = queue and cold start, `executionTime` = billed worker time) plus the
worker's own build time.

| Pool (card it landed on) | Job | Pack | Delay | Build | Billed | Peak VRAM |
|---|---|---:|---:|---:|---:|---:|
| ADA_24 (RTX 4090) | 6 pictures + voice, cold | 51 MB | 42 s | 41 s | 78 s | 6.1 GB |
| ADA_24 (RTX 4090) | same, warm | 51 MB | 2 s | 1.8 s | 33 s | 6.1 GB |
| ADA_24 (RTX 4090) | 10 s 720p clip, warm | 200 MB | 2 s | 40 s | 173 s | 13.2 GB |
| ADA_48_PRO (PRO 6000 MIG 2g.48gb) | 6 pictures + voice, cold | 51 MB | 297 s | 21 s | 51 s | 6.2 GB |
| ADA_48_PRO (PRO 6000 MIG 2g.48gb) | same, warm | 51 MB | 2 s | 1.7 s | 26 s | 6.2 GB |
| ADA_48_PRO (PRO 6000 MIG 2g.48gb) | 10 s 720p clip, cold | 200 MB | 24 s | 54 s | 164 s | 12.6 GB |
| AMPERE_24 (L4) | 6 pictures + voice, cold | 51 MB | 347 s | 36 s | 80 s | 6.1 GB |
| AMPERE_24 (L4) | same, second job | 51 MB | 7 s | 33 s | 55 s | 6.1 GB |
| AMPERE_24 (L4) | 10 s 720p clip, warm | 200 MB | 2 s | 104 s | 265 s | 13.2 GB |
| AMPERE_24 without L4 (RTX A5000) | 6 pictures + voice, cold | 51 MB | 250 s | 29 s | 76 s | 6.1 GB |
| AMPERE_24 without L4 (RTX A5000) | same, warm | 51 MB | 5 s | 2.9 s | 49 s | 6.1 GB |
| AMPERE_24 without L4 (RTX A5000) | 10 s 720p clip, warm | 200 MB | 3 s | 67 s | 223 s | 13.2 GB |

### Compressed packs (image `refpack-serverless-20261211-fb561dd`)

A pack is 99.6% the reference pictures stored as float32 pixels, so the worker now deflates each file
before streaming it (raw DEFLATE, level 6) and the app inflates it and checks size and SHA-256 as before.
Measured on the app's pools (`AMPERE_24,-NVIDIA L4,ADA_24,ADA_48_PRO`; it landed on a PRO 6000 MIG
2g.48gb slice):

| Job | Pack | Sent | Delay | Build | Billed | Transfer |
|---|---:|---:|---:|---:|---:|---:|
| 6 pictures + voice, cold | 51 MB | 5.8 MB | 33 s | 21 s | 30 s | 7 s |
| same, warm | 51 MB | 5.8 MB | 0.2 s | 2 s | 11 s | 8 s |
| 10 s 720p clip, warm | 200 MB | 18.9 MB | 0.2 s | 37 s | 58 s | 21 s |

Uncompressed, the same jobs billed 26–51 s and 164 s on that slice. A live build through the app's own
code (`GPUWorkspace.buildReferenceAsset`) published the 51 MB pack intact, 63 s from a cold endpoint.

- Packs are far past the 10 MB `/run` result cap, so the worker streams them back in 512 KiB parts
  (Runpod caps one streamed item at 1 MB). Streaming, not building, is most of the billed time:
  about 1.2–1.3 MB/s. Every file arrived intact (size and SHA-256).
- 6–13 GB of VRAM: any 24 GB card is ample. Pools are `AMPERE_24,-NVIDIA L4,ADA_24,ADA_48_PRO`:
  24 GB Ampere is $0.75/h serverless against $1.34/h for a 4090. The L4 is excluded: it built the
  clip 2.6× slower than a 4090 (265 s billed against 173 s), so it saved only 14% on a clip and
  made the user wait longer. Runpod honours the exclusion: the next run landed on an A5000, which
  costs 17% less than a 4090 for a warm character pack (1.0¢ against 1.2¢) and 28% less for the clip
  (4.6¢ against 6.4¢), but takes about 30% longer on the clip. The 3090 had no serverless capacity
  at CUDA 13. No 5090
  (`ADA_32_PRO`) was free to measure.
- Cold delay depends on whether the host already has the image: 42 s on the 4090, 297 s on the
  48 GB slice, 347 s on the L4.
- Runpod keeps a deleted endpoint's template for up to 90 minutes; removal leaves it.
- Later: faster transfer (parallel stream reads, or the HF transport of step 4) would cut the
  billed time for clip packs most.

## Steps

1. Measure on a Flash dev endpoint (`flash dev`, our handler, the real scripts): cold start,
   build time and peak VRAM for a 6-picture pack, a pack with a 10 s clip and audio, and the
   largest pack the app allows; on a 4090, a 5090 and an L40S. **Owner** go: it bills a few
   dollars.
2. Worker image + handler + CI Dockerfile check. Done; image built, pushed and pinned in the app.
3. App: endpoint lifecycle, inline transport, Mac-side media preparation, job phases, cancel. Done.
4. HF transport / publishing for RefPacks: private `<user>/conceptstudio-refpacks` publishing and
   pinned Hub reuse shipped for serverless rendering (#212, #214); large-input Hub transport for
   oversized serverless RefPack builds remains optional follow-up.
5. Acceptance: build a RefPack through the app on a fresh endpoint, then render a take with it
   on a pod; the pack must match one built by the pod path byte for byte. **Owner** go.

## Later

- Captioning: Runpod's vLLM worker gives an OpenAI-compatible endpoint, which the app's
  captioner can address directly. Same lifecycle code, different template.
- H3 Image edits for cutting pictures onto white: a second worker, but it needs the H3 Image
  model, so it is a larger card and a real cold-start cost.
- A Hub listing (option C), if Runpod's partner route asks for it.
