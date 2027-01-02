# Serverless rendering on RunPod

Generation and H3 latent refinement return MP4 takes. Repairs and pixel or frame-rate finishes return MOV files.
Each job runs one frozen graph. Cut assembly stays in the project.

In a shot choose **Render…**. A new take goes to Serverless. A previously submitted rental job can still be collected. An unsent rental job needs a fresh price review in its project. The app checks the current
rate, the configured RunPod account and the model files before submitting a paid
job. A take whose model is open and that uses no RefPack, adapter or other private
file needs no Hugging Face account, and its worker gets no token.

Private files need the Hugging Face sign-in, which can write, so no render worker gets it.
Just before the request, the app asks Hugging Face for each file the worker cannot open
itself and puts the signed storage address it is redirected to in the job. The worker's
`RENDER_ASSET_HOST` allows that one host. Takes, receipts and the preparation cache keep
the pinned `huggingface.co` address. Hugging Face does not document how long a link
lasts. The app reads the expiry from the link (an hour when measured on public files on
2 January 2027) and sends nothing if less than 20 minutes are left. A picture or fitting job needs links
that outlast the time RunPod may keep it. RunPod drops a normal
job before that hour is over. A render with a longer limit is cancelled while it is still
queued, two minutes before its links expire.

A gated model, such as LTX-2.5, needs a second approval with the scopes `openid`,
`profile` and `gated-repos`. The app refuses one that grants more. It renews the approval
before a job and stores it as the RunPod secret `conceptstudio_render_read`. A pasted read
token takes the place of both until the person removes it in setup. LTX-2.5 with a private adapter
still needs one, because that worker accepts adapters only as pinned `huggingface.co` files.
The model licence is accepted in the app before the first H3 take.

RunPod limits the sum of every queue's maximum workers. When a queue has to be made or
woken and the account is full, the app sets its own least recently used idle queue to
zero workers. It never changes a queue it did not make or one with a queued or running
job. A queue at zero keeps its settings, and the next job wakes it. Each render queue appears alongside
the RefPack build endpoint in Settings and can be removed independently.

Enter extra model repositories as `owner/name` or `owner/name@revision`, separated
by commas. Prefix dataset repos with `datasets/`. Published training destinations
are included automatically. The app matches the frozen SHA-256 to Hub LFS metadata,
checks the pinned file with HEAD and records the URL, size and digest on the take.
A newer file at the same path cannot replace it. For an older local build, name the
revision that still contains its bytes. The project needs its local builds for
the existing preview and freeze steps.

A RefPack built in the app that the worker cannot find in any of those repositories
is uploaded before the take is submitted and before anything is charged. It goes to
one private dataset on the signed-in account, `<user>/conceptstudio-refpacks`, with the
Hugging Face sign-in from Settings. The receipt records the pinned commit, so the
upload happens once per build. The same upload is available ahead of time from
"Publish to Hub" on a built RefPack.
Bytes already in that repo are pinned where they are and not sent again, so a copied
project uploads nothing. A pinned source the account or token cannot reach stops the render
with the repo's name before any rental. If a RefPack had already been uploaded by then
(a pasted fine-grained token without the new repo), the message says which RefPacks went to
which repo and that they stay there; otherwise it says nothing was uploaded.
When a local adapter has no matching pin, or an input is too large for a direct
request, Studio lists the files and asks before staging them in the signed-in
owner’s private `conceptstudio-takes` dataset. Declining stops the submission.
The account must still match when staging starts. The worker gets a link to each exact file. Uploaded files stay in that account.

## Keep a take for H3 refinement

Before generating a take, select **Keep the latent for later refinement**.
This downloads an extra file alongside the movie. It contains the original
video and audio latents, the prompts and any saved guide frames. Leaving it
off downloads only the movie. An MP4 alone cannot reproduce those latents.

Choose the original take, then select **Review H3 latent refinement…** under
Finishing. Review the transfer and the separate execution price. Small inputs
go straight to the worker. For a large input the app asks to stage the file
in the private dataset described below. Original model and reference pins
must still be accessible. The worker uses the same FL2VA or Ref2VA variant,
adapter strengths and RefPacks, even if the shot has since changed.

