# Serverless RefPack builds: plan

Status: plan only, 2026-12-11. Nothing is built. Decisions marked **Owner** are Hákon's.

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

- New `pod/images/Dockerfile.serverless-refpack`: a slim CUDA + torch base, the five scripts
  above, ai-toolkit's VAE modules at the pinned commit the pod images already use, and a
  Runpod queue handler that wraps `build_reference_asset.py`.
- Weights (**Owner**, licence): either downloaded from `Comfy-Org/MiniMax-H3` on cold start
  into the worker (no redistribution, slower first build), or baked into the image (fast cold
  start; the public GHCR image would then redistribute the VAEs). Runpod's HF model cache does
  not fit: it caches whole repos, and this one is 535 GB.
- Built and pushed by the existing image workflow; the app pins the tag it was released with.

### Endpoint on the user's account

Created on the first RefPack build, after one confirmation sheet ("Create a build endpoint on
your Runpod account; it costs nothing while idle"):

1. `POST /templates` — serverless template, our image at the app's pinned tag.
2. `POST /endpoints` — that template; workers min 0, max 1; idle timeout 5 s; execution
   timeout 10 min (the hung-job guard); GPU list from the measured cards, cheapest first.
3. Store the endpoint ID in the app's settings. On an app update with a new image tag, `PATCH`
   the template. A "Remove build endpoint" action deletes both.

The user's existing Runpod key already creates pods, so it can create endpoints.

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

## Steps

1. Measure on a Flash dev endpoint (`flash dev`, our handler, the real scripts): cold start,
   build time and peak VRAM for a 6-picture pack, a pack with a 10 s clip and audio, and the
   largest pack the app allows; on a 4090, a 5090 and an L40S. **Owner** go: it bills a few
   dollars.
2. Worker image + handler + CI build; handler tests reuse `test_build_reference_asset.py`.
3. App: endpoint lifecycle, inline transport, job phases, cancel.
4. HF transport for large packs.
5. Acceptance: build a RefPack through the app on a fresh endpoint, then render a take with it
   on a pod; the pack must match one built by the pod path byte for byte. **Owner** go.

## Later

- Captioning: Runpod's vLLM worker gives an OpenAI-compatible endpoint, which the app's
  captioner can address directly. Same lifecycle code, different template.
- H3 Image edits for cutting pictures onto white: a second worker, but it needs the H3 Image
  model, so it is a larger card and a real cold-start cost.
- A Hub listing (option C), if Runpod's partner route asks for it.
