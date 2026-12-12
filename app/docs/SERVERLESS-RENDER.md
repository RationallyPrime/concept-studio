# One H3 take on a Runpod queue worker

The image runs the pod renderer with the app's staged, generate-only Comfy graph.
It takes prepared beat prompts and returns one MP4. Enhancement, repair and
assembly of multiple takes stay on the pod path.

In a shot choose **Render on RunPod Serverless…**. The app checks the current
rate, the configured RunPod account and read access before submitting a paid
job. Supply a Hugging Face read token with access to the gated model and your
selected files. The app stores it in Keychain and as a separate RunPod account
secret. The worker never needs write access. Each render queue appears alongside
the RefPack build endpoint in Settings and can be removed independently.

Enter extra model repositories as `owner/name` or `owner/name@revision`, separated
by commas. Prefix dataset repos with `datasets/`. Published training destinations
are included automatically. The app matches the frozen SHA-256 to Hub LFS metadata,
checks the pinned file with HEAD and records the URL, size and digest on the take.
A newer file at the same path cannot replace it. For a previous build, name the
revision that still contains its bytes. The project needs its local builds for
the existing preview and freeze steps. The render route never publishes assets.

## Which cache?

Runpod allows [one cached model per endpoint](https://docs.runpod.io/serverless/endpoints/model-caching)
and downloads all variants. The [gated snapshot](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/0c6f0875b0e6e9535ebcf179513de4e827a370ea)
combines twelve weights from seven repos, 110.82 GB in total. Its
[inventory](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/blob/0c6f0875b0e6e9535ebcf179513de4e827a370ea/inventory.json)
records original URLs, byte lengths and SHA-256s. The graph still selects the
latent upscaler and RIFE in node 140 during generation, so Comfy needs to see
both filenames. User adapters and RefPacks stay outside this cache.

The app selects the queue from the frozen checkpoint at node 41. Both use
the same [worker image and release pins](../Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift).
Each queue caches one snapshot of that same gated repository.

| Route | Revision | Weight bytes |
| --- | --- | ---: |
| FL2VA | [runpod-render-fl2va](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/41cacf3a1e5d340a1d5a5667f1e5e72c1fbff0b9) | 70,595,511,559 |
| Ref2VA | [runpod-render-ref2va](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/3c8cbd87412df3c81a6b46fd942b52e6279395d9) | 70,595,511,831 |

The worker checks the snapshot's inventory digest against the release, then file
sizes and any available LFS blob addresses. For a pinned flat mount the provider
supplies the immutable file bytes. Reading all 70 GB once just to hash them added
a 249-second staging phase on the first test. Personal files and the final bundle
are always hashed. Only verified inputs still required by the next job are reused
in the same worker process. Two queues can each start a worker, so keep a single
take in flight for cost comparisons.

## Which GPU for 20 seconds?

Use one RTX PRO 6000 96 GB in `BLACKWELL_96` for the first comparison. Match the
pod graph, resolution, assets, seed, attention settings and window plan. Twenty
seconds spans overlapping windows. Peak usage depends on the largest active
window, reference tokens, model residency and decoding.

| CUDA 13 serverless pool | Availability on 2026-12-12 | Assessment |
| --- | --- | --- |
| BLACKWELL_96 | RTX PRO 6000 high, 12 data centers | App's 96 GB target |
| HOPPER_141 | H200 SXM high, 11 | More memory, different hardware |
| ADA_80_PRO / AMPERE_80 | H100 SXM high, 13 / A100 SXM medium, 5 | 80 GB is plausible, unproven for this graph |
| AMPERE_48 / ADA_48_PRO | A40 high, 2 / L40 and L40S low | 48 GB requires offload or a different precision profile |

The BF16 checkpoint, text encoder and two VAEs alone occupy 59.69 GB on disk.
That sum is neither a peak VRAM measurement nor proof the selected kernels work
on every architecture. [Catalog availability](https://docs.runpod.io/api-reference-v2/catalog/list-gpu-types)
changes and does not reserve a card.

Set flex workers to min 0, max 1, one job per worker, idle timeout 5 s and an
execution timeout long enough for startup, staging, generation and transfer.
The app sets a 900-second execution timeout, 1,200-second job TTL and 820-second generation timeout.
[Billing](https://docs.runpod.io/serverless/pricing) includes startup and the
idle tail. Once scaled to zero there is no continuing worker charge. Avoid a
persistent volume for this test. Compare total billed seconds and queue delay
separately from handler timings.

## How does a take travel?

Send [asynchronous /run](https://docs.runpod.io/serverless/endpoints/send-requests)
with `input.graph` equal to the existing staged Comfy prompt, including the
adapter strengths, reference choices and window settings. Keep the whole JSON
under the app's 9 MiB safety limit for a 10 MB request. The optional
`input.assets` object maps each staged name to its SHA-256 and either a URL or
base64 data. Use the same digest in the filename and the asset record.

| Graph input | Asset key |
| --- | --- |
| 155 active adapter | `conceptstudio/<sha256>.safetensors` |
| 192 RefPack | `conceptstudio/<sha256>.references.safetensors` without the graph's `refpack: ` prefix |
| 88–98 images, 100 pose video | `<sha256>.png`, `<sha256>.mp4` or the corresponding staged extension |

* Prefer `{"sha256":"…","url":"https://huggingface.co/owner/repo/resolve/<commit>/<file>"}`
  for existing Hub assets. Set a read-only `HF_TOKEN` secret for private inputs.
* For a scene, send the Mac bundle digest, `layout` and `sources`. The layout
  contains the exact base64 header including its length prefix and padding.
  Each target tensor name maps to the input file digest and tensor key.
  Sources map each unique digest to a pinned file. The worker copies bytes in
  header offset order, checking shape, dtype and length before verifying the
  final SHA-256. All role assignments, descriptions, audio companions, global
  labels, window choices and adapter strengths remain under app control.
* For local media use `{"sha256":"…","data":"<base64>"}` if it fits, otherwise
  a custom caller can supply a short-lived signed HTTPS GET URL on the configured `RENDER_ASSET_HOST`.
  The sender must arrange that upload. No user storage credentials belong in
  the job. This handles personal files without a Hub account. The gated base
  cache itself still requires an authorized Hub account and token at endpoint
  configuration. A user without access cannot provision this cache independently.
* Drain `/stream` through job completion. Decode each `data` chunk separately
  (512 KiB raw), order by zero-based `chunk`, require all `chunks` and check
  the resulting bytes against the `files` record's size and SHA-256. MP4 chunks
  use no deflate. The last item contains staging, render and streaming times.
  Confirm the job succeeded before keeping the file.

## CPU checks and build

From the repo root with the pod agent environment installed:

```sh
pod/agent/.venv/bin/python -m pytest -q pod/scripts/tests/test_render_serverless.py
docker buildx bake -f pod/images/production.hcl --set '*.platform=linux/amd64' --load render-serverless
docker run --rm --network none concept-studio-render-serverless:dev --check
```

The image contains the renderer and worker only. Each job starts a local Comfy
process with isolated input, model links, user data and output, then releases it
before streaming. A missing snapshot fails the job before Comfy starts.
