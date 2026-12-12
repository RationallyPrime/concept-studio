# One H3 take on a Runpod queue worker

The image runs the pod renderer with the app's staged, generate-only Comfy graph.
It takes prepared beat prompts and returns one MP4. It does no writing, enhancement
or assembly. The Mac app still submits renders to pods. No render endpoint has
been created or benchmarked for this change.

## Which cache?

Runpod allows [one cached model per endpoint](https://docs.runpod.io/serverless/endpoints/model-caching)
and downloads all variants. The [gated snapshot](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/0c6f0875b0e6e9535ebcf179513de4e827a370ea)
combines twelve weights from seven repos, 110.82 GB in total. Its
[inventory](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/blob/0c6f0875b0e6e9535ebcf179513de4e827a370ea/inventory.json)
records original URLs, byte lengths and SHA-256s. The graph still selects the
latent upscaler and RIFE in node 140 during generation, so Comfy needs to see
both filenames. User adapters and RefPacks stay outside this cache.

Use the same model reference syntax as the RefPack endpoint in
`GPU/RunPodServerless.swift` with this value in `modelReferences`:

```text
https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned:0c6f0875b0e6e9535ebcf179513de4e827a370ea
```

For one comparison use the combined snapshot. Only the checkpoint named in
`41.unet_name` is exposed to Comfy. To reduce cache misses' download size, two
endpoints can pin separate commits in this same gated repo. Each snapshot would
omit the other checkpoint and its inventory row, leaving 70.60 GB each. Set
`RENDER_REVISION` to the corresponding full commit on each worker. Route by the
frozen checkpoint (Ref2VA with a RefPack, FL2VA otherwise). Separate queues
can start two workers concurrently and each has its own idle tail. The split
saves disk and cold downloads, with no reduction in the memory of a given take.
Only the combined revision has been published. Verify the gated mount on the
first authorized run.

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
The handler's generation timeout defaults to 3,300 s (`RENDER_TIMEOUT_SECONDS`).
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
  for existing Hub assets. Use the exact frozen bytes, including the final
  bundled RefPack. Set a read-only `HF_TOKEN` secret for private input access.
* For local media use `{"sha256":"…","data":"<base64>"}` if it fits, otherwise
  supply a short-lived signed HTTPS GET URL on the configured `RENDER_ASSET_HOST`.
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