This pass runs the H3 3D latent upscaler and refinement with the saved speed
settings. The worker fetches the same pinned latent upscaler code as a pod
at runtime. The result has a larger canvas, the original frame clock and an
audio track. It appears as a separate take to compare with the original.
The current choice and edit stay in place until you change them.

## Repair or finish an existing movie

Choose **Review serverless…** from a repair, the
selected take’s finishing controls or an individual cut placement. Review the
marked frames, replacement line or region, input sizes, destination and price.
A repair uses the original timing. You can request a 2× upscale and
48 fps interpolation together. Studio shows the combined ceiling and
verifies the first result before submitting the next operation. A placement
is trimmed before finishing, so interpolation cannot cross the next cut.

Small inputs travel directly in the request. Larger files, including any
recognisable people or voices in them, stay in the private dataset
`<user>/conceptstudio-takes`. The app refuses public destinations. The
worker needs read access to that dataset. It checks the exact commit, size
and digest before opening each file. These operations use the FL2VA queue.

RunPod hands each streamed piece over once. A test that cut one reply lost 10 of
24 pieces. The RTX 5090 workers keep their last three takes, and when pieces are
missing Studio asks for that take again, up to three times. This renders nothing
and lasts only as long as the worker does. The other render workers cannot do it
yet, so a lost reply there still loses the movie.

Collection saves each consumed stream page locally. After a disconnect, check
the original job in Compute. Recovery never submits a second job. A complete
stream with a missing part, wrong checksum or wrong timing fails without
changing the original. The execution quote excludes startup and idle time.

## Screening the render queues

The 28 December screening used isolated RTX PRO 6000 Serverless endpoints with
zero minimum workers, one maximum and five seconds of idle time. Swift tests
exported frozen requests. A separate client submitted them, collected stream
pages, matched sizes and SHA-256s, tested archives and decoded the media.
These are single observations of worker execution. They exclude queue time,
the Mac’s uploads and playback. They do not establish visual quality.

| Request | Execution (s) | Observed result |
| --- | ---: | --- |
| H3 timed guide | 208.2 | 209 frames with stereo sound, guide starts at frame 96 |
| H3 moving repair | 23.7 | On a small lossless fixture, pixels changed in the marked interval and all frames outside it were identical |
| Ref2VA fitting pair | 112.4 / 111.4 | 124 frames each, same request with and without a private synthetic rank-one adapter. This checks delivery and loading only |
| H3 Pika with retained state | 45.9 | Movie and readable latent archive |
| Refinement from that archive | 97.7 / 43.9 | Clean and retained settings both returned movies |
| LTX clip / draft | 32.0 / 31.4 | Both returned 121 frames |
| LTX Ingredients INT8 / BF16 | 48.7 / 41.6 | 512 × 960, 121 frames, 48 kHz audio |
| LTX Pixel 2× from the audible draft | 89.4 | 1024 × 1920, 121 frames, audio correlation 0.995, zero measured lag |
| Interpolation / video super resolution | 8.2 / 18.6 | Separate deliveries from an LTX source |

The worker images use the public 18ed170419 render and LTX parents. Keep the
parent digest fixed. Overlay the corresponding scripts in `/opt/render`,
the bundled graph, weight and runtime lists, startup script and the tracked
ClipLoops and H3Forge Python sources in their existing custom node folders.
Use the entry point for the job type. The exact pull references belong in
[ServerlessRenderRoute](../Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift).
Keep credentials, models, inputs, run state and rendered output outside the
image. From the repository root, build current sources on a Linux GPU build host with
`docker buildx bake -f pod/images/production.hcl render-serverless ltx-serverless cockpit-serverless`.
This builds the corresponding handlers from source. The screening reused the
published parent layers, so a fresh build can produce different digests.
Run the [H3](../../pod/scripts/tests/test_render_serverless.py) and
[LTX](../../pod/scripts/tests/test_ltx_serverless.py) worker tests before
repeating the screening. No existing user endpoint was changed for this test.

### Cockpit stage checks

On the same hardware the FL2VA queue validated the two-second fixture in
9.25 s, generated 56 frames at 608 × 352 with Turbo 4-step in 29.06 s and
assembled the saved take in 7.15 s. An independent SeedVR2 enhancement
and assembly took 47.34 s. It produced 1216 × 704 with 56 content frames,
a 72-frame slate and 48 kHz sound. A Pika reroll returned the replacement
and the prior clip under the archive’s rejected folder. A Turbo 8-step take on the final worker took 34.56 s. The original full-step worker also demonstrated
a 1920 × 1080 enhanced assembly with RIFE at 72 fps. These checks used
the stage receipts and a saved run between independent worker jobs.

With no shared reference notes, a six-picture Ref2VA job originally failed
when ClipLoops tried to start a private writer on the worker. Studio now
prepares the notes on the Mac from unique sets and ordinary picture slots.
It preserves supplied notes. The paid worker rejects missing sections before
calling Comfy. Repeating the shot with the Mac’s sections took 40.28 s.
Opening that run on a fresh worker with Skip took 10.28 s and returned
byte-identical movie, latent and anchor files. An explicit reroll took
47.12 s. Only verified digest-named RefPacks can rebind a stored path.

The graph worker links the main H3 release locally. When requested,
SeedVR2 and additional interpolators use only the paths, revisions and
digests in [weights.txt](../../pod/images/render/weights.txt). An external
ComfyUI connection is still required for GPT Image plates and ntfy.
Recovery never buys a follow-up stage. A stop requested during collection
preserves an already finished movie and prevents the next charge.

## Which cache?

Runpod allows [one cached model per endpoint](https://docs.runpod.io/serverless/endpoints/model-caching)
and downloads all variants. The [gated snapshot](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/0c6f0875b0e6e9535ebcf179513de4e827a370ea)
combines twelve weights from seven repos, 110.82 GB in total. Its
[inventory](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/blob/0c6f0875b0e6e9535ebcf179513de4e827a370ea/inventory.json)
records original URLs, byte lengths and SHA-256s. The graph still selects the
latent upscaler and RIFE in node 140 during generation, so Comfy needs to see
both filenames. User adapters and RefPacks stay outside this cache.

For a new serverless take Studio resolves the quality setting before quoting.
The frozen checkpoint at node 41 determines the queue. [The route](../Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift)
owns the image, model snapshot, GPU pool, rate limit and timeouts. The two
96 GB routes share a Comfy image. The 32 GB routes use role-specific images and
[the native worker](../../pod/render/NATIVE-H3-INT8.md#native-serverless-queue).
Grant the worker read access to the model used by the shot.

The pinned native images can be pulled anonymously. Studio creates a
private RunPod template on the filmmaker’s account without open ports, SSH
or a notebook. Access to a gated model and private media uses a separate
read-only Hub secret. No registry account is needed.

| Route | Revision | Weight bytes |
| --- | --- | ---: |
| FL2VA (RTX PRO 6000) | [runpod-render-fl2va](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/41cacf3a1e5d340a1d5a5667f1e5e72c1fbff0b9) | 70,595,511,559 |
| Ref2VA (RTX PRO 6000) | [runpod-render-ref2va](https://huggingface.co/RationallyPrime/Minimax-h3-Singularity-ref2va-v2-Pruned/tree/3c8cbd87412df3c81a6b46fd942b52e6279395d9) | 70,595,511,831 |
| Standalone native Ref2VA · RTX 5090 | [Singularity V2 INT8](https://huggingface.co/RationallyPrime/h3-native-ref2va-v2-int8/tree/7d5c0838587ae55d44e61c91244103015f81550e) | 40,427,703,523 |
| Split native encoder · RTX 4090 | [Qwen NVFP4 encoder](https://huggingface.co/RationallyPrime/h3-native-qwen-encoder-nvfp4/tree/af6abeda1bd54b2711925ac7585406d89c3965f1) | — (see [separate model caches](../../pod/render/NATIVE-H3-IMAGE.md#separate-model-caches)) |
| Split native renderer · RTX 5090 | [Singularity V2 INT8 renderer](https://huggingface.co/RationallyPrime/h3-native-ref2va-v2-renderer-int8/tree/d877fbd39f3897c3f05aa0f573a7913358cc2ce6) | — (see [separate model caches](../../pod/render/NATIVE-H3-IMAGE.md#separate-model-caches)) |

The Comfy worker reads the inventory pin from `RENDER_INVENTORY_SHA256`.
The native worker embeds its inventory pin alongside the snapshot revision. It checks the small inventory against that pin, then file
sizes and any available LFS blob addresses. For a pinned flat mount the provider
supplies the immutable file bytes. Reading all 70 GB once just to hash them added
a 249-second staging phase on the first test. Personal files and the final bundle
are always hashed. Only verified inputs still required by the next job are reused
in the same worker process. Two queues can each start a worker, so keep a single
take in flight for cost comparisons.

## Native sequences and rerolls

[The render sheet](../Sources/ConceptStudio/Production/ServerlessRenderSheet.swift) offers a contiguous range starting at the current scene shot and, when the last completed take matches the shot and settings except seed (with no retained latent), offers **Reroll last take with a new seed**. Eligibility, sequence grouping and seed-only reroll replay live in [NativeH3Shot.swift](../Sources/ConceptStudio/Production/NativeH3Shot.swift) and [NativeH3Sequence.swift](../Sources/ConceptStudio/Production/NativeH3Sequence.swift) (verified offline in [NativeH3ShotTests.swift](../Tests/ConceptStudioTests/NativeH3ShotTests.swift) and [NativeH3SequenceTests.swift](../Tests/ConceptStudioTests/NativeH3SequenceTests.swift)). The sequence stops at the first incompatible or unready plan. Studio prices all render and preparation stages, checks the saved plans, freezes every approved shot, and resolves all required RefPacks before submitting. Maximum quality, keeping the latent for refinement and unsupported shots retain their existing routes.

[StudioSession](../Sources/ConceptStudio/Compute/StudioSession+NativeH3.swift) uses three native roles. Each pins a [separate container image](../../pod/images/native-h3/README.md#runpod-serverless-screening) and [model snapshot](../../pod/render/NATIVE-H3-IMAGE.md#separate-model-caches). All three share a preparation key so a repackaged worker can reuse a saved result. A first standalone take uses the combined 5090. A sequence uses the 4090 for missing inputs and a dedicated 5090 for the movie. The next preparation starts only after the previous renderer returns a ticket. A cache hit needs just the renderer. The encoder has a 330-second execution limit and a $1.34 hourly rate ceiling. Each role scales from zero to one. Startup and idle charges are additional. A fresh Studio installation checks the account for a matching private template and cached model before provisioning.

[NativeH3Cache](../Sources/ConceptStudio/Compute/NativeH3Cache.swift) uses the signed-in owner's private dataset. The worker receives a short-lived Xet upload ticket and returns a checksum and size. Studio commits the pointer and checks it with the reader before using the pinned revision. A seed-only change and the output folder can differ. The worker independently checks the original graph, model and reference digests. A failed cache write on a standalone render leaves the movie available. A split preparation must be verified before rendering. An interrupted handoff needs a new review to start the next paid stage.

## Which GPU for 20 seconds?

The 20-second comparison below used the 96 GB `BLACKWELL_96` pool. Match the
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
The H3 and Cockpit queues on the 96 GB card allow three hours. Each job states its own shorter limit: 15 minutes, or more when a long or large shot needs it ([the rule](../Sources/ConceptStudio/GPU/H3RenderLimit.swift)). A Cockpit graph may run until its budget is spent. The other 96 GB queues keep their fixed limits.
The native 5090 queues allow 1,800 seconds for execution and 1,730 for rendering. Each job states a shorter limit, one and a half times its [expected time](../Sources/ConceptStudio/Production/NativeH3Capacity.swift) plus four minutes for a worker that still has to load the models. Studio raises the limit on an idle queue made by an earlier build. That build then refuses the queue until it is updated.
A queue that was just made or woken answers 409 for up to a minute. Studio sends the job again every five seconds for 90 seconds, then stops with nothing sent.
The request lifetime adds 15 minutes for the queue and one minute for delivery
to the selected execution limit.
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
  for existing Hub assets. Set a read-only `HF_TOKEN` secret for private inputs, or send signed links as the app does.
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

## Acceptance on 12 December 2026

The release image at `render-serverless-20261212-d920936` ran both app payloads
on RTX PRO 6000 Blackwell Server Edition workers. The harness submitted jobs to
the two test queues using an existing RunPod Hub secret. The Swift client
verified both returned streams and the 107-frame clock. Both MP4s decoded
in full with 928 × 512 H.264 video at 24 fps and AAC audio.

| Frozen graph | Queue delay | Worker execution | Staging | Comfy | Stream |
| --- | ---: | ---: | ---: | ---: | ---: |
| FL2VA, Turbo 4 | 3.31 s | 85.09 s | 0.003 s | 81.43 s | 3.30 s |
| Ref2VA, Pika Flex 6, private adapter and four-picture location | 3.57 s | 67.45 s | 2.34 s | 60.86 s | 3.88 s |

These are individual jobs on different hosts after cache provisioning. The
first Ref2VA assignment spent over five minutes preparing the model before
running a job. Do not use these queue times to predict a new user's first take.
The first FL2VA test spent 249.17 seconds in staging and 32.59 in Comfy.
Removing the redundant verification pass reduced overall execution from
284.94 to 85.09 seconds on the repeat. Cold weight loading still costs time.

The Mac's 22,710,080-byte scene and the worker's reconstruction both hashed to
`a500d0e089b97079023fe6e9318df3ce0ff288ba9f7fc4a65975997802322f5f`.
The CPU parity test also compares the actual bytes for a scene with duplicate
assets, stills, video and audio. Neither the installed app UI nor a 20-second
GPU render was exercised in this acceptance.

## Repair and finish screening

With worker `render-serverless-20261213-ab5b53a`, the FL2VA queue
ran the following five frozen requests on a single-worker Blackwell endpoint
on 13 December. The Swift collector checked the files and reopened each
project with the original choice intact. A test driver handled submission
and stream reads. These times describe individual jobs.

| Request | Queue | Execution | Decoded check |
| --- | ---: | ---: | --- |
| Marked region | 344.59 s | 69.20 s | 124 frames, unchanged sound |
| Time span | 1.99 s | 85.01 s | 124 frames, unchanged sound |
| Replace a line | 2.17 s | 8.17 s | 12 identical pictures, only the designated PCM samples changed |
| 2× upscale | 0.16 s | 23.40 s | 3840 × 2160, unchanged sound |
| Interpolate | 0.15 s | 10.15 s | 24 frames at 48 fps, unchanged sound |

The first job included worker image and cache setup in its queue delay.
Execution includes return streaming. It excludes some local delivery time
and cannot determine the bill on its own. The two visual repairs used a
384 × 672 clip. Outside the requested edit, ProRes re-encoding changed RGB
values by at most 3 levels out of 255. The line and finish checks used
a half-second synthetic 1080p clip with a calibration tone.

## Twenty seconds on the queue and a pod

On 13 December the same 7,062-byte Swift graph ran four times using the
renderer from `ab5b53a6`. Paper Ferry uses FL2VA, Turbo 4, Sol, seed 124813,
no references and two windows overlapping by 97 frames. Each movie decoded
with sound and 481 frames at 544 × 320 and 24 fps.

| Start | Queue | Render including Comfy and model load | Return | Wall to saved movie |
| --- | ---: | ---: | ---: | ---: |
| First accepted on ready worker | 3.70 s | 75.54 s | 3.30 s | 85.30 s |
| Immediate repeat, same worker | 0.15 s | 78.22 s | 3.26 s | 84.21 s |
| New ready worker after forced zero | 3.76 s | 79.56 s | 3.42 s | 88.98 s |
| Fresh 96 GB RTX PRO 6000 pod | — | 93.43 s | 3.01 s | 295.58 s |

The queue used a provisioned cache. Its wall times exclude reactivation
and two HTTP 409 refusals before acceptance. Return measures worker
streaming for the queue and download for the pod. The pod clock starts at
rental request and includes 80.31 s to SSH and 114.75 s staging 70.60 GB
of weights. Model load was not timed separately. The difference in startup
conditions matters more here than the spread in render times. These are
observed delivery times, not billed seconds or a first-install estimate.

After baseline verification the pod refined the retained latents at 1.5×
with the xmarre upscaler at `1ddcc33e9b674aaabbccc3808fe36e1a47bdd36d`,
Euler/simple, three steps and denoise 0.25. The separate pass took 119.50 s
to deliver 832 × 480 with the same frame count and less than 9 ms between
audio and video durations. This pass requires the pod's saved latents.
The queue's 2× post-processing test above starts with a movie.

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

## Matching workers for the RefPack-only graph

The 15 December workers use source `b39840a2f7`. Both serverless routes use
`ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit`. The exact tag and
digest for takes live in [ServerlessRenderRoute.swift](../Sources/ConceptStudio/GPU/ServerlessRenderRoute.swift).
The [RefPack build pin](../Sources/ConceptStudio/GPU/RunPodServerless.swift)
selects the companion encoder. A take using RefPacks needs the matching
renderer even when the encoder reuses all existing files.

The companion dedicated agent image is
`ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:second-call-20261215-b39840a2f7-captioning@sha256:27b1c18d2c82b4b6f649f4109c8ed469a6e95b17f6a546237fa38574e6d1d552`.
Dedicated rentals still use their configured templates. When installing the
render nodes separately, ship `/opt/render/fixed-graph.json` from the same
commit. H3Forge reads it when registering the nodes.

## Refining a take on a different worker

On 13 December the Paper Ferry graph ran with retention enabled on
`render-serverless-20261213-c0e8a6b2`. The original worker scaled
to zero before a different worker received the refinement request.

| FL2VA job | Queue | Execution | Picture |
| --- | ---: | ---: | --- |
| Generate and keep the latent | 4.14 s | 87.64 s | 544 × 320 |
| H3 latent upscale and refinement | 23.11 s | 100.66 s | 832 × 480 |

The Swift project code collected the first movie, chose it and added it to
the cut. Its 9,487,729-byte archive exceeded the inline limit after encoding.
The app’s publisher verified private storage and returned the same Hub commit
on a second lookup. The worker received a 4,808-byte request with a pinned
URL. A test driver handled RunPod submission and streaming.

Both 24 fps movies decoded to 481 frames. Reopening the project confirmed
that the choice and edit were unchanged. The stereo AAC tracks differed after
decoding. The refined soundtrack ended 8 ms later. Cross-correlation of the
mono mixes peaked at zero delay across the take and in each of five sections.
The test used no cast. The Ref2VA graph and reuse of adapter and RefPack pins
were tested on CPU.

## LTX clip, Ingredients and Pixel workers

The separate [ltx-serverless build target](../../pod/images/production.hcl)
runs [ltx_serverless.py](../../pod/scripts/ltx_serverless.py). It shares the
Comfy runtime, isolated process, job deadline and chunked movie receipt with
H3. The job accepts the text, first-frame or paired-frame branch of the
[Studio clip graph](../Sources/ConceptStudio/Resources/Cockpit/ltx-clip.json).
It uses the app's two-stage 24 fps recipe with sound and no retained latent.
Studio shows the frozen first frame (node 88) and optional last frame (node 90)
before submission. The worker verifies the PNGs and their SHA-256 names.
First-only repeats the key at refinement. Paired keys use the full-size pass.
Small inputs fit inline. Larger inputs and local training checkpoints use
the private transfer reviewed on the Mac. For a published identity adapter,
first import the model into Cast & World.
The app checks the frozen file, then verifies the same path, revision, digest
and read access on the Hub before creating a queue. The worker stages the file
in its private job folder and verifies the digest before starting Comfy.
Screen adapter fidelity separately from the text fixture.

The worker reads the five `ltx` entries in the image's
[weight inventory](../../pod/images/render/weights.txt) from the same pinned
Hub snapshot for ordinary clips, and links only the four transformer/encoder/VAE
weights (without the latent spatial upscaler or IC runtime pack) for F26
single-stage LTX drafts (text or first keyframe, optional identity adapter).
For experimental F08 Ingredients 2.5 and F26 Pixel Spatial Upscaler 2× takes it
accepts the frozen `LTXIngredients` or `LTXPixelUpscale` graph on an explicitly
requested matched backbone (`ltx-bf16` or `ltx` INT8, never silently substituting
one for the other) plus the matching pinned adapter (`ltx-ingredients` from
`Lightricks/LTX-2.5-22b-IC-LoRA-Ingredients` or `ltx-pixel-upscale` from
`Lightricks/LTX-2.5-22b-IC-LoRA-Pixel-Spatial-Upscaler`), validates inline or
commit-pinned HTTPS/Hub draft movies for Pixel 2× (verifying optional original
audio reuse via `ffprobe`), and fetches the pinned `ComfyUI-LTXVideo` runtime
pack via `start-comfy.sh --ltx-runtime-packs-only` only for IC-LoRA jobs.
Mount the gated LTX base snapshot. The app resolves the IC file at its own
revision and sends the worker the approved URL, digest and size. The worker
can reuse that verified file on a warm process. Verify the mounted model
bytes when provisioning the pinned snapshots. LTX links nonempty
files from those revisions and compares blob addresses where available. Both
render workers leave the first read of mounted weights to the model loader.
This relies on immutable storage. In-place damage to a flat file can escape
these metadata checks. Job inputs and output receipts still have their own
checksums. A missing backbone fails the job. Set `RENDER_TIMEOUT_SECONDS` for the job and, if supplied,
`RENDER_REVISION` (plus `RENDER_INGREDIENTS_REVISION` for Ingredients or
`RENDER_PIXEL_UPSCALE_REVISION` for Pixel 2×) must match the inventory. The image runs `--check` without
a GPU to verify the recipe and pins. Before streaming, ffprobe checks the
output canvas, frame count, rate and audio against the submitted graph.
After the filename and output directory are verified, a probe failure or
mismatch adds a `warning` beside `files` on the receipt. The movie and its
digest still reach the client. Never resubmit a paid take to clear a warning.

Run the offline worker checks from the repository root with the pod agent environment.

```sh
python3 -m pytest -q pod/scripts/tests/test_ltx_serverless.py pod/scripts/tests/test_render_serverless.py
```

The fixtures use a simulated Comfy process and miniature weights. They do not
prove GPU execution, mount performance or billing. The live text checks below cover the scoped rollout.

## 16 December 2026 · Worker screening

RunPod BLACKWELL_96, one worker maximum, zero minimum, five seconds of configured idle time.
The operator submitted synthetic graphs directly to isolated queues with the same model revisions
and secret reference that Studio uses. Each movie passed SHA-256 verification and full audio and
video decoding on the Mac. Queue delay and execution are provider measurements.

| Worker | Picture at 24 fps | Queue delay | Execution |
| --- | --- | ---: | ---: |
| H3 Ref2VA with a synthetic buoy RefPack | 124 frames, 768 × 448 | 121.25 s | 101.88 s |
| LTX text, first job | 121 frames, 512 × 960 | 18.93 s | 58.76 s |
| LTX text, repeat on the same worker | 121 frames, 512 × 960 | 2.02 s | 55.80 s |

Both LTX files had the same digest. The execution estimate totals $0.22 at $3.69/hour.
Provider billing may include startup and idle time. Health still showed an idle worker after
the configured timeout. Both test endpoints were removed after confirming no running or queued jobs.
The checks cover transport and decoding. They do not assess performance quality, audio sync,
adapter likeness, the speed-free refinement comparison or a first sign-in through the app.

The private managed template was tested on a Secure Cloud RTX PRO 6000. The create request
overrode its 10 GB persistent disk with an empty mounts object. RunPod returned no mounts.
ComfyUI listed exactly the five LTX recipe weights seen in the fetch log. The guard reported
armed. The same synthetic LTX graph delivered a file identical to both queue downloads before
the operator stopped and removed the test rental. The operator used the ComfyUI API directly.
